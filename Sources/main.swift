import Cocoa
import AVFoundation
import Metal
import QuartzCore
import CoreVideo
import IOKit.pwr_mgt

// MARK: - App Entry Point
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

// MARK: - Direct-Thread CAMetalLayer Video View (Zero Main-Thread Hop)
final class DirectMetalVideoView: NSView {
    var onKeyDown: ((NSEvent) -> Bool)?
    var onDoubleClick: (() -> Void)?

    private let metalLayer = CAMetalLayer()
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private let renderLock = NSLock()

    var sharpenEnabled: Bool = true
    var fullRangeEnabled: Bool = true
    var shadowLiftEnabled: Bool = true
    var vsyncEnabled: Bool = false {
        didSet {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.metalLayer.displaySyncEnabled = self.vsyncEnabled
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            fatalError("Metal is not supported on this Mac")
        }
        self.device = dev
        self.commandQueue = queue

        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };

        struct Uniforms {
            float2 scale;
            float sharpen;
            float fullRange;
            float shadowLift;
        };

        vertex VertexOut vertexShader(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
            const float2 pos[4] = {
                float2(-1.0, -1.0),
                float2( 1.0, -1.0),
                float2(-1.0,  1.0),
                float2( 1.0,  1.0)
            };
            const float2 uv[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };
            VertexOut out;
            out.position = float4(pos[vid] * u.scale, 0.0, 1.0);
            out.texCoord = uv[vid];
            return out;
        }

        inline float3 yuvToRgb(float y, float2 cbcrRaw, float fullRange) {
            float2 cbcr = cbcrRaw - float2(0.5, 0.5);
            float yAdj = fullRange > 0.5 ? y : (y - 16.0 / 255.0) * (255.0 / 219.0);
            float r = yAdj + 1.5748 * cbcr.y;
            float g = yAdj - 0.1873 * cbcr.x - 0.4681 * cbcr.y;
            float b = yAdj + 1.8556 * cbcr.x;
            return saturate(float3(r, g, b));
        }

        fragment float4 fragmentShader(VertexOut in [[stage_in]],
                                       constant Uniforms &u [[buffer(0)]],
                                       texture2d<float> yTex [[texture(0)]],
                                       texture2d<float> cbcrTex [[texture(1)]]) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float yC = yTex.sample(s, in.texCoord).r;
            float2 cC = cbcrTex.sample(s, in.texCoord).rg;
            float3 col = yuvToRgb(yC, cC, u.fullRange);

            // Edge-aware Contrast-Adaptive Sharpening (avoids amplifying dark MJPEG blocks)
            if (u.sharpen > 0.01) {
                float2 texel = 1.0 / float2(yTex.get_width(), yTex.get_height());
                float yN = yTex.sample(s, in.texCoord + float2(0.0, -texel.y)).r;
                float yS = yTex.sample(s, in.texCoord + float2(0.0,  texel.y)).r;
                float yW = yTex.sample(s, in.texCoord + float2(-texel.x, 0.0)).r;
                float yE = yTex.sample(s, in.texCoord + float2( texel.x, 0.0)).r;

                float minY = min(yC, min(min(yN, yS), min(yW, yE)));
                float maxY = max(yC, max(max(yN, yS), max(yW, yE)));
                float contrast = maxY - minY;
                // Only sharpen real edges; suppress flat/noisy dark blocks
                float edgeMask = smoothstep(0.03, 0.18, contrast) * smoothstep(0.05, 0.20, yC);
                float laplacian = 4.0 * yC - (yN + yS + yW + yE);
                col = saturate(col + laplacian * u.sharpen * edgeMask);
            }

