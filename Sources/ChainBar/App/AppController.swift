import AppKit
import CoreGraphics
import Foundation
import Network
import ServiceManagement

enum ConfigStore {
    static var configURL: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("ChainBar", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    static func load() -> AppConfig {
        let url = configURL
        guard let data = try? Data(contentsOf: url) else {
            let initial = AppConfig.initialDefault()
            save(initial)
            return initial
        }
        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode(AppConfig.self, from: data),
           decoded.schemaVersion == AppConfig.currentSchemaVersion,
           !decoded.monitors.isEmpty {
            // Re-save seamlessly if legacy rpcURL was migrated to rpcPool
            if let raw = String(data: data, encoding: .utf8), !raw.contains("\"rpcPool\"") {
                save(decoded)
            }
            return decoded
        }
        var fresh = AppConfig.initialDefault()
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let mons = obj["monitors"] as? [[String: Any]],
           let first = mons.first {
            if let rpc = first["rpcURL"] as? String, !rpc.isEmpty {
                fresh.monitors[0].rpcPool = RPCPoolConfig(
                    endpoints: [RPCEndpoint(label: "主节点", url: rpc, enabled: true)]
                )
            }
            if let addr = first["accountAddress"] as? String, !addr.isEmpty {
                fresh.monitors[0].accountAddress = addr
            }
        }
        save(fresh)
        return fresh
    }

    static func save(_ config: AppConfig) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config) else { return }
        try? data.write(to: configURL, options: .atomic)
    }
}

@MainActor
final class AppController: ObservableObject {
    @Published var config: AppConfig
    @Published var state: MonitorLoadState = .idle
    @Published var isRefreshing: Bool = false
    @Published var claimGasReport: ClaimGasReport? = nil
    @Published var isRefreshingGas: Bool = false
    @Published var lastFetchWasLightweight: Bool = false
    @Published var staleSkipNote: String? = nil
    @Published var launchAtLoginEnabled: Bool = false
    @Published var launchAtLoginNote: String? = nil

    var onStatusBarUpdate: ((StatusBarRenderedContent, FreshnessLevel, Bool, StatusBarDisplayOptions) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var fetchTask: Task<Void, Never>?
    private var freshnessTask: Task<Void, Never>?
    private var gasPollTask: Task<Void, Never>?
    private var gasFetchTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "art.ethever.ChainBar.network-monitor", qos: .utility)
    private var isNetworkReachable: Bool = true
    private var isSystemAsleep: Bool = false
    private var isScreenAsleep: Bool = false
    private var lastSleepEventAt: Date = .distantPast
    private var currentFetchStartedAt: Date = .distantPast
    private var activeSurfaceCount: Int = 0
    private var lastFullRefreshAt: Date = .distantPast
    private let backgroundFullRefreshInterval: TimeInterval = 300 // 5 min
    private var powerObservers: [NSObjectProtocol] = []

    init(config: AppConfig = ConfigStore.load()) {
        self.config = config
        refreshLaunchAtLoginStatus()
        observePowerEvents()
    }

    func shutdown() {
        pollTask?.cancel()
        fetchTask?.cancel()
        freshnessTask?.cancel()
        gasPollTask?.cancel()
        gasFetchTask?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        let nc = NSWorkspace.shared.notificationCenter
        for obs in powerObservers {
            nc.removeObserver(obs)
        }
        powerObservers.removeAll()
    }

    var activeMonitor: MonitorItemConfig {
        config.activeMonitor
    }

    func start() {
        startNetworkMonitor()
        refreshNow(mode: .full, forceDiscovery: true)
        restartPollingLoop()
        if activeMonitor.statusBarDisplay.showClaimGasInPopover {
            refreshGasNow(force: false)
        }
        restartGasPollingLoop()
        scheduleNextFreshnessTransition()
    }

    func surfaceDidOpen() {
        // User explicitly interacted with UI — system & display are definitely awake
        let wasPaused = isSystemAsleep || isScreenAsleep
        isSystemAsleep = false
        isScreenAsleep = false
        activeSurfaceCount += 1
        notifyStatusBar()
        if wasPaused || (pollTask == nil && canRunNetworkLoops) {
            restartPollingLoop()
            restartGasPollingLoop()
        }
        scheduleNextFreshnessTransition()
        if Date().timeIntervalSince(lastFullRefreshAt) > 10 || state.latestSnapshot == nil {
            refreshNow(mode: .full, forceDiscovery: false)
        }
        if activeMonitor.statusBarDisplay.showClaimGasInPopover {
            let gasInterval = activeMonitor.gasRefreshIntervalSeconds
            if claimGasReport == nil {
                refreshGasNow(force: false)
            } else if gasInterval > 0, let report = claimGasReport, report.updateAgeSeconds() >= gasInterval {
                refreshGasNow(force: false)
            }
        }
    }

