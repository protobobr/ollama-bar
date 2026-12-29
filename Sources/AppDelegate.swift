import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let client = OllamaClient()
    private var pollTimer: Timer?

    private var snapshot = OllamaSnapshot()
    private var busyMessage: String?
    private var lastError: String?
    private var isMenuOpen = false
    private var isPolling = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("Ollama Status")
        }

        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        updateIconAndTooltip()
        rebuildMenu()
        startPolling()
        refreshNow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        rebuildMenu()
        refreshNow()
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    // MARK: - Polling

    private func startPolling() {
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    @objc private func handleRefreshClicked() {
        lastError = nil
        refreshNow()
    }

    private func refreshNow() {
        guard !isPolling else { return }
        isPolling = true
        Task {
            let newSnapshot = await client.fetchSnapshot()
            let changed = newSnapshot != self.snapshot
            self.snapshot = newSnapshot
            self.isPolling = false
            self.updateIconAndTooltip()
            if changed {
                self.rebuildMenu()
            }
        }
    }

    // MARK: - Actions

    @objc private func handleToggleModel(_ sender: NSMenuItem) {
        guard let modelName = sender.representedObject as? String else { return }
        guard busyMessage == nil else { return }

        let isLoaded = snapshot.runningModel(named: modelName) != nil
        lastError = nil
        busyMessage = isLoaded ? "Unloading \(modelName)…" : "Loading \(modelName)…"
        updateIconAndTooltip()
        rebuildMenu()

        Task {
            do {
                if isLoaded {
                    try await client.unloadModel(modelName)
                } else {
                    try await client.loadModel(modelName)
                }
            } catch {
                self.lastError = error.localizedDescription
            }
            self.busyMessage = nil
            self.snapshot = await self.client.fetchSnapshot()
            self.updateIconAndTooltip()
            self.rebuildMenu()
        }
    }

    @objc private func handleUnloadAll() {
        guard busyMessage == nil else { return }
        let names = snapshot.runningModels.map(\.name)
        guard !names.isEmpty else { return }

        lastError = nil
        busyMessage = "Unloading all models…"
        updateIconAndTooltip()
        rebuildMenu()

        Task {
            for name in names {
                do {
                    try await client.unloadModel(name)
                } catch {
                    self.lastError = error.localizedDescription
                }
            }
            self.busyMessage = nil
            self.snapshot = await self.client.fetchSnapshot()
            self.updateIconAndTooltip()
            self.rebuildMenu()
        }
    }

    @objc private func handleStartOllama() {
        runServiceAction("start", label: "Starting Ollama…", expectRunning: true)
    }

    @objc private func handleStopOllama() {
        runServiceAction("stop", label: "Stopping Ollama…", expectRunning: false)
    }

    @objc private func handleRestartOllama() {
        runServiceAction("restart", label: "Restarting Ollama…", expectRunning: true)
    }

    private func runServiceAction(_ action: String, label: String, expectRunning: Bool) {
        guard busyMessage == nil else { return }
        lastError = nil
        busyMessage = label
        updateIconAndTooltip()
        rebuildMenu()

        Task {
            do {
                try await client.runBrewService(action)
                // Wait briefly for launchd + Ollama socket to reach expected state.
                for _ in 0..<15 {
                    let s = await self.client.fetchSnapshot()
                    self.snapshot = s
                    if s.isRunning == expectRunning {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                if !expectRunning && self.snapshot.isRunning {
                    self.lastError = "Ollama is still responding (may have been started outside brew services)."
                }
            } catch {
                self.lastError = error.localizedDescription
            }
            self.busyMessage = nil
            self.updateIconAndTooltip()
            self.rebuildMenu()
        }
    }

    @objc private func handleOpenLogs() {
        let logURL = URL(fileURLWithPath: OllamaClient.logPath)
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.open(logURL)
        } else {
            lastError = "Log file not found at \(logURL.path)"
            rebuildMenu()
        }
    }

    @objc private func handleToggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            lastError = nil
        } catch {
            lastError = "Launch at Login failed: \(error.localizedDescription)"
        }
        rebuildMenu()
    }

    @objc private func handleQuitBar() {
        NSApp.terminate(nil)
    }

    // MARK: - UI Rendering

    private var iconState: BarIconState {
        if busyMessage != nil { return .busy }
        if !snapshot.isRunning { return .stopped }
        if !snapshot.runningModels.isEmpty { return .loaded }
        return .idle
    }

    private func updateIconAndTooltip() {
        guard let button = statusItem.button else { return }
        button.image = StatusIcon.makeImage(for: iconState)

        if let busyMessage {
            button.toolTip = "Ollama: \(busyMessage)"
        } else if !snapshot.isRunning {
            button.toolTip = "Ollama: Stopped"
        } else if snapshot.runningModels.isEmpty {
            button.toolTip = "Ollama \(snapshot.version ?? ""): Idle (no models loaded)"
        } else {
            let names = snapshot.runningModels.map(\.name).joined(separator: ", ")
            let mem = ByteFormat.string(snapshot.totalLoadedBytes)
            button.toolTip = "Ollama: \(names) loaded (\(mem))"
        }
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // Status header
        let statusTitle: String
        let statusSubtitle: String?
        if let busyMessage {
            statusTitle = busyMessage
            statusSubtitle = snapshot.isRunning ? "localhost:11434" : nil
        } else if !snapshot.isRunning {
            statusTitle = "Ollama is Stopped"
            statusSubtitle = "Click Start Ollama to launch service"
        } else if snapshot.runningModels.isEmpty {
            let ver = snapshot.version.map { "v\($0)" } ?? "Running"
            statusTitle = "Ollama \(ver) · Idle"
            statusSubtitle = "0 models loaded · localhost:11434"
        } else {
            let count = snapshot.runningModels.count
            let mem = ByteFormat.string(snapshot.totalLoadedBytes)
            let ver = snapshot.version.map { "v\($0)" } ?? "Running"
            statusTitle = "Ollama \(ver) · \(count) Loaded (\(mem))"
            statusSubtitle = "localhost:11434"
        }

        let header = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        if #available(macOS 14.4, *), let statusSubtitle {
            header.subtitle = statusSubtitle
        }
        menu.addItem(header)

        if let lastError {
            let errItem = NSMenuItem(title: "⚠ \(lastError)", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        }

        menu.addItem(.separator())

        // Models section
        if snapshot.isRunning {
            menu.addItem(NSMenuItem.sectionHeader(title: "Models"))

            if snapshot.installedModels.isEmpty {
                let empty = NSMenuItem(title: "No models installed", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                menu.addItem(empty)
            } else {
                let actionsEnabled = busyMessage == nil
                for model in snapshot.installedModels {
                    let running = snapshot.runningModel(named: model.name)
                    let isLoaded = running != nil

                    let actionLabel = isLoaded ? "Unload" : "Load"
                    let item = NSMenuItem(
                        title: "\(model.name) — \(actionLabel)",
                        action: #selector(handleToggleModel(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = model.name
                    item.state = isLoaded ? .on : .off
                    item.isEnabled = actionsEnabled

                    if #available(macOS 14.4, *) {
                        if let running {
                            var parts = ["Loaded", ByteFormat.string(running.size)]
                            if running.gpuPercent > 0 {
                                parts.append("\(running.gpuPercent)% GPU")
                            }
                            if let ctx = running.contextLength {
                                parts.append(ByteFormat.context(ctx))
                            }
                            if let expiry = ByteFormat.relativeExpiry(running.expiresAt) {
                                parts.append(expiry)
                            }
                            item.subtitle = parts.joined(separator: " · ")
                        } else {
                            var parts = [ByteFormat.string(model.size) + " on disk"]
                            if let runner = model.details?.runner, !runner.isEmpty {
                                parts.append(runner)
                            }
                            parts.append("not loaded")
                            item.subtitle = parts.joined(separator: " · ")
                        }
                    }

                    menu.addItem(item)
                }

                if snapshot.runningModels.count > 1 {
                    let unloadAll = NSMenuItem(
                        title: "Unload All Models",
                        action: #selector(handleUnloadAll),
                        keyEquivalent: ""
                    )
                    unloadAll.target = self
                    unloadAll.isEnabled = actionsEnabled
                    menu.addItem(unloadAll)
                }
            }

            menu.addItem(.separator())
        }

        // Service Controls
        let serviceEnabled = busyMessage == nil
        if snapshot.isRunning {
            let stopItem = NSMenuItem(
                title: "Stop Ollama",
                action: #selector(handleStopOllama),
                keyEquivalent: ""
            )
            stopItem.target = self
            stopItem.isEnabled = serviceEnabled
            menu.addItem(stopItem)

            let restartItem = NSMenuItem(
                title: "Restart Ollama",
                action: #selector(handleRestartOllama),
                keyEquivalent: ""
            )
            restartItem.target = self
            restartItem.isEnabled = serviceEnabled
            menu.addItem(restartItem)
        } else {
            let startItem = NSMenuItem(
                title: "Start Ollama",
                action: #selector(handleStartOllama),
                keyEquivalent: ""
            )
            startItem.target = self
            startItem.isEnabled = serviceEnabled
            menu.addItem(startItem)
        }

        menu.addItem(.separator())

        // Utilities
        let refreshItem = NSMenuItem(
            title: "Refresh Status",
            action: #selector(handleRefreshClicked),
            keyEquivalent: "r"
        )
        refreshItem.target = self
        menu.addItem(refreshItem)

        let logsItem = NSMenuItem(
            title: "Open Ollama Logs",
            action: #selector(handleOpenLogs),
            keyEquivalent: ""
        )
        logsItem.target = self
        menu.addItem(logsItem)

        let loginItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(handleToggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit OllamaBar",
            action: #selector(handleQuitBar),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }
}