            if (u.shadowLift > 0.01) {
                col = pow(col, float3(1.0 / (1.0 + u.shadowLift)));
            }
            return float4(col, 1.0);
        }
        """

        let library = try! dev.makeLibrary(source: shaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "vertexShader")
        desc.fragmentFunction = library.makeFunction(name: "fragmentShader")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pipelineState = try! dev.makeRenderPipelineState(descriptor: desc)

        super.init(frame: frameRect)

        self.wantsLayer = true
        metalLayer.device = dev
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 2
        metalLayer.presentsWithTransaction = false
        metalLayer.displaySyncEnabled = false
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.frame = self.bounds
        metalLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        self.layer = metalLayer

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        renderLock.lock()
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        renderLock.unlock()
    }

    // Called directly on the high-priority video capture thread (no main-thread delay)
    func renderPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        renderLock.lock()
        defer { renderLock.unlock() }

        let drawableSize = metalLayer.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0,
              let cache = textureCache,
              let drawable = metalLayer.nextDrawable() else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        var yTexRef: CVMetalTexture?
        var cbcrTexRef: CVMetalTexture?

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil,
            .r8Unorm, width, height, 0, &yTexRef
        )
        let cbcrStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil,
            .rg8Unorm, width / 2, height / 2, 1, &cbcrTexRef
        )

        guard yStatus == kCVReturnSuccess, cbcrStatus == kCVReturnSuccess,
              let yTex = yTexRef.flatMap({ CVMetalTextureGetTexture($0) }),
              let cbcrTex = cbcrTexRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
            return
        }

        let viewW = Float(drawableSize.width)
        let viewH = Float(drawableSize.height)
        let vidAspect = Float(width) / Float(height)
        let viewAspect = viewW / max(viewH, 1.0)

        struct ShaderUniforms {
            var scale: SIMD2<Float>
            var sharpen: Float
            var fullRange: Float
            var shadowLift: Float
        }

        var scale = SIMD2<Float>(1.0, 1.0)
        if viewAspect > vidAspect {
            scale.x = vidAspect / viewAspect
        } else {
            scale.y = viewAspect / vidAspect
        }
        var uniforms = ShaderUniforms(
            scale: scale,
            sharpen: sharpenEnabled ? 0.35 : 0.0,
            fullRange: fullRangeEnabled ? 1.0 : 0.0,
            shadowLift: shadowLiftEnabled ? 0.08 : 0.0
        )

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.size, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.size, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(cbcrTex, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) != true {
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
        } else {
            super.mouseDown(with: event)
        }
    }
}

// MARK: - AppDelegate
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate,
                         AVCaptureVideoDataOutputSampleBufferDelegate,
                         AVCaptureAudioDataOutputSampleBufferDelegate {
    private var window: NSWindow!
    private var videoView: DirectMetalVideoView!
    private var hudLabel: NSTextField!
    private var hudContainer: NSVisualEffectView!
    private var recContainer: NSVisualEffectView!
    private var recLabel: NSTextField!
    private var emptyLabel: NSTextField!
    private var hudHideWorkItem: DispatchWorkItem?
    private var recTimer: Timer?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.chamara.hdmiconsole.session", qos: .userInteractive)
    private let videoOutputQueue = DispatchQueue(label: "com.chamara.hdmiconsole.videoout", qos: .userInteractive)
    private let recordingQueue = DispatchQueue(label: "com.chamara.hdmiconsole.recording", qos: .userInitiated)

    private var videoInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var audioInput: AVCaptureDeviceInput?
    private var audioDataOutput: AVCaptureAudioDataOutput?
    private var audioPreviewOutput: AVCaptureAudioPreviewOutput?

    private var currentVideoDeviceName: String = "No Device"
    private var currentFormatSummary: String = ""
    private var currentWidth: Int = 1920
    private var currentHeight: Int = 1080
    private var prefer720p: Bool = false
    private var isMuted: Bool = false
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion = false

    // Recording state (accessed on recordingQueue)
    private var isRecording: Bool = false
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var writerSessionStarted: Bool = false
    private var recordingStartDate: Date?
    private var currentRecordingURL: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()
        setupWindow()
        setupHUD()
        preventDisplaySleep()
        registerDeviceNotifications()

        requestPermissionsAndStart()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            if !self.window.styleMask.contains(.fullScreen) {
                self.window.toggleFullScreen(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if isRecording {
            stopRecordingSync()
        }
        sessionQueue.async { [weak self] in
            self?.session.stopRunning()
        }
        releaseDisplaySleep()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    // MARK: - Menu Setup
    private func setupMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Start / Stop 1080p Recording", action: #selector(toggleRecordingAction), keyEquivalent: "c")
        appMenu.addItem(withTitle: "Toggle Fullscreen", action: #selector(toggleFullscreenAction), keyEquivalent: "f")
        appMenu.addItem(withTitle: "Mute / Unmute Audio", action: #selector(toggleMuteAction), keyEquivalent: "m")
        appMenu.addItem(withTitle: "Toggle 720p / 1080p Mode", action: #selector(toggleResolutionAction), keyEquivalent: "7")
        appMenu.addItem(withTitle: "Toggle Sharpening", action: #selector(toggleSharpenAction), keyEquivalent: "s")
        appMenu.addItem(withTitle: "Toggle VSync", action: #selector(toggleVSyncAction), keyEquivalent: "v")
        appMenu.addItem(withTitle: "Reconnect Capture Card", action: #selector(reconnectAction), keyEquivalent: "r")
        appMenu.addItem(withTitle: "Show Info", action: #selector(showInfoAction), keyEquivalent: "i")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit HDMI Console", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Window & UI Setup
    private func setupWindow() {
        let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        window = NSWindow(
            contentRect: screenFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "HDMI Console"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self

        videoView = DirectMetalVideoView(frame: screenFrame)
        videoView.onKeyDown = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        videoView.onDoubleClick = { [weak self] in
            self?.toggleFullscreenAction()
        }

        window.contentView = videoView
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(videoView)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupHUD() {
        emptyLabel = NSTextField(labelWithString: "Waiting for HDMI Capture Card...\nConnect your UGREEN capture card (PC or Xbox Series S)")
        emptyLabel.alignment = .center
        emptyLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        emptyLabel.font = NSFont.systemFont(ofSize: 18, weight: .medium)
        emptyLabel.maximumNumberOfLines = 3
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        videoView.addSubview(emptyLabel)

        hudContainer = NSVisualEffectView()
        hudContainer.material = .hudWindow
        hudContainer.blendingMode = .withinWindow
        hudContainer.state = .active
        hudContainer.wantsLayer = true
        hudContainer.layer?.cornerRadius = 12
        hudContainer.layer?.masksToBounds = true
        hudContainer.alphaValue = 0
        hudContainer.translatesAutoresizingMaskIntoConstraints = false

        hudLabel = NSTextField(labelWithString: "")
        hudLabel.textColor = .white
        hudLabel.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        hudLabel.translatesAutoresizingMaskIntoConstraints = false

        hudContainer.addSubview(hudLabel)
        videoView.addSubview(hudContainer)

        // Recording indicator pill (top-right)
        recContainer = NSVisualEffectView()
        recContainer.material = .hudWindow
        recContainer.blendingMode = .withinWindow
        recContainer.state = .active
        recContainer.wantsLayer = true
        recContainer.layer?.cornerRadius = 10
        recContainer.layer?.masksToBounds = true
        recContainer.isHidden = true
        recContainer.translatesAutoresizingMaskIntoConstraints = false

        recLabel = NSTextField(labelWithString: "● REC 00:00")
        recLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.30, blue: 0.30, alpha: 1.0)
        recLabel.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
        recLabel.translatesAutoresizingMaskIntoConstraints = false

        recContainer.addSubview(recLabel)
        videoView.addSubview(recContainer)

        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: videoView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: videoView.centerYAnchor),

            hudContainer.bottomAnchor.constraint(equalTo: videoView.bottomAnchor, constant: -28),
            hudContainer.centerXAnchor.constraint(equalTo: videoView.centerXAnchor),

            hudLabel.topAnchor.constraint(equalTo: hudContainer.topAnchor, constant: 10),
            hudLabel.bottomAnchor.constraint(equalTo: hudContainer.bottomAnchor, constant: -10),
            hudLabel.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor, constant: 16),
            hudLabel.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor, constant: -16),

            recContainer.topAnchor.constraint(equalTo: videoView.topAnchor, constant: 24),
            recContainer.trailingAnchor.constraint(equalTo: videoView.trailingAnchor, constant: -24),

            recLabel.topAnchor.constraint(equalTo: recContainer.topAnchor, constant: 6),
            recLabel.bottomAnchor.constraint(equalTo: recContainer.bottomAnchor, constant: -6),
            recLabel.leadingAnchor.constraint(equalTo: recContainer.leadingAnchor, constant: 12),
            recLabel.trailingAnchor.constraint(equalTo: recContainer.trailingAnchor, constant: -12),
        ])
    }

    // MARK: - Permissions & Capture Configuration
    private func requestPermissionsAndStart() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] videoGranted in
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] audioGranted in
                guard let self = self else { return }
                if !videoGranted {
                    DispatchQueue.main.async {
                        self.emptyLabel.stringValue = "Camera permission is required to preview HDMI video.\nEnable it in System Settings → Privacy & Security → Camera."
                        self.emptyLabel.isHidden = false
                    }
                    return
                }
                if !audioGranted {
                    DispatchQueue.main.async {
                        self.showHUD("Audio permission denied — video only (enable Microphone in System Settings)")
                    }
                }
                self.configureAndStartSession()
            }
        }
    }

    private func configureAndStartSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }

            self.session.beginConfiguration()

            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }
            self.videoInput = nil
            self.videoOutput = nil
            self.audioInput = nil
            self.audioDataOutput = nil
            self.audioPreviewOutput = nil

            let videoDevice = self.findCaptureVideoDevice()
            let audioDevice = self.findCaptureAudioDevice()

            var foundVideo = false
            var formatInfo = ""

            if let vDev = videoDevice {
                do {
                    let input = try AVCaptureDeviceInput(device: vDev)
                    if self.session.canAddInput(input) {
                        self.session.addInput(input)
                        self.videoInput = input
                        foundVideo = true
                        self.currentVideoDeviceName = vDev.localizedName
                    }

                    let vOut = AVCaptureVideoDataOutput()
                    vOut.alwaysDiscardsLateVideoFrames = true
                    vOut.videoSettings = [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    ]
                    vOut.setSampleBufferDelegate(self, queue: self.videoOutputQueue)
                    if self.session.canAddOutput(vOut) {
                        self.session.addOutput(vOut)
                        self.videoOutput = vOut
                    }
                } catch {
                    NSLog("Failed to add video input/output: \(error)")
                }
            }

            if let aDev = audioDevice {
                do {
                    let aInput = try AVCaptureDeviceInput(device: aDev)
                    if self.session.canAddInput(aInput) {
                        self.session.addInput(aInput)
                        self.audioInput = aInput
                    }

                    let previewOut = AVCaptureAudioPreviewOutput()
                    previewOut.volume = self.isMuted ? 0.0 : 1.0
                    if self.session.canAddOutput(previewOut) {
                        self.session.addOutput(previewOut)
                        self.audioPreviewOutput = previewOut
                    }

                    let aOut = AVCaptureAudioDataOutput()
                    aOut.setSampleBufferDelegate(self, queue: self.recordingQueue)
                    if self.session.canAddOutput(aOut) {
                        self.session.addOutput(aOut)
                        self.audioDataOutput = aOut
                    }
                } catch {
                    NSLog("Failed to add audio input/output: \(error)")
                }
            }

            self.session.commitConfiguration()

            if foundVideo && !self.session.isRunning {
                self.session.startRunning()
            } else if !foundVideo && self.session.isRunning {
                self.session.stopRunning()
            }

            // Lock 1080p60 format AFTER commitConfiguration() & startRunning() so AVFoundation doesn't reset FPS
            if let vDev = videoDevice, foundVideo {
                formatInfo = self.selectBestFormat(for: vDev)
                self.currentFormatSummary = formatInfo
            }

            DispatchQueue.main.async {
                self.emptyLabel.isHidden = foundVideo
                if foundVideo {
                    let audioText = audioDevice != nil ? (self.isMuted ? "Muted" : "Audio On") : "No Audio"
                    self.showHUD("\(self.currentVideoDeviceName) • \(formatInfo) • \(audioText)   [C: Record  F: Full  M: Mute  I: Info]")
                }
            }
        }
    }

    // MARK: - Sample Buffer Delegate (Video + Audio)
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            videoView.renderPixelBuffer(pixelBuffer)

            // Only dispatch to recordingQueue if recording is active (zero overhead otherwise)
            recordingQueue.async { [weak self] in
                guard let self = self, self.isRecording,
                      let writer = self.assetWriter,
                      let vInput = self.videoWriterInput else { return }

                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                if !self.writerSessionStarted {
                    writer.startWriting()
                    writer.startSession(atSourceTime: pts)
                    self.writerSessionStarted = true
                }
                if writer.status == .writing && vInput.isReadyForMoreMediaData {
                    vInput.append(sampleBuffer)
                }
            }
        } else if output === audioDataOutput {
            // Already running on recordingQueue
            guard isRecording, writerSessionStarted,
                  let writer = assetWriter, writer.status == .writing,
                  let aInput = audioWriterInput, aInput.isReadyForMoreMediaData else { return }
            aInput.append(sampleBuffer)
        }
    }

    // MARK: - 1080p60 MP4 Recording
    @objc private func toggleRecordingAction() {
        recordingQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isRecording {
                self.stopRecordingOnQueue()
            } else {
                self.startRecordingOnQueue()
            }
        }
    }

    private func startRecordingOnQueue() {
        guard !isRecording, session.isRunning else {
            DispatchQueue.main.async { [weak self] in
                self?.showHUD("Cannot record: no active HDMI signal")
            }
            return
        }

        let moviesDir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("HDMI Console", isDirectory: true)
        try? FileManager.default.createDirectory(at: moviesDir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let filename = "HDMI_\(formatter.string(from: Date())).mp4"
        let outputURL = moviesDir.appendingPathComponent(filename)

        do {
            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: currentWidth,
                AVVideoHeightKey: currentHeight,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 20_000_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalKey: 60,
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoExpectedSourceFrameRateKey: 60
                ]
            ]
            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            if writer.canAdd(vInput) {
                writer.add(vInput)
            }

            var aInput: AVAssetWriterInput?
            if audioInput != nil {
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 320_000
                ]
                let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                ai.expectsMediaDataInRealTime = true
                if writer.canAdd(ai) {
                    writer.add(ai)
                    aInput = ai
                }
            }

            self.assetWriter = writer
            self.videoWriterInput = vInput
            self.audioWriterInput = aInput
            self.writerSessionStarted = false
            self.currentRecordingURL = outputURL
            self.isRecording = true

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.recordingStartDate = Date()
                self.recLabel.stringValue = "● REC 00:00"
                self.recContainer.isHidden = false
                self.recTimer?.invalidate()
                self.recTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    guard let self = self, let start = self.recordingStartDate else { return }
                    let secs = Int(Date().timeIntervalSince(start))
                    self.recLabel.stringValue = String(format: "● REC %02d:%02d", secs / 60, secs % 60)
                }
                self.showHUD("Recording \(self.currentWidth)×\(self.currentHeight) → Movies/HDMI Console/\(filename)")
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.showHUD("Failed to start recording: \(error.localizedDescription)")
            }
        }
    }

    private func stopRecordingOnQueue() {
        guard isRecording else { return }
        isRecording = false
        let writer = assetWriter
        let savedURL = currentRecordingURL

        videoWriterInput?.markAsFinished()
        audioWriterInput?.markAsFinished()

        assetWriter = nil
        videoWriterInput = nil
        audioWriterInput = nil
        writerSessionStarted = false

        DispatchQueue.main.async { [weak self] in
            self?.recTimer?.invalidate()
            self?.recTimer = nil
            self?.recContainer.isHidden = true
        }

        if let writer = writer, writer.status == .writing {
            let group = DispatchGroup()
            group.enter()
            writer.finishWriting {
                group.leave()
            }
            group.wait()
        }

        if let url = savedURL {
            DispatchQueue.main.async { [weak self] in
                self?.showHUD("Saved recording: Movies/HDMI Console/\(url.lastPathComponent)")
            }
        }
    }

    private func stopRecordingSync() {
        recordingQueue.sync {
            stopRecordingOnQueue()
        }
    }

    // MARK: - Device Discovery
    private func findCaptureVideoDevice() -> AVCaptureDevice? {
        let external = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external],
            mediaType: .video,
            position: .unspecified
        ).devices

        if let ugreen = external.first(where: { $0.localizedName.localizedCaseInsensitiveContains("UGREEN") }) {
            return ugreen
        }
        return external.first(where: {
            !$0.localizedName.localizedCaseInsensitiveContains("iPhone") &&
            !$0.localizedName.localizedCaseInsensitiveContains("OBS")
        }) ?? external.first
    }

    private func findCaptureAudioDevice() -> AVCaptureDevice? {
        let audioDevices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .microphone],
            mediaType: .audio,
            position: .unspecified
        ).devices

        if let ugreen = audioDevices.first(where: { $0.localizedName.localizedCaseInsensitiveContains("UGREEN") }) {
            return ugreen
        }
        return audioDevices.first(where: {
            $0.uniqueID.contains("AppleUSBAudioEngine") ||
            (!$0.localizedName.localizedCaseInsensitiveContains("MacBook") &&
             !$0.localizedName.localizedCaseInsensitiveContains("iPhone"))
        })
    }

    private func selectBestFormat(for device: AVCaptureDevice) -> String {
        let maxTargetWidth: Int32 = prefer720p ? 1280 : 1920
        var bestFormat: AVCaptureDevice.Format?
        var bestPixels: Int32 = 0
        var bestFPS: Double = 0
        var bestIs420v = false

        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            if dims.width > maxTargetWidth { continue }
            let pixels = dims.width * dims.height
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let is420v = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let maxFPS = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0

            let scoreBetter: Bool
            if pixels != bestPixels {
                if bestFPS >= 59 && maxFPS < 59 {
                    scoreBetter = false
                } else if maxFPS >= 59 && bestFPS < 59 {
                    scoreBetter = true
                } else {
                    scoreBetter = pixels > bestPixels
                }
            } else if abs(maxFPS - bestFPS) > 1.0 {
                scoreBetter = maxFPS > bestFPS
            } else {
                scoreBetter = is420v && !bestIs420v
            }

            if scoreBetter {
                bestFormat = format
                bestPixels = pixels
                bestFPS = maxFPS
                bestIs420v = is420v
            }
        }

        guard let chosen = bestFormat else { return "Default" }
        let dims = CMVideoFormatDescriptionGetDimensions(chosen.formatDescription)
        let roundedFPS = Int(round(bestFPS))
        currentWidth = Int(dims.width)
        currentHeight = Int(dims.height)

        do {
            try device.lockForConfiguration()
            device.activeFormat = chosen
            if let range = chosen.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                device.activeVideoMinFrameDuration = range.minFrameDuration
                device.activeVideoMaxFrameDuration = range.minFrameDuration
            }
            device.unlockForConfiguration()
        } catch {
            NSLog("Failed to lock device format: \(error)")
        }

        return "\(dims.width)×\(dims.height) @ \(roundedFPS)fps"
    }

    // MARK: - Device Hot-Plug
    private func registerDeviceNotifications() {
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.configureAndStartSession()
        }

        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if self?.isRecording == true {
                self?.stopRecordingSync()
            }
            self?.configureAndStartSession()
        }
    }

    // MARK: - Display Sleep Prevention
    private func preventDisplaySleep() {
        let reason = "Playing console/PC via HDMI Console" as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &sleepAssertionID
        )
        hasSleepAssertion = (result == kIOReturnSuccess)
    }

    private func releaseDisplaySleep() {
        if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            hasSleepAssertion = false
        }
    }

    // MARK: - Actions & Keyboard Shortcuts
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch chars {
        case "c":
            toggleRecordingAction()
            return true
        case "f":
            toggleFullscreenAction()
            return true
        case "m":
            toggleMuteAction()
            return true
        case "7":
            toggleResolutionAction()
            return true
        case "v":
            toggleVSyncAction()
            return true
        case "s":
            toggleSharpenAction()
            return true
        case "l":
            toggleColorRangeAction()
            return true
        case "b":
            toggleShadowLiftAction()
            return true
        case "r":
            reconnectAction()
            return true
        case "i":
            showInfoAction()
            return true
        case "q":
            NSApp.terminate(nil)
            return true
        default:
            if event.keyCode == 53 && window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
                return true
            }
            return false
        }
    }

    @objc private func toggleFullscreenAction() {
        window.toggleFullScreen(nil)
    }

    @objc private func toggleMuteAction() {
        isMuted.toggle()
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.audioPreviewOutput?.volume = self.isMuted ? 0.0 : 1.0
        }
        showHUD(isMuted ? "Audio Muted (press M to unmute)" : "Audio Unmuted")
    }

    @objc private func toggleResolutionAction() {
        if isRecording {
            showHUD("Stop recording (C) before changing resolution")
            return
        }
        prefer720p.toggle()
        showHUD(prefer720p ? "Switching to 720p60 (Lowest USB Latency)..." : "Switching to 1080p60 (Sharpest)...")
        configureAndStartSession()
    }

    @objc private func toggleVSyncAction() {
        videoView.vsyncEnabled.toggle()
        showHUD(videoView.vsyncEnabled ? "VSync ON (Smoother)" : "VSync OFF (Lowest Latency)")
    }

    @objc private func toggleSharpenAction() {
        videoView.sharpenEnabled.toggle()
        showHUD(videoView.sharpenEnabled ? "Edge-Aware Sharpening ON" : "Edge-Aware Sharpening OFF")
    }

    @objc private func toggleColorRangeAction() {
        videoView.fullRangeEnabled.toggle()
        showHUD(videoView.fullRangeEnabled ? "Color Range: Full (0–255)" : "Color Range: Limited (16–235)")
    }

    @objc private func toggleShadowLiftAction() {
        videoView.shadowLiftEnabled.toggle()
        showHUD(videoView.shadowLiftEnabled ? "Shadow Boost ON" : "Shadow Boost OFF")
    }

    @objc private func reconnectAction() {
        if isRecording {
            stopRecordingSync()
        }
        showHUD("Reconnecting capture card...")
        configureAndStartSession()
    }

    @objc private func showInfoAction() {
        let audioText = isMuted ? "Muted" : "Audio On"
        let vsyncText = videoView.vsyncEnabled ? "VSync On" : "VSync Off"
        showHUD("\(currentVideoDeviceName) • \(currentFormatSummary) • \(vsyncText) • \(audioText)  [C: Rec  7: 720p/1080p  V: VSync  F: Full  M: Mute]")
    }

    private func showHUD(_ text: String) {
        hudHideWorkItem?.cancel()
        hudLabel.stringValue = text
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            hudContainer.animator().alphaValue = 1.0
        }
        let item = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.4
                self?.hudContainer.animator().alphaValue = 0.0
            }
        }
        hudHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        NSCursor.setHiddenUntilMouseMoves(true)
    }
}
