# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

BRDP (Blazing Remote Desktop Protocol) — macOS-to-Windows remote desktop tool. Two components:
- **macOS CLI client** (Swift, ArgumentParser) — manages WireGuard tunnels, launches native BRDP viewer or FreeRDP fallback
- **Windows server** (Python) — screen capture → H.264/HEVC encode → UDP stream, receives input over TCP

## Build & Run

```bash
# Build (macOS client)
swift build
swift build -c release

# Run directly
swift run brdp <subcommand>

# Install binary
cp .build/release/brdp /usr/local/bin/

# Windows server
pip install -r server/requirements.txt
python server/brdp_server.py --fps 60 --bitrate 15000000
```

No test suite exists.

## Architecture

### CLI Structure (swift-argument-parser)

`BRDP.swift` is the `@main` entry point with four subcommands:
- `connect` — dual-mode connection (BRDP custom protocol or RDP fallback). Orchestrates: WireGuard UP → connectivity check → viewer launch → WireGuard DOWN
- `profile` — CRUD for connection profiles (add/list/show/remove/import). Profiles stored as JSON in `~/.config/brdp/profiles/`
- `tunnel` — manual WireGuard tunnel management (up/down/status)
- `setup` — dependency checker/installer (wireguard-tools, freerdp via Homebrew)

### Data Flow (BRDP mode)

```
Windows: ScreenCapture → VideoEncoder (PyAV) → UDP fragments (1300B max)
                                                      ↓
macOS:   FrameAssembler → VTVideoDecoder → MetalVideoDisplay (MTKView)
         ← TCP control (input events, keyframe requests, ping/pong) →
```

### Key Modules

- `BRDPProtocol.swift` — wire format constants, `BRDPVideoPacket` parser, `Data.loadBigEndian` extension
- `BRDPViewer.swift` — the entire viewer pipeline: `FrameAssembler` (UDP reassembly), `VTVideoDecoder` (H.264/HEVC via VideoToolbox), `MetalVideoDisplay` (GPU rendering), `BRDPVideoView` (AppKit input capture), `BRDPSession` (TCP/UDP networking + NSApplication lifecycle)
- `WireGuard.swift` — generates wg-quick configs, calls `sudo wg-quick up/down`, polls for handshake
- `RDPClient.swift` — builds xfreerdp CLI args from `RDPConfig`, performance/codec presets
- `Profile.swift` — `ConnectionProfile` model (WireGuard + RDP + optional BRDP config), `ProfileStore` (JSON file persistence)
- `Shell.swift` — process execution (`run` captures output, `spawn` inherits stdio), interactive prompts

### Custom Protocol

- **Video**: UDP with 16-byte header (magic `0xBD01`, flags, frame ID, fragment index/count, timestamp) + H.264/HEVC payload
- **Control**: TCP with length-prefixed messages (handshake, input events, ping/pong, disconnect, keyframe request)
- **Input**: macOS CGKeyCode sent as-is; server maps to Windows VK codes via `MAC_TO_VK` table
- Fragment size: 1300 bytes (fits inside WireGuard MTU 1420)

### Config Paths

- Profiles: `~/.config/brdp/profiles/<name>.json`
- WireGuard configs: `~/.config/brdp/wg/brdp-<name>.conf`

## Dependencies

- macOS: Swift 5.9+, macOS 13+, `swift-argument-parser` 1.3+
- Runtime: `wireguard-tools` (wg, wg-quick), `freerdp` (xfreerdp) — installed via `brdp setup --install`
- Windows server: Python 3.10+, `mss`, `av` (PyAV), `numpy`, optional `dxcam` for DXGI capture

## Language

README, CLI output, and comments are in Korean. Code identifiers and protocol constants are in English.