    func surfaceDidClose() {
        activeSurfaceCount = max(0, activeSurfaceCount - 1)
    }

    func selectActiveMonitor(_ id: UUID) {
        guard config.monitors.contains(where: { $0.id == id }) else { return }
        config.activeMonitorID = id
        ConfigStore.save(config)
        state = .loading
        claimGasReport = nil
        notifyStatusBar()
        refreshNow(mode: .full, forceDiscovery: true)
        restartPollingLoop()
        if activeMonitor.statusBarDisplay.showClaimGasInPopover {
            refreshGasNow(force: true)
        }
        restartGasPollingLoop()
    }

    func saveMonitor(_ item: MonitorItemConfig, makeActive: Bool = false) {
        let oldActive = activeMonitor
        if let idx = config.monitors.firstIndex(where: { $0.id == item.id }) {
            config.monitors[idx] = item
        } else {
            config.monitors.append(item)
        }
        if makeActive {
            config.activeMonitorID = item.id
        }
        ConfigStore.save(config)
        if config.activeMonitorID == item.id {
            notifyStatusBar()

            let queryTargetChanged = oldActive.id != item.id
                || oldActive.kind != item.kind
                || oldActive.accountAddress != item.accountAddress
                || oldActive.multicall3Address != item.multicall3Address
                || oldActive.aeroOptions != item.aeroOptions
                || oldActive.tokenBalanceOptions != item.tokenBalanceOptions
                || oldActive.customCallOptions != item.customCallOptions

            let needsNetworkRefresh = makeActive
                || queryTargetChanged
                || oldActive.rpcPool != item.rpcPool

            if queryTargetChanged {
                // Reset local block watermark (0) when switching monitor/account/chain/query params;
                // NOTE: adding backup RPCs on the same chain keeps the local watermark so stale fast nodes are immediately skipped!
                staleSkipNote = nil
                state = .loading
                notifyStatusBar()
            }
            if needsNetworkRefresh {
                refreshNow(mode: .full, forceDiscovery: true)
            }
            if oldActive.refreshIntervalSeconds != item.refreshIntervalSeconds
                || oldActive.rpcPool != item.rpcPool
                || makeActive
                || (pollTask == nil && canRunNetworkLoops) {
                restartPollingLoop()
            }
            let gasConfigChanged = queryTargetChanged
                || oldActive.rpcPool != item.rpcPool
                || oldActive.gasRefreshIntervalSeconds != item.gasRefreshIntervalSeconds
                || oldActive.statusBarDisplay.showClaimGasInPopover != item.statusBarDisplay.showClaimGasInPopover
                || makeActive
            if gasConfigChanged {
                if queryTargetChanged {
                    claimGasReport = nil
                }
                if item.statusBarDisplay.showClaimGasInPopover {
                    refreshGasNow(force: true)
                }
                restartGasPollingLoop()
            }
        }
    }

    func resetMonotonicWatermarkAndRefresh() {
        staleSkipNote = nil
        state = .loading
        notifyStatusBar()
        refreshNow(mode: .full, forceDiscovery: true)
    }

    @discardableResult
    func addMonitor(from template: TemplateKind) -> MonitorItemConfig {
        var item = MonitorItemConfig.fromTemplate(template)
        let sameKindCount = config.monitors.filter { $0.kind == template }.count
        if sameKindCount > 0 {
            item.name = "\(item.name) #\(sameKindCount + 1)"
        }
        config.monitors.append(item)
        ConfigStore.save(config)
        return item
    }

    func deleteMonitor(_ id: UUID) {
        guard config.monitors.count > 1 else { return }
        config.monitors.removeAll { $0.id == id }
        if config.activeMonitorID == id, let first = config.monitors.first {
            config.activeMonitorID = first.id
        }
        ConfigStore.save(config)
        state = .loading
        claimGasReport = nil
        refreshNow(mode: .full, forceDiscovery: true)
        restartPollingLoop()
        if activeMonitor.statusBarDisplay.showClaimGasInPopover {
            refreshGasNow(force: true)
        }
        restartGasPollingLoop()
    }

