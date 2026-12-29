import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let client = OllamaClient()
    private let serviceManager = ServiceManager()
    private var pollTimer: Timer?

    private var snapshot = OllamaSnapshot()
    private var serviceConfig = ManagedServiceConfig()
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

        serviceConfig = serviceManager.readConfig()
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
        serviceConfig = serviceManager.readConfig()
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
        serviceConfig = serviceManager.readConfig()
        refreshNow()
    }

    private func refreshNow() {
        guard !isPolling else { return }
        isPolling = true
        Task {
            let newSnapshot = await client.fetchSnapshot()
            let newConfig = serviceManager.readConfig()
            let changed = newSnapshot != self.snapshot || newConfig != self.serviceConfig
            self.snapshot = newSnapshot
            self.serviceConfig = newConfig
            self.isPolling = false
            self.updateIconAndTooltip()
            if changed {
                self.rebuildMenu()
            }
        }
    }

    // MARK: - Model Actions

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

    // MARK: - Service Lifecycle Actions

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
                try await serviceManager.controlOllama(action)
                await self.waitForRunningState(expectRunning)
                if !expectRunning && self.snapshot.isRunning {
                    self.lastError = "Ollama is still responding (may have been started outside the LaunchAgent)."
                }
            } catch {
                self.lastError = error.localizedDescription
            }
            self.busyMessage = nil
            self.serviceConfig = self.serviceManager.readConfig()
            self.updateIconAndTooltip()
            self.rebuildMenu()
        }
    }

    @objc private func handleInstallService() {
        guard busyMessage == nil else { return }
        var cfg = serviceManager.readConfig()
        // On first install, default warmup to the first installed model if none picked yet.
        if cfg.warmupModel == nil, snapshot.installedModels.count == 1 {
            cfg.warmupModel = snapshot.installedModels[0].name
        }
        applyInstall(cfg, label: "Installing always-on service…")
    }

    @objc private func handleUninstallService() {
        guard busyMessage == nil else { return }
        lastError = nil
        busyMessage = "Uninstalling service…"
        updateIconAndTooltip()
        rebuildMenu()

        Task {
            do {
                try await serviceManager.uninstallService()
                await self.waitForRunningState(false)
            } catch {
                self.lastError = error.localizedDescription
            }
            self.busyMessage = nil
            self.serviceConfig = self.serviceManager.readConfig()
            self.updateIconAndTooltip()
            self.rebuildMenu()
        }
    }

    @objc private func handleToggleAllowLAN() {
        var cfg = serviceManager.readConfig()
        cfg.allowLAN.toggle()
        if cfg.isInstalled {
            applyInstall(cfg, label: cfg.allowLAN ? "Enabling LAN access…" : "Restricting to localhost…")
        } else {
            UserDefaults.standard.set(cfg.allowLAN, forKey: "allowLAN")
            serviceConfig = cfg
            rebuildMenu()
        }
    }

    @objc private func handleToggleKeepForever() {
        var cfg = serviceManager.readConfig()
        cfg.keepLoadedForever.toggle()
        if cfg.isInstalled {
            applyInstall(cfg, label: "Updating keep-alive setting…")
        } else {
            UserDefaults.standard.set(cfg.keepLoadedForever, forKey: "keepLoadedForever")
            serviceConfig = cfg
            rebuildMenu()
        }
    }

    @objc private func handleSelectWarmupModel(_ sender: NSMenuItem) {
        let model = sender.representedObject as? String
        lastError = nil
        busyMessage = model.map { "Setting auto-warm to \($0)…" } ?? "Disabling auto-warm…"
        updateIconAndTooltip()
        rebuildMenu()

        Task {
            do {
                try await serviceManager.updateWarmupModel(model, runNow: false)
            } catch {
                self.lastError = error.localizedDescription
            }
            self.busyMessage = nil
            self.serviceConfig = self.serviceManager.readConfig()
            self.updateIconAndTooltip()
            self.rebuildMenu()
        }
    }

    private func applyInstall(_ config: ManagedServiceConfig, label: String) {
        lastError = nil
        busyMessage = label
        updateIconAndTooltip()
        rebuildMenu()

        Task {
            do {
                try await serviceManager.installService(config, runWarmupNow: true)
                await self.waitForRunningState(true)
            } catch {
                self.lastError = error.localizedDescription
            }
            self.busyMessage = nil
            self.serviceConfig = self.serviceManager.readConfig()
            self.updateIconAndTooltip()
            self.rebuildMenu()
        }
    }

    private func waitForRunningState(_ expectRunning: Bool) async {
        for _ in 0..<15 {
            let s = await client.fetchSnapshot()
            snapshot = s
            if s.isRunning == expectRunning {
                break
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    // MARK: - Utilities

    @objc private func handleRevealServicePlist() {
        let url = ServiceManager.servicePlistURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(ServiceManager.launchAgentsDir)
        }
    }

    @objc private func handleOpenLogs() {
        let logURL = URL(fileURLWithPath: ServiceManager.logPath)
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

    private var endpointLabel: String {
        if serviceConfig.allowLAN, let ip = ServiceManager.localLANIP() {
            return "\(ip):11434"
        }
        return "localhost:11434"
    }

    private func updateIconAndTooltip() {
        guard let button = statusItem.button else { return }
        button.image = StatusIcon.makeImage(for: iconState)

        if let busyMessage {
            button.toolTip = "Ollama: \(busyMessage)"
        } else if !snapshot.isRunning {
            button.toolTip = "Ollama: Stopped"
        } else if snapshot.runningModels.isEmpty {
            button.toolTip = "Ollama \(snapshot.version ?? ""): Idle (\(endpointLabel))"
        } else {
            let names = snapshot.runningModels.map(\.name).joined(separator: ", ")
            let mem = ByteFormat.string(snapshot.totalLoadedBytes)
            button.toolTip = "Ollama: \(names) loaded (\(mem)) · \(endpointLabel)"
        }
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // Status header
        let statusTitle: String
        let statusSubtitle: String?
        if let busyMessage {
            statusTitle = busyMessage
            statusSubtitle = snapshot.isRunning ? endpointLabel : nil
        } else if !snapshot.isRunning {
            statusTitle = "Ollama is Stopped"
            statusSubtitle = serviceConfig.isInstalled
                ? "Managed service installed · Click Start Ollama"
                : "Click Start Ollama or install the always-on service"
        } else if snapshot.runningModels.isEmpty {
            let ver = snapshot.version.map { "v\($0)" } ?? "Running"
            statusTitle = "Ollama \(ver) · Idle"
            statusSubtitle = "0 models loaded · \(endpointLabel)"
        } else {
            let count = snapshot.runningModels.count
            let mem = ByteFormat.string(snapshot.totalLoadedBytes)
            let ver = snapshot.version.map { "v\($0)" } ?? "Running"
            statusTitle = "Ollama \(ver) · \(count) Loaded (\(mem))"
            statusSubtitle = endpointLabel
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

        // Background Service submenu
        let bgItem = NSMenuItem(title: "Background Service", action: nil, keyEquivalent: "")
        bgItem.submenu = buildServiceSubmenu(enabled: serviceEnabled)
        menu.addItem(bgItem)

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

    private func buildServiceSubmenu(enabled: Bool) -> NSMenu {
        let sub = NSMenu()
        sub.autoenablesItems = false

        let status = NSMenuItem(
            title: serviceConfig.isInstalled
                ? "Always-On Service: Installed"
                : (serviceConfig.usesHomebrewAgent ? "Using Homebrew Service" : "Always-On Service: Not Installed"),
            action: nil,
            keyEquivalent: ""
        )
        status.isEnabled = false
        if #available(macOS 14.4, *) {
            status.subtitle = serviceConfig.isInstalled
                ? "Survives Homebrew upgrades · auto-restarts on crash"
                : "Install to manage LAN access, keep-alive & auto-warm"
        }
        sub.addItem(status)
        sub.addItem(.separator())

        let installItem = NSMenuItem(
            title: serviceConfig.isInstalled ? "Reinstall / Update Service" : "Install Always-On Service",
            action: #selector(handleInstallService),
            keyEquivalent: ""
        )
        installItem.target = self
        installItem.isEnabled = enabled
        sub.addItem(installItem)

        if serviceConfig.isInstalled {
            let uninstallItem = NSMenuItem(
                title: "Uninstall Always-On Service",
                action: #selector(handleUninstallService),
                keyEquivalent: ""
            )
            uninstallItem.target = self
            uninstallItem.isEnabled = enabled
            sub.addItem(uninstallItem)
        }

        sub.addItem(.separator())

        let lanItem = NSMenuItem(
            title: "Allow LAN Access (0.0.0.0:11434)",
            action: #selector(handleToggleAllowLAN),
            keyEquivalent: ""
        )
        lanItem.target = self
        lanItem.state = serviceConfig.allowLAN ? .on : .off
        lanItem.isEnabled = enabled
        if #available(macOS 14.4, *), serviceConfig.allowLAN, let ip = ServiceManager.localLANIP() {
            lanItem.subtitle = "Reachable at http://\(ip):11434"
        }
        sub.addItem(lanItem)

        let keepItem = NSMenuItem(
            title: "Keep Models Loaded (Forever)",
            action: #selector(handleToggleKeepForever),
            keyEquivalent: ""
        )
        keepItem.target = self
        keepItem.state = serviceConfig.keepLoadedForever ? .on : .off
        keepItem.isEnabled = enabled
        if #available(macOS 14.4, *) {
            keepItem.subtitle = serviceConfig.keepLoadedForever
                ? "OLLAMA_KEEP_ALIVE=-1"
                : "Auto-unloads after 5m idle"
        }
        sub.addItem(keepItem)

        // Auto-Warm Model submenu
        let warmItem = NSMenuItem(title: "Auto-Warm Model at Login", action: nil, keyEquivalent: "")
        let warmSub = NSMenu()
        warmSub.autoenablesItems = false

        let noneItem = NSMenuItem(
            title: "None",
            action: #selector(handleSelectWarmupModel(_:)),
            keyEquivalent: ""
        )
        noneItem.target = self
        noneItem.representedObject = nil
        noneItem.state = (serviceConfig.warmupModel == nil) ? .on : .off
        noneItem.isEnabled = enabled
        warmSub.addItem(noneItem)

        if !snapshot.installedModels.isEmpty {
            warmSub.addItem(.separator())
            for model in snapshot.installedModels {
                let mItem = NSMenuItem(
                    title: model.name,
                    action: #selector(handleSelectWarmupModel(_:)),
                    keyEquivalent: ""
                )
                mItem.target = self
                mItem.representedObject = model.name
                mItem.state = (serviceConfig.warmupModel == model.name) ? .on : .off
                mItem.isEnabled = enabled
                warmSub.addItem(mItem)
            }
        }
        warmItem.submenu = warmSub
        sub.addItem(warmItem)

        sub.addItem(.separator())

        let revealItem = NSMenuItem(
            title: "Reveal LaunchAgent in Finder",
            action: #selector(handleRevealServicePlist),
            keyEquivalent: ""
        )
        revealItem.target = self
        sub.addItem(revealItem)

        return sub
    }
}
