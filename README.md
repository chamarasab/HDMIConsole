# HDMI Console

A lightweight, ultra-low-latency native macOS app for previewing and recording HDMI capture cards (e.g., Xbox Series S, PS5, or PC via UGREEN USB HDMI capture cards) in full-screen Retina resolution.

## Features

- **Zero-hop Direct Metal Rendering (`CAMetalLayer`)**: Renders NV12 (`420v`) frames directly on the capture thread via `CVMetalTextureCache` with no main-thread dispatch or `AVCaptureVideoPreviewLayer` buffering.
- **Edge-Aware Metal Sharpening**: Enhances 1080p text and game details on Retina displays without amplifying dark compression blocks (toggleable with `S`).
- **1080p60 YouTube-Ready Recording**: Hardware-accelerated H.264 (`20 Mbps`) + `320 kbps` AAC (`48 kHz`) MP4 recording with `Rec. 709` color tagging, saved to `~/Movies/HDMI Console/`.
- **Auto-Detection & Hot-Plug**: Automatically selects external USB HDMI video & audio capture devices (prioritizing UGREEN) and reconnects when plugged/unplugged.
- **Sleep Prevention**: Keeps the Mac display awake while playing.

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `C` | Start / Stop 1080p60 MP4 recording |
| `F` (or double-click) | Toggle Fullscreen (`Esc` exits fullscreen) |
| `M` | Mute / Unmute HDMI audio |
| `S` | Toggle edge-aware Metal sharpening |
| `L` | Toggle Full (`0–255`) / Limited (`16–235`) color range |
| `B` | Toggle shadow boost |
| `V` | Toggle VSync (Off by default for lowest latency) |
| `7` | Toggle `720p60` / `1080p60` capture mode |
| `R` | Reconnect capture card |
| `I` | Show device, resolution, FPS, and status HUD |
| `Q` (or `⌘Q`) | Quit |

## Build & Install

Requires macOS 14.0+ (Apple Silicon) and Xcode Command Line Tools (`swiftc`).

```bash
chmod +x build.sh
./build.sh
```

This compiles `Sources/main.swift`, generates the app icon, ad-hoc signs the bundle, and installs `/Applications/HDMIConsole.app`.