    func refreshGasNow(force: Bool = false) {
        let monitor = activeMonitor
        guard force || monitor.statusBarDisplay.showClaimGasInPopover else { return }
        gasFetchTask?.cancel()
        isRefreshingGas = true
        gasFetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let report = try await RustCoreBridge.estimateClaimGas(config: monitor)
                guard !Task.isCancelled else { return }
                guard self.activeMonitor.id == monitor.id else { return }
                self.claimGasReport = report
                self.isRefreshingGas = false
            } catch {
                guard !Task.isCancelled else { return }
                guard self.activeMonitor.id == monitor.id else { return }
                self.isRefreshingGas = false
            }
        }
    }

    func refreshNow(mode: FetchMode? = nil, forceDiscovery: Bool = false, cancelInFlight: Bool = true) {
        if !cancelInFlight && isRefreshing && Date().timeIntervalSince(currentFetchStartedAt) < 45 {
            // Do not kill an active slow/offline fetch on periodic ticks (avoids 15s-poll vs 16s-timeout livelock);
            // still refresh status bar freshness color immediately.
            notifyStatusBar()
            return
        }

        let monitor = activeMonitor
        let previous = state.latestSnapshot

        if !isNetworkReachable && !isLoopbackOnlyMonitor(monitor) {
            fetchTask?.cancel()
            isRefreshing = false
            staleSkipNote = nil
            state = .failed("当前网络已断开，等待重新联网…", lastSnapshot: previous)
            notifyStatusBar()
            return
        }

        fetchTask?.cancel()

        let effectiveMode: FetchMode
        if let mode {
            effectiveMode = mode
        } else if forceDiscovery || previous == nil || activeSurfaceCount > 0 {
            effectiveMode = .full
        } else if Date().timeIntervalSince(lastFullRefreshAt) >= backgroundFullRefreshInterval {
            effectiveMode = .full
        } else {
            effectiveMode = .lightweight
        }

        isRefreshing = true
        currentFetchStartedAt = Date()
        if state == .idle {
            state = .loading
            notifyStatusBar()
        }

        let isManual = (mode == .full && forceDiscovery)
        let startedAt = Date()

        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await RustCoreBridge.fetchSnapshot(
                    config: monitor,
                    mode: effectiveMode,
                    lastSnapshot: previous
                )
                guard !Task.isCancelled else { return }
                guard self.activeMonitor.id == monitor.id else { return }
                if isManual {
                    let elapsed = Date().timeIntervalSince(startedAt)
                    if elapsed < 0.25 {
                        try? await Task.sleep(for: .milliseconds(Int((0.25 - elapsed) * 1000)))
                    }
                }
                self.persistAutoPinnedIfNeeded(monitorID: monitor.id, autoPinned: snapshot.autoPinnedBySourceID)
                self.state = .loaded(snapshot)
                self.staleSkipNote = nil
                self.lastFetchWasLightweight = (effectiveMode == .lightweight)
                if effectiveMode == .full {
                    self.lastFullRefreshAt = Date()
                }
                self.isRefreshing = false
                self.notifyStatusBar()
            } catch let poolErr as RPCPoolError {
                guard !Task.isCancelled else { return }
                guard self.activeMonitor.id == monitor.id else { return }
                let last = self.state.latestSnapshot
                if case .staleBlock = poolErr, let last {
                    // Preserve higher-block snapshot; never roll back or falsely flash red immediately
                    self.state = .loaded(last)
                    self.staleSkipNote = poolErr.localizedDescription
                } else {
                    self.staleSkipNote = nil
                    self.state = .failed(poolErr.localizedDescription, lastSnapshot: last)
                }
                self.isRefreshing = false
                self.notifyStatusBar()
            } catch {
                guard !Task.isCancelled else { return }
                guard self.activeMonitor.id == monitor.id else { return }
                let last = self.state.latestSnapshot
                self.staleSkipNote = nil
                self.state = .failed(error.localizedDescription, lastSnapshot: last)
                self.isRefreshing = false
                self.notifyStatusBar()
            }
        }
    }

    func probeEndpoint(_ endpoint: RPCEndpoint, multicall3Address: String) async -> RPCEndpointProbeResult {
        await RustCoreBridge.probeEndpoint(endpoint, multicall3Address: multicall3Address)
    }

    func probeAllEnabled(pool: RPCPoolConfig, multicall3Address: String) async -> [UUID: RPCEndpointProbeResult] {
        await RustCoreBridge.probeAllEnabled(pool: pool, multicall3Address: multicall3Address)
    }

    func discoverStakedPositions(for source: AeroChainSource) async throws -> (positions: [DiscoveredStakedPosition], scannedGaugeCount: Int) {
        try await RustCoreBridge.discoverStakedPositions(for: source)
    }

    /// 一次性将旧版配置首次自动发现的仓位固化到 config.json，之后运行期永不重复扫厂
    private func persistAutoPinnedIfNeeded(monitorID: UUID, autoPinned: [UUID: [PinnedAeroPosition]]) {
        guard !autoPinned.isEmpty,
              let mIdx = config.monitors.firstIndex(where: { $0.id == monitorID }) else {
            return
        }
        var changed = false
        if let primaryPins = autoPinned[monitorID] {
            config.monitors[mIdx].aeroOptions.primaryPinnedPositions = primaryPins
            config.monitors[mIdx].aeroOptions.primaryHasCompletedPositionScan = true
            config.monitors[mIdx].aeroOptions.primarySelectedTokenIDs = primaryPins.map(\.tokenID)
            changed = true
        }
        for eIdx in config.monitors[mIdx].aeroOptions.extraSources.indices {
            let sid = config.monitors[mIdx].aeroOptions.extraSources[eIdx].id
            if let extraPins = autoPinned[sid] {
                config.monitors[mIdx].aeroOptions.extraSources[eIdx].pinnedPositions = extraPins
                config.monitors[mIdx].aeroOptions.extraSources[eIdx].hasCompletedPositionScan = true
                config.monitors[mIdx].aeroOptions.extraSources[eIdx].selectedTokenIDs = extraPins.map(\.tokenID)
                changed = true
            }
        }
        if changed {
            ConfigStore.save(config)
        }
    }

    func copySummaryToClipboard() {
        guard let snap = state.latestSnapshot else { return }
        var lines: [String] = [
            "[\(activeMonitor.name)] \(snap.heroPrimaryValue)" + (snap.heroSecondaryValue.map { " (\($0))" } ?? "")
        ]
        if snap.chainHeads.count > 1 {
            let headLine = snap.chainHeads.map { "\($0.label) #\($0.blockNumber) (\($0.usedRPCLabel))" }.joined(separator: " · ")
            lines.append("多链区块: \(headLine)")
        } else {
            lines.append("区块 #\(snap.blockNumber) (\(NumberFormatterUtil.formatRelativeAge(snap.blockAgeSeconds()))) · 节点 \(snap.usedRPCLabel)")
        }
        if let rate = snap.dailyRateText {
            lines.append("产出速率: \(rate)")
        }
        if let src = snap.priceSourceSummary {
            lines.append("链上价格源: \(src)")
        }
        let showPosID = activeMonitor.statusBarDisplay.showPositionID
        let multiChain = snap.chainHeads.count > 1
        for pos in snap.aeroPositions {
            let status = pos.inRange ? "区间内" : "超出区间"
            let liq = pos.liquidityUSD.map { NumberFormatterUtil.formatUSD($0) } ?? "-"
            let chainPrefix = multiChain && !pos.chainLabel.isEmpty ? "[\(pos.chainLabel)] " : ""
            let idPrefix = showPosID ? "#\(pos.tokenID) " : ""
            lines.append("\(chainPrefix)\(idPrefix)\(pos.token0Symbol)/\(pos.token1Symbol) (tickSpacing \(pos.tickSpacing), \(status)): 流动性 \(liq), 待领 \(NumberFormatterUtil.formatToken(pos.earnedReward))")
        }
        if let gasReport = claimGasReport, !gasReport.chains.isEmpty {
            let gasLines = gasReport.chains.compactMap { c -> String? in
                guard c.error == nil else { return nil }
                let s = c.slow.usdCost.map { NumberFormatterUtil.formatGasUSD($0) } ?? "\(NumberFormatterUtil.formatGwei(c.slow.totalFeeGwei))g"
                let m = c.standard.usdCost.map { NumberFormatterUtil.formatGasUSD($0) } ?? "\(NumberFormatterUtil.formatGwei(c.standard.totalFeeGwei))g"
                let f = c.fast.usdCost.map { NumberFormatterUtil.formatGasUSD($0) } ?? "\(NumberFormatterUtil.formatGwei(c.fast.totalFeeGwei))g"
                return "[\(c.chainLabel)] 慢 \(s) / 中 \(m) / 快 \(f)"
            }
            if !gasLines.isEmpty {
                lines.append("Claim Gas: \(gasLines.joined(separator: " · "))")
            }
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            launchAtLoginNote = nil
        } catch {
            launchAtLoginNote = "开机自启需从 ChainBar.app 启动并在系统设置允许：\(error.localizedDescription)"
        }
        refreshLaunchAtLoginStatus()
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    // MARK: - Private

    static func isLoopbackURL(_ urlString: String) -> Bool {
        guard let host = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private func isLoopbackOnlyMonitor(_ monitor: MonitorItemConfig) -> Bool {
        var urls = monitor.rpcPool.enabledEndpoints.map(\.url)
        if monitor.kind == .aeroRewards {
            for extra in monitor.aeroOptions.extraSources where extra.enabled {
                urls.append(contentsOf: extra.rpcPool.enabledEndpoints.map(\.url))
            }
            if monitor.aeroOptions.pricePool.useIndependentRPC,
               let custom = monitor.aeroOptions.pricePool.customRPCPool {
                urls.append(contentsOf: custom.enabledEndpoints.map(\.url))
            }
        }
        return !urls.isEmpty && urls.allSatisfy(Self.isLoopbackURL)
    }

    private func isEffectivelyPausedForPower() -> Bool {
        if !isSystemAsleep && !isScreenAsleep {
            return false
        }
        // Self-heal if macOS delivered sleep/wake notifications out of order (e.g. Dark Wake / lid race):
        // if main display is awake and >3s has elapsed since the last sleep event, resume automatically.
        let displayAwake = (CGDisplayIsAsleep(CGMainDisplayID()) == 0)
        if displayAwake && Date().timeIntervalSince(lastSleepEventAt) > 3.0 {
            isSystemAsleep = false
            isScreenAsleep = false
            return false
        }
        return true
    }

    private var canRunNetworkLoops: Bool {
        !isEffectivelyPausedForPower() && (isNetworkReachable || isLoopbackOnlyMonitor(activeMonitor))
    }

    /// Cancels ALL background timers & in-flight tasks so ChainBar causes 0.0 idle wakeups while screen is off or Mac is asleep.
    private func suspendAllTimersForPower() {
        pollTask?.cancel(); pollTask = nil
        gasPollTask?.cancel(); gasPollTask = nil
        freshnessTask?.cancel(); freshnessTask = nil
        fetchTask?.cancel(); fetchTask = nil
        gasFetchTask?.cancel(); gasFetchTask = nil
        isRefreshing = false
        isRefreshingGas = false
    }

    /// One-shot exact-deadline scheduler: wakes ONLY at the exact 21s (yellow) or 60s (red) threshold.
    /// During healthy polling (every 15s) or once `.critical` / offline / asleep, this fires ZERO times.
    private func scheduleNextFreshnessTransition() {
        freshnessTask?.cancel()
        freshnessTask = nil
        guard !isEffectivelyPausedForPower() else { return }
        guard case .loaded(let snap) = state,
              let delay = snap.nextFreshnessTransitionDelay() else {
            return
        }
        freshnessTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int((delay * 1000.0).rounded(.up))), tolerance: .milliseconds(250))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.freshnessTask = nil
            guard !self.isEffectivelyPausedForPower() else { return }
            self.notifyStatusBar()
        }
    }

    private func startNetworkMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasReachable = self.isNetworkReachable
                self.isNetworkReachable = reachable

                if !reachable {
                    if !self.isLoopbackOnlyMonitor(self.activeMonitor) {
                        // Offline: pause poll & freshness timers completely (0 idle wakeups offline!) and turn red immediately
                        self.pollTask?.cancel(); self.pollTask = nil
                        self.gasPollTask?.cancel(); self.gasPollTask = nil
                        self.freshnessTask?.cancel(); self.freshnessTask = nil
                        self.fetchTask?.cancel(); self.fetchTask = nil
                        self.gasFetchTask?.cancel(); self.gasFetchTask = nil
                        self.isRefreshing = false
                        self.isRefreshingGas = false
                        self.staleSkipNote = nil
                        self.state = .failed("当前网络已断开，等待重新联网…", lastSnapshot: self.state.latestSnapshot)
                        self.notifyStatusBar()
                    }
                } else if !wasReachable {
                    // Self-heal display wake if network reconnected right after opening the lid
                    if CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
                        self.isSystemAsleep = false
                        self.isScreenAsleep = false
                    }
                    if !self.isEffectivelyPausedForPower() {
                        self.restartPollingLoop()
                        self.restartGasPollingLoop()
                        self.refreshNow(mode: .full, forceDiscovery: false, cancelInFlight: true)
                        if self.activeMonitor.statusBarDisplay.showClaimGasInPopover,
                           self.activeMonitor.gasRefreshIntervalSeconds > 0 {
                            self.refreshGasNow(force: false)
                        }
                    }
                }
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    private func restartPollingLoop() {
        pollTask?.cancel()
        pollTask = nil
        guard canRunNetworkLoops else { return }
        let interval = max(5, activeMonitor.refreshIntervalSeconds)
        let tol = max(2, interval / 5)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(interval), tolerance: .seconds(tol))
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }
                if self.canRunNetworkLoops {
                    self.notifyStatusBar()
                    self.refreshNow(mode: nil, forceDiscovery: false, cancelInFlight: false)
                } else {
                    break
                }
            }
        }
    }

    private func restartGasPollingLoop() {
        gasPollTask?.cancel()
        gasPollTask = nil
        let monitor = activeMonitor
        guard canRunNetworkLoops,
              monitor.statusBarDisplay.showClaimGasInPopover,
              monitor.gasRefreshIntervalSeconds > 0 else {
            return
        }
        let interval = max(30, monitor.gasRefreshIntervalSeconds)
        let tol = max(5, interval / 10)
        gasPollTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(interval), tolerance: .seconds(tol))
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }
                if self.canRunNetworkLoops && self.activeMonitor.statusBarDisplay.showClaimGasInPopover {
                    self.refreshGasNow(force: false)
                } else {
                    break
                }
            }
        }
    }

    private func handleWakeResume() {
        // Immediately re-evaluate snapshot age (turns red right away if Mac was closed >60s & is offline!)
        notifyStatusBar()
        if canRunNetworkLoops {
            if pollTask == nil { restartPollingLoop() }
            if gasPollTask == nil { restartGasPollingLoop() }
            let allowCancel = Date().timeIntervalSince(currentFetchStartedAt) > 1.5
            refreshNow(mode: nil, forceDiscovery: false, cancelInFlight: allowCancel)
            if activeMonitor.statusBarDisplay.showClaimGasInPopover,
               activeMonitor.gasRefreshIntervalSeconds > 0,
               !isRefreshingGas {
                refreshGasNow(force: false)
            }
        } else if !isNetworkReachable && !isLoopbackOnlyMonitor(activeMonitor) {
            state = .failed("当前网络已断开，等待重新联网…", lastSnapshot: state.latestSnapshot)
            notifyStatusBar()
        }
    }

    private func observePowerEvents() {
        let nc = NSWorkspace.shared.notificationCenter

        powerObservers.append(
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.isSystemAsleep = true
                    self?.lastSleepEventAt = Date()
                    self?.suspendAllTimersForPower()
                }
            }
        )
        powerObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.isScreenAsleep = true
                    self?.lastSleepEventAt = Date()
                    self?.suspendAllTimersForPower()
                }
            }
        )
        powerObservers.append(
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isSystemAsleep = false
                    if CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
                        self.isScreenAsleep = false
                    }
                    if !self.isScreenAsleep {
                        self.handleWakeResume()
                    }
                }
            }
        )
        powerObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isScreenAsleep = false
                    self.isSystemAsleep = false
                    self.handleWakeResume()
                }
            }
        )
        powerObservers.append(
            nc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isSystemAsleep = false
                    self.isScreenAsleep = false
                    self.handleWakeResume()
                }
            }
        )
    }

    func notifyStatusBar() {
        let display = activeMonitor.statusBarDisplay
        switch state {
        case .idle, .loading:
            let content = StatusBarRenderedContent(layoutMode: .singleLine, topLine: "同步中…", bottomLine: nil)
            onStatusBarUpdate?(content, .fresh, false, display)
            freshnessTask?.cancel()
            freshnessTask = nil
        case .loaded(let snap):
            let fresh = snap.freshnessLevel(hasError: false)
            let content = snap.renderedStatusBarContent(using: display)
            onStatusBarUpdate?(content, fresh, snap.statusBarBadgeWarning, display)
            scheduleNextFreshnessTransition()
        case .failed(_, let last):
            if let last {
                let content = last.renderedStatusBarContent(using: display)
                onStatusBarUpdate?(content, .critical, true, display)
            } else {
                let content = StatusBarRenderedContent(layoutMode: .singleLine, topLine: "RPC 断开", bottomLine: nil)
                onStatusBarUpdate?(content, .critical, true, display)
            }
            freshnessTask?.cancel()
            freshnessTask = nil
        }
    }
}
