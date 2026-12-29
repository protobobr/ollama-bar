# OllamaBar

A lightweight native macOS menu bar utility for monitoring and controlling **Ollama** (Swift/AppKit, zero external dependencies).

## Features

- **Live status icon** (SF Symbol `cpu`, adapts to light/dark menu bars):
  - `cpu.fill` + **green dot** — model(s) loaded in GPU memory
  - `cpu` — Ollama running, idle
  - `cpu` + **orange dot** — starting, stopping, loading, or unloading
  - dimmed `cpu` + **red dot** — Ollama stopped
- **One-click model loading & unloading** via Ollama's local HTTP API (`http://127.0.0.1:11434`):
  - Click any installed model to load (`keep_alive: -1`, pinned until unloaded or stopped) or unload (`keep_alive: 0`).
  - Displays loaded size, GPU offload %, context length, and expiry status.
  - **Unload All Models** when multiple models are loaded.
- **Self-contained Background Service Manager (`Background Service ▸`)**:
  - **Install / Reinstall / Uninstall Always-On Service** — creates and manages its own LaunchAgent (`~/Library/LaunchAgents/com.ollamabar.ollama.plist`) with `RunAtLoad` + `KeepAlive` that won't be overwritten by Homebrew upgrades. Automatically unloads any conflicting `sh.brew.ollama` agent.
  - **Allow LAN Access (`0.0.0.0:11434`)** toggle — shows your live LAN IP (`http://<ip>:11434`).
  - **Keep Models Loaded (Forever)** toggle (`OLLAMA_KEEP_ALIVE=-1` vs `5m`).
  - **Auto-Warm Model at Login** picker — generates a tiny login warmup helper so your chosen model loads straight onto the GPU after login.
  - **Reveal LaunchAgent in Finder** for full transparency.
- **Service controls**: Start, Stop, and Restart Ollama.
- **Utilities**: Refresh (`⌘R`), Open Ollama Logs, Launch at Login (`SMAppService`).

> **Note:** On Apple Silicon macOS, Metal/MLX GPU access requires a logged-in graphical session, so OllamaBar manages a per-user `LaunchAgent` (not a pre-login `LaunchDaemon`).

## Requirements

- macOS 14.0+ (Apple Silicon `arm64`)
- [Ollama](https://ollama.com/) installed via Homebrew (`brew install ollama`)

## Install from Release DMG

1. Download the latest `OllamaBar-*-arm64.dmg` from [Releases](https://github.com/protobobr/ollama-bar/releases).
2. Open the DMG and drag **OllamaBar.app** into **Applications**.
3. Since the app is ad-hoc signed (not notarized with an Apple Developer ID), macOS Gatekeeper may block the first launch. Either **right-click → Open**, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/OllamaBar.app
   ```
4. Launch **OllamaBar** from Applications (or Spotlight).

## Build from Source

```bash
./build.sh
open /Applications/OllamaBar.app
```

To build without installing into `/Applications`, or to package a DMG locally:

```bash
./build.sh --no-install
./scripts/package_dmg.sh
```

## Releases

Push a version tag to build and publish a GitHub Release with the DMG and SHA-256 checksum:

```bash
git tag v1.1.0
git push origin v1.1.0
```

You can also trigger a release manually from the **Actions → Release DMG** tab.
