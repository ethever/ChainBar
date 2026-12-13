import AppKit
import SwiftUI

enum MainWindowTab: String, CaseIterable, Identifiable {
    case dashboard = "总览"
    case settings = "配置"
    var id: String { rawValue }
}

enum SettingsSectionTab: String, CaseIterable, Identifiable {
    case sources = "仓位与链"
    case pricing = "价格来源"
    case appearance = "外观与弹窗"
    case general = "通用与策略"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .sources: return "link"
        case .pricing: return "dollarsign.circle"
        case .appearance: return "menubar.rectangle"
        case .general: return "gearshape"
        }
    }
}

@MainActor
final class MainWindowViewModel: ObservableObject {
    @Published var selectedID: UUID
    @Published var activeTab: MainWindowTab
    @Published var settingsTab: SettingsSectionTab = .sources
    @Published var draft: MonitorItemConfig
    private var lastSyncedSaved: MonitorItemConfig
    @Published var probeResults: [UUID: RPCEndpointProbeResult] = [:]
    @Published var testingEndpointIDs: Set<UUID> = []
    @Published var isTestingAllRPCs = false
    @Published var saveToast = false
    @Published var copiedKey: String? = nil

    // Collapsible UI states (zero @State macros for macOS CommandLineTools compatibility)
    @Published var expandedChainIDs: Set<UUID> = []
    @Published var expandedRPCChainIDs: Set<UUID> = []
    @Published var expandedAdvancedChainIDs: Set<UUID> = []
    @Published var showPriceAdvancedContracts = false

    // Config-time position scanner state (keyed by sourceID; primary uses draft.id)
    @Published var discoveredPositions: [UUID: [DiscoveredStakedPosition]] = [:]
    @Published var scanningSourceIDs: Set<UUID> = []
    @Published var scanStatusMessages: [UUID: String] = [:]
    @Published var scanErrorMessages: [UUID: String] = [:]

    init(controller: AppController, initialTab: MainWindowTab, initialSettingsTab: SettingsSectionTab = .sources) {
        let active = controller.activeMonitor
        self.selectedID = active.id
        self.activeTab = initialTab
        self.settingsTab = initialSettingsTab
        self.draft = active
        self.lastSyncedSaved = active
        self.expandedChainIDs = [active.id]
        for extra in active.aeroOptions.extraSources {
            self.expandedChainIDs.insert(extra.id)
        }
    }

    func syncFromSavedIfClean(_ controller: AppController) {
        guard let latest = controller.config.monitors.first(where: { $0.id == selectedID }) else { return }
        if draft == lastSyncedSaved && latest != lastSyncedSaved {
            draft = latest
            lastSyncedSaved = latest
        }
    }

    func markDraftSynced(_ saved: MonitorItemConfig) {
        lastSyncedSaved = saved
    }

    func selectMonitor(_ id: UUID, controller: AppController) {
        selectedID = id
        if let found = controller.config.monitors.first(where: { $0.id == id }) {
            draft = found
            lastSyncedSaved = found
            probeResults = [:]
            discoveredPositions = [:]
            scanStatusMessages = [:]
            scanErrorMessages = [:]
            expandedChainIDs = [found.id]
            for extra in found.aeroOptions.extraSources {
                expandedChainIDs.insert(extra.id)
            }
            if found.kind == .customEthCall && settingsTab == .pricing {
                settingsTab = .sources
            }
        }
    }

    func applyPrimaryAeroPreset(_ preset: AeroNetworkPreset) {
        guard preset != .custom else { return }
        draft.aeroOptions.clFactoryAddress = preset.defaultCLFactory
        draft.aeroOptions.positionManagerAddress = preset.defaultPositionManager
        if preset == .baseMainnet || preset == .baseAerodromeLegacy {
            let onlyDefaultEth = draft.rpcPool.endpoints.allSatisfy {
                $0.url.contains("ethereum") || $0.url.contains("eth.")
            }
            if onlyDefaultEth {
                draft.rpcPool = .defaultBase()
            }
        } else if preset == .ethereumMainnet {
            let onlyDefaultBase = draft.rpcPool.endpoints.allSatisfy { $0.url.contains("base") }
            if onlyDefaultBase {
                draft.rpcPool = .defaultEthereum()
            }
        }
    }

    func addPrimaryEndpoint(label: String, url: String) {
        if !url.isEmpty, draft.rpcPool.endpoints.contains(where: { $0.url.caseInsensitiveCompare(url) == .orderedSame }) {
            return
        }
        draft.rpcPool.endpoints.append(RPCEndpoint(label: label, url: url, enabled: true))
    }

    func removePrimaryEndpoint(_ id: UUID) {
        guard draft.rpcPool.endpoints.count > 1 else { return }
        draft.rpcPool.endpoints.removeAll { $0.id == id }
        probeResults.removeValue(forKey: id)
        let maxK = max(1, draft.rpcPool.enabledEndpoints.count)
        if draft.rpcPool.sampleCount > maxK {
            draft.rpcPool.sampleCount = maxK
        }
    }

    func probeSingle(_ endpoint: RPCEndpoint, multicall3: String? = nil, controller: AppController) {
        testingEndpointIDs.insert(endpoint.id)
        let mc3 = multicall3 ?? draft.multicall3Address
        Task { [weak self] in
            let res = await controller.probeEndpoint(endpoint, multicall3Address: mc3)
            self?.probeResults[endpoint.id] = res
            self?.testingEndpointIDs.remove(endpoint.id)
        }
    }

    func probePool(_ pool: RPCPoolConfig, multicall3: String, controller: AppController) {
        isTestingAllRPCs = true
        Task { [weak self] in
            let results = await controller.probeAllEnabled(pool: pool, multicall3Address: multicall3)
            for (k, v) in results {
                self?.probeResults[k] = v
            }
            self?.isTestingAllRPCs = false
        }
    }

    func primaryAeroSourceFromDraft() -> AeroChainSource {
        AeroChainSource(
            id: draft.id,
            enabled: true,
            label: draft.aeroOptions.networkPreset.shortBadge,
            networkPreset: draft.aeroOptions.networkPreset,
            rpcPool: draft.rpcPool,
            multicall3Address: draft.multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? MonitorItemConfig.canonicalMulticall3
                : draft.multicall3Address,
            accountAddress: draft.accountAddress,
            clFactoryAddress: draft.aeroOptions.clFactoryAddress,
            positionManagerAddress: draft.aeroOptions.positionManagerAddress,
            specificGaugeAddress: draft.aeroOptions.specificGaugeAddress,
            selectedTokenIDs: draft.aeroOptions.primarySelectedTokenIDs,
            pinnedPositions: draft.aeroOptions.primaryPinnedPositions,
            hasCompletedPositionScan: draft.aeroOptions.primaryHasCompletedPositionScan
        )
    }

    func scanStakedPositions(for source: AeroChainSource, isPrimary: Bool, controller: AppController) {
        var resolved = source
        if resolved.accountAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolved.accountAddress = draft.accountAddress
        }
        if resolved.multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolved.multicall3Address = MonitorItemConfig.canonicalMulticall3
        }

        let sid = resolved.id
        scanningSourceIDs.insert(sid)
        scanErrorMessages.removeValue(forKey: sid)
        scanStatusMessages[sid] = "正在扫描全厂 Gauge 质押仓位（仅配置期执行）…"

        Task { [weak self] in
            do {
                let (found, gaugeCount) = try await controller.discoverStakedPositions(for: resolved)
                guard let self else { return }
                self.discoveredPositions[sid] = found

                // Auto-pin all discovered positions if none were pinned yet on this source,
                // or refresh metadata on already-pinned positions!
                if isPrimary {
                    self.draft.aeroOptions.primaryHasCompletedPositionScan = true
                    if self.draft.aeroOptions.primaryPinnedPositions.isEmpty && !found.isEmpty {
                        let pins = found.map { $0.toPinnedPosition() }
                        self.draft.aeroOptions.primaryPinnedPositions = pins
                        self.draft.aeroOptions.primarySelectedTokenIDs = pins.map(\.tokenID)
                    }
                } else if let idx = self.draft.aeroOptions.extraSources.firstIndex(where: { $0.id == sid }) {
                    self.draft.aeroOptions.extraSources[idx].hasCompletedPositionScan = true
                    if self.draft.aeroOptions.extraSources[idx].pinnedPositions.isEmpty && !found.isEmpty {
                        let pins = found.map { $0.toPinnedPosition() }
                        self.draft.aeroOptions.extraSources[idx].pinnedPositions = pins
                        self.draft.aeroOptions.extraSources[idx].selectedTokenIDs = pins.map(\.tokenID)
                    }
                }

                if found.isEmpty {
                    self.scanStatusMessages[sid] = "已扫描 \(gaugeCount) 个活跃 Gauge，未发现已质押 NFT 仓位"
                } else {
                    self.scanStatusMessages[sid] = "已扫描 \(gaugeCount) 个活跃 Gauge，发现 \(found.count) 个已质押仓位（勾选后点底部「保存并应用」固化）"
                }
            } catch {
                self?.scanErrorMessages[sid] = error.localizedDescription
                self?.scanStatusMessages.removeValue(forKey: sid)
            }
            self?.scanningSourceIDs.remove(sid)
        }
    }

    func addExtraSource(_ source: AeroChainSource) {
        draft.aeroOptions.extraSources.append(source)
        expandedChainIDs.insert(source.id)
    }

    func removeExtraSource(_ id: UUID) {
        draft.aeroOptions.extraSources.removeAll { $0.id == id }
        expandedChainIDs.remove(id)
        expandedRPCChainIDs.remove(id)
        expandedAdvancedChainIDs.remove(id)
        discoveredPositions.removeValue(forKey: id)
        scanStatusMessages.removeValue(forKey: id)
        scanErrorMessages.removeValue(forKey: id)
    }

    func showSavedFeedback() {
        saveToast = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            self?.saveToast = false
        }
    }

    func copyText(_ text: String, key: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copiedKey = key
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            if self?.copiedKey == key {
                self?.copiedKey = nil
            }
        }
    }
}

struct MainWindowView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var vm: MainWindowViewModel
    let onQuit: () -> Void

    private var isAddressValid: Bool {
        EVMAddressValidator.isValid(vm.draft.accountAddress)
    }

    private var hasUnsavedChanges: Bool {
        guard let saved = controller.config.monitors.first(where: { $0.id == vm.selectedID }) else { return true }
        return saved != vm.draft
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            Group {
                switch vm.activeTab {
                case .dashboard:
                    overviewCanvas
                case .settings:
                    settingsWorkspace
                }
            }
            .navigationTitle(vm.draft.name)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("视图", selection: $vm.activeTab) {
                        ForEach(MainWindowTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 148)
                }

                ToolbarItem(placement: .primaryAction) {
                    if let url = vm.draft.revertFinanceURL {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Label("Revert", systemImage: "arrow.up.right.square")
                        }
                        .help("在 Revert Finance 打开")
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if vm.selectedID != controller.activeMonitor.id {
                            controller.selectActiveMonitor(vm.selectedID)
                        } else {
                            controller.refreshNow(mode: .full, forceDiscovery: false)
                        }
                    } label: {
                        if controller.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.75)
                        } else {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(controller.isRefreshing)
                    .help("立即直连刷新已锁定仓位数据")
                }
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .onChange(of: controller.config) { _, _ in
            vm.syncFromSavedIfClean(controller)
        }
    }

    // MARK: - Native Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: Binding(
                get: { vm.selectedID },
                set: { newID in
                    vm.selectMonitor(newID, controller: controller)
                }
            )) {
                Section("监控项") {
                    ForEach(controller.config.monitors) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.kind.systemImage)
                                .font(.system(size: 12))
                                .foregroundStyle(item.id == controller.config.activeMonitorID ? Color.accentColor : Color.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(.system(size: 13))
                                    .lineLimit(1)
                                Text(item.kind.displayName)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.id == controller.config.activeMonitorID {
                                Circle()
                                    .fill(activeSidebarDotColor)
                                    .frame(width: 6, height: 6)
                                    .help("当前状态栏显示中")
                            }
                        }
                        .padding(.vertical, 2)
                        .tag(item.id)
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(TemplateKind.allCases) { kind in
                            Button {
                                let created = controller.addMonitor(from: kind)
                                vm.selectMonitor(created.id, controller: controller)
                                vm.activeTab = .settings
                                vm.settingsTab = .sources
                            } label: {
                                Label(kind.displayName, systemImage: kind.systemImage)
                            }
                        }
                    } label: {
                        Label("新建模板", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)

                    Button {
                        controller.deleteMonitor(vm.selectedID)
                        vm.selectMonitor(controller.activeMonitor.id, controller: controller)
                    } label: {
                        Image(systemName: "minus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.config.monitors.count <= 1)
                    .help("删除当前选中项")
                }

                Toggle("开机自动启动", isOn: Binding(
                    get: { controller.launchAtLoginEnabled },
                    set: { controller.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.small)

                if let note = controller.launchAtLoginNote {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                Divider()
                    .padding(.vertical, 1)

                Button {
                    onQuit()
                } label: {
                    HStack {
                        Image(systemName: "power")
                            .font(.system(size: 11))
                        Text("完全退出应用")
                            .font(.system(size: 12))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("彻底退出 ChainBar（点红叉关闭窗口仅最小化到状态栏）")
            }
            .padding(12)
        }
        .navigationSplitViewColumnWidth(min: 205, ideal: 220, max: 260)
    }

    private var activeSidebarDotColor: Color {
        if controller.state.errorMessage != nil { return .red }
        guard let snap = controller.state.latestSnapshot else { return .secondary }
        switch snap.freshnessLevel() {
        case .fresh: return .green
        case .warning: return .yellow
        case .critical: return .red
        }
    }

    // MARK: - Tab 1: Dashboard Overview

    private var overviewCanvas: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if vm.selectedID != controller.activeMonitor.id {
                    nativeSurface {
                        HStack {
                            Text("当前状态栏正在显示「\(controller.activeMonitor.name)」。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("切到状态栏并加载") {
                                controller.selectActiveMonitor(vm.selectedID)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(14)
                    }
                }

                if let err = controller.state.errorMessage, vm.selectedID == controller.activeMonitor.id {
                    nativeSurface {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(err)
                                .font(.system(size: 12.5))
                                .textSelection(.enabled)
                        }
                        .padding(14)
                    }
                }

                if vm.selectedID == controller.activeMonitor.id, let snap = controller.state.latestSnapshot {
                    HStack(spacing: 10) {
                        FreshnessStatusLine(
                            snapshot: snap,
                            hasError: controller.state.errorMessage != nil,
                            isRefreshing: controller.isRefreshing,
                            showTransportMeta: true
                        )
                        Spacer()
                        Button {
                            vm.copyText(controller.activeMonitor.accountAddress, key: "account")
                        } label: {
                            HStack(spacing: 4) {
                                Text(NumberFormatterUtil.shortAddress(controller.activeMonitor.accountAddress))
                                    .font(.system(size: 11.5).monospaced())
                                Image(systemName: vm.copiedKey == "account" ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("复制钱包地址：\(controller.activeMonitor.accountAddress)")
                    }
                    .padding(.horizontal, 2)

                    if let staleNote = controller.staleSkipNote {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                            Text(staleNote)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)
                    }

                    nativeSurface {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(alignment: .top, spacing: 16) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(snap.heroTitle)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.secondary)

                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(snap.heroPrimaryValue)
                                            .font(.system(size: 32, weight: .semibold))
                                            .monospacedDigit()
                                        if let sec = snap.heroSecondaryValue {
                                            Text(sec)
                                                .font(.system(size: 17, weight: .medium))
                                                .monospacedDigit()
                                                .foregroundStyle(.secondary)
                                        }
                                    }

                                    if let rate = snap.dailyRateText {
                                        Text("实时产出：\(rate)")
                                            .font(.system(size: 12.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                Button(vm.copiedKey == "summary" ? "已复制" : "复制摘要") {
                                    controller.copySummaryToClipboard()
                                    vm.copiedKey = "summary"
                                    Task {
                                        try? await Task.sleep(for: .seconds(1.4))
                                        if vm.copiedKey == "summary" { vm.copiedKey = nil }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(18)

                            if !snap.metrics.isEmpty {
                                Divider()
                                HStack(spacing: 0) {
                                    ForEach(Array(snap.metrics.enumerated()), id: \.element.id) { idx, m in
                                        if idx > 0 {
                                            Divider().frame(height: 36)
                                        }
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(m.label)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                            Text(m.value)
                                                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                                                .lineLimit(1)
                                            if let sec = m.secondary {
                                                Text(sec)
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(.tertiary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 12)
                                    }
                                }
                            }
                        }
                    }

                    if !snap.aeroPositions.isEmpty {
                        let isMultiChain = snap.chainHeads.count > 1
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(isMultiChain ? "已锁定质押仓位（汇总 \(snap.chainHeads.count) 条链 · \(snap.aeroPositions.count) 个仓位）" : "已锁定质押仓位")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("管理仓位…") {
                                    vm.activeTab = .settings
                                    vm.settingsTab = .sources
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.accentColor)
                            }
                            .padding(.horizontal, 4)

                            ForEach(snap.aeroPositions) { pos in
                                nativeSurface {
                                    VStack(alignment: .leading, spacing: 0) {
                                        VStack(alignment: .leading, spacing: 10) {
                                            HStack(spacing: 8) {
                                                if isMultiChain && !pos.chainLabel.isEmpty {
                                                    Text(pos.chainLabel)
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                        .foregroundStyle(Color.accentColor)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(
                                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                                .fill(Color.accentColor.opacity(0.14))
                                                        )
                                                }
                                                Text("\(pos.token0Symbol) / \(pos.token1Symbol)")
                                                    .font(.system(size: 15, weight: .semibold))
                                                if controller.activeMonitor.statusBarDisplay.showPositionID {
                                                    Text("#\(pos.tokenID)")
                                                        .font(.system(size: 12.5).monospacedDigit())
                                                        .foregroundStyle(.secondary)
                                                }
                                                Text("tickSpacing \(pos.tickSpacing)")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(.tertiary)
                                                Spacer()
                                                HStack(spacing: 5) {
                                                    Circle()
                                                        .fill(pos.inRange ? Color.green : Color.purple)
                                                        .frame(width: 7, height: 7)
                                                    Text(pos.inRange ? "区间内" : "超出区间")
                                                        .font(.system(size: 12, weight: .medium))
                                                        .foregroundStyle(pos.inRange ? Color.primary : Color.purple)
                                                }
                                            }

                                            PositionRangeTrack(position: pos)
                                        }
                                        .padding(16)

                                        Divider()

                                        VStack(spacing: 8) {
                                            if snap.aeroPositions.count > 1 {
                                                let sym = snap.rawPrimarySymbol ?? "AERO"
                                                metadataRow(
                                                    label: "单仓待领 / 流动性",
                                                    value: "\(NumberFormatterUtil.formatToken(pos.earnedReward)) \(sym) · \(pos.liquidityUSD.map { NumberFormatterUtil.formatUSD($0) } ?? "-")"
                                                )
                                            }
                                            metadataRow(
                                                label: "仓位组成",
                                                value: "\(NumberFormatterUtil.formatToken(pos.amount0, maxDecimals: 2)) \(pos.token0Symbol) + \(NumberFormatterUtil.formatToken(pos.amount1, maxDecimals: 4)) \(pos.token1Symbol)"
                                            )
                                            metadataRow(
                                                label: "Tick 范围",
                                                value: "[\(pos.tickLower), \(pos.tickUpper)] · 当前 \(pos.currentTick)"
                                            )
                                            copyableAddressRow(label: "Pool 合约", address: pos.poolAddress, key: "pool-\(pos.id)")
                                            copyableAddressRow(label: "Gauge 合约", address: pos.gaugeAddress, key: "gauge-\(pos.id)")
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 12)
                                    }
                                }
                            }
                        }
                    }

                    if controller.activeMonitor.statusBarDisplay.showClaimGasInPopover {
                        nativeSurface {
                            ClaimGasSectionView(controller: controller, compact: false)
                                .padding(16)
                        }
                    }

                    if let note = snap.note {
                        nativeSurface {
                            HStack(spacing: 10) {
                                Image(systemName: "info.circle")
                                    .foregroundStyle(Color.accentColor)
                                Text(note)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("去配置") {
                                    vm.activeTab = .settings
                                    vm.settingsTab = .sources
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(14)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        if snap.chainHeads.count > 1 {
                            let multiHeadText = snap.chainHeads
                                .map { "\($0.label) #\($0.blockNumber) (\($0.usedRPCLabel))" }
                                .joined(separator: " · ")
                            Text("多链节点：\(multiHeadText)")
                                .font(.system(size: 11).monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        } else {
                            HStack(spacing: 6) {
                                Text("胜出节点：\(snap.usedRPCLabel) (\(snap.usedRPCURL))")
                                if let src = snap.priceSourceSummary {
                                    Text("·")
                                    Text("链上取价源：\(src)")
                                }
                            }
                            .font(.system(size: 11).monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                        }

                        if snap.chainHeads.count > 1, let src = snap.priceSourceSummary {
                            Text("链上取价源：\(src)")
                                .font(.system(size: 11).monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        }

                        Text("直连已锁定仓位（零全厂扫描）· \(controller.activeMonitor.rpcPool.modeSummary)\(controller.activeMonitor.rpcPool.requireMonotonicBlock ? " · 严格单调块高" : "") · 休眠与熄屏自动暂停")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 4)
                } else {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在通过节点读取链上状态…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                }
            }
            .padding(22)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func nativeSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
            )
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    private func copyableAddressRow(label: String, address: String, key: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                vm.copyText(address, key: key)
            } label: {
                HStack(spacing: 5) {
                    Text(address)
                        .font(.system(size: 11.5).monospaced())
                        .foregroundStyle(.secondary)
                    Image(systemName: vm.copiedKey == key ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10))
                        .foregroundStyle(vm.copiedKey == key ? Color.green : Color.secondary)
                }
            }
            .buttonStyle(.borderless)
            .help("点击复制地址")
        }
    }

    // MARK: - Tab 2: Grouped 4-Tab Settings with Visual Data-Flow Pipeline

    private var settingsWorkspace: some View {
        VStack(spacing: 0) {
            stickyStatusBarPreviewBar

            Divider()

            settingsPipelineHeader

            Divider()

            Form {
                switch vm.settingsTab {
                case .sources:
                    sourcesAndChainsTabContent
                case .pricing:
                    pricingTabContent
                case .appearance:
                    appearanceTabContent
                case .general:
                    generalAndStrategyTabContent
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if vm.saveToast {
                    Label("已保存并立即生效", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if hasUnsavedChanges {
                    Text("有未保存的更改")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("Rust + Alloy 链上引擎 · 运行期直连已锁定仓位 · 零外部价格 API")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                if hasUnsavedChanges {
                    Button("还原") {
                        if let orig = controller.config.monitors.first(where: { $0.id == vm.selectedID }) {
                            vm.draft = orig
                        }
                    }
                }

                Button("保存并应用") {
                    controller.saveMonitor(vm.draft, makeActive: vm.draft.id == controller.config.activeMonitorID)
                    vm.markDraftSynced(vm.draft)
                    vm.showSavedFeedback()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isAddressValid || vm.draft.rpcPool.enabledEndpoints.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Visual Data-Flow Pipeline Diagram & Group Switcher

    private var sourcesPipelineSummary: (text: String, needsAttention: Bool) {
        switch vm.draft.kind {
        case .aeroRewards:
            let sources = vm.draft.resolvedAeroSources()
            let totalPinned = sources.reduce(0) { $0 + $1.pinnedPositions.count }
            let labels = sources.map { src -> String in
                let cnt = src.pinnedPositions.count
                return cnt > 0 ? "\(src.displayBadge)(\(cnt)仓)" : "\(src.displayBadge)(未扫)"
            }.joined(separator: " + ")
            return (labels, totalPinned == 0)
        case .tokenBalance:
            let sym = vm.draft.tokenBalanceOptions.customSymbol.isEmpty
                ? (vm.draft.tokenBalanceOptions.tokenContractAddress.isEmpty ? "原生币" : "ERC-20")
                : vm.draft.tokenBalanceOptions.customSymbol
            return ("\(sym) · \(vm.draft.rpcPool.enabledEndpoints.count) 节点", !isAddressValid)
        case .customEthCall:
            let sig = vm.draft.customCallOptions.functionSignature.isEmpty ? "未填函数" : vm.draft.customCallOptions.functionSignature
            return (sig, vm.draft.customCallOptions.contractAddress.isEmpty)
        }
    }

    private var pricingPipelineSummary: String {
        let pool: OnChainPricePoolConfig? = {
            switch vm.draft.kind {
            case .aeroRewards: return vm.draft.aeroOptions.pricePool
            case .tokenBalance: return vm.draft.tokenBalanceOptions.pricePool
            case .customEthCall: return nil
            }
        }()
        guard let pool else { return "无需计价" }
        if pool.poolType == .disabled { return "已关闭美元计价" }
        if pool.poolType.isQuoterMode {
            let amt = pool.quoteInputMode == .fixedAmount
                ? "\(NumberFormatterUtil.formatToken(pool.quoteInputAmount, maxDecimals: 0)) 枚询价"
                : "按待领余额"
            let chainTag = pool.useIndependentRPC ? "跨链 " : ""
            return "\(chainTag)Quoter · \(amt)"
        }
        return pool.useIndependentRPC ? "跨链 · \(pool.quoteSymbol)" : pool.label
    }

    private var appearancePipelineSummary: String {
        let d = vm.draft.statusBarDisplay
        let iconPart = d.iconMode == .always ? " · \(d.iconStyle == .catFill || d.iconStyle == .catOutline ? "小猫" : "图标")" : ""
        return "\(d.layoutMode.shortName)\(iconPart)"
    }

    private var generalPipelineSummary: String {
        let gasTag: String
        if !vm.draft.statusBarDisplay.showClaimGasInPopover {
            gasTag = vm.draft.rpcPool.routingMode.shortName
        } else if vm.draft.gasRefreshIntervalSeconds <= 0 {
            gasTag = "Gas 手动"
        } else if vm.draft.gasRefreshIntervalSeconds < 60 {
            gasTag = "Gas \(vm.draft.gasRefreshIntervalSeconds)s"
        } else {
            gasTag = "Gas \(vm.draft.gasRefreshIntervalSeconds / 60)m"
        }
        return "\(vm.draft.refreshIntervalSeconds)s · \(gasTag)"
    }

    private var settingsPipelineHeader: some View {
        let srcSummary = sourcesPipelineSummary
        let showPricingStep = (vm.draft.kind != .customEthCall)

        return HStack(spacing: 6) {
            pipelineNodeButton(
                tab: .sources,
                stepNumber: "①",
                title: vm.draft.kind == .aeroRewards ? "仓位与链" : "监控目标",
                subtitle: srcSummary.text,
                warningDot: srcSummary.needsAttention
            )

            if showPricingStep {
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)

                pipelineNodeButton(
                    tab: .pricing,
                    stepNumber: "②",
                    title: "价格来源",
                    subtitle: pricingPipelineSummary,
                    warningDot: false
                )
            }

            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)

            pipelineNodeButton(
                tab: .appearance,
                stepNumber: showPricingStep ? "③" : "②",
                title: "外观与弹窗",
                subtitle: appearancePipelineSummary,
                warningDot: false
            )

            Divider()
                .frame(height: 28)
                .padding(.horizontal, 2)

            pipelineNodeButton(
                tab: .general,
                stepNumber: showPricingStep ? "④" : "③",
                title: "通用与策略",
                subtitle: generalPipelineSummary,
                warningDot: false
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func pipelineNodeButton(
        tab: SettingsSectionTab,
        stepNumber: String,
        title: String,
        subtitle: String,
        warningDot: Bool
    ) -> some View {
        let isSelected = (vm.settingsTab == tab)
        return Button {
            vm.settingsTab = tab
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(stepNumber)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    Image(systemName: tab.systemImage)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    Text(title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    if warningDot {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 5.5, height: 5.5)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.11) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor.opacity(0.55) : Color(nsColor: .separatorColor).opacity(0.55),
                        lineWidth: isSelected ? 1.0 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Sticky Live Menu Bar Preview (Pixel-Identical Shared StatusBarRenderer)

    private var previewSampleValues: (
        amount: Double,
        symbol: String,
        usd: Double?,
        daily: Double?,
        apr: Double?,
        hasLiveSnapshot: Bool,
        freshness: FreshnessLevel,
        outOfRange: Bool
    ) {
        let isEditingActive = (vm.selectedID == controller.activeMonitor.id)
        let liveSnap = isEditingActive ? controller.state.latestSnapshot : nil
        if let snap = liveSnap {
            let symbol = snap.rawPrimarySymbol ?? defaultPreviewSymbol
            let hasError = (controller.state.errorMessage != nil)
            let freshness = snap.freshnessLevel(hasError: hasError)
            return (
                snap.rawPrimaryAmount ?? 0,
                symbol,
                snap.rawUSDValue,
                snap.rawDailyAmount,
                snap.estimatedAPRPercent,
                true,
                freshness,
                snap.statusBarBadgeWarning
            )
        }
        return (
            31.42,
            defaultPreviewSymbol,
            vm.draft.kind == .customEthCall ? nil : 12.58,
            vm.draft.kind == .aeroRewards ? 8.95 : nil,
            vm.draft.kind == .aeroRewards ? 24.3 : nil,
            false,
            .fresh,
            false
        )
    }

    private var defaultPreviewSymbol: String {
        switch vm.draft.kind {
        case .aeroRewards: return vm.draft.aeroOptions.rewardSymbol.isEmpty ? "AERO" : vm.draft.aeroOptions.rewardSymbol
        case .tokenBalance: return vm.draft.tokenBalanceOptions.customSymbol.isEmpty ? "ETH" : vm.draft.tokenBalanceOptions.customSymbol
        case .customEthCall: return vm.draft.customCallOptions.unitLabel
        }
    }

    private var stickyStatusBarPreviewBar: some View {
        let disp = vm.draft.statusBarDisplay
        let sample = previewSampleValues
        let rendered = disp.renderContent(
            amount: sample.amount,
            symbol: sample.symbol,
            usd: sample.usd,
            dailyAmount: sample.daily,
            aprPercent: sample.apr
        )
        let topPt = disp.resolvedTopFontSize()
        let botPt = disp.resolvedBottomFontSize()
        let missingLiveUSD = sample.hasLiveSnapshot && disp.showUSDValue && sample.usd == nil && vm.draft.kind != .customEthCall
        let activeAlert = disp.resolvedAlert(freshness: sample.freshness, outOfRange: sample.outOfRange)

        let previewImage = StatusBarRenderer.renderPreviewImage(
            content: rendered,
            kind: vm.draft.kind,
            display: disp,
            freshness: sample.freshness,
            outOfRange: sample.outOfRange
        )

        let subtitle: String = {
            var parts = [disp.layoutMode.shortName]
            if disp.compactFont { parts.append("紧凑") }
            if rendered.isStacked {
                parts.append(disp.stackedAlignment.displayName)
                parts.append(String(format: "上 %.1f / 下 %.1fpt", topPt, botPt))
            } else if disp.layoutMode != .singleLine {
                parts.append("仅单行内容（无第二行数据）")
            }
            return parts.joined(separator: " · ")
        }()

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("状态栏实时预览")
                        .font(.system(size: 12, weight: .semibold))
                    if let alert = activeAlert {
                        Text(alert == .outOfRange ? "当前超区间" : (alert == .latency ? "当前延迟" : "当前异常"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(alert == .outOfRange ? Color.purple : (alert == .latency ? Color.orange : Color.red))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill((alert == .outOfRange ? Color.purple : (alert == .latency ? Color.orange : Color.red)).opacity(0.12))
                            )
                    }
                    if missingLiveUSD {
                        Button {
                            vm.settingsTab = .pricing
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.circle.fill")
                                Text("未取到美元价 · 检查②")
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.orange.opacity(0.14))
                            )
                        }
                        .buttonStyle(.plain)
                        .help("当前链上取价未返回美元价格，点击前往「② 价格来源」选择一键预设")
                    }
                }
                Text(subtitle)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Image(nsImage: previewImage)
                .interpolation(.high)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 1.0)), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                )
                .help("与系统顶部菜单栏使用完全一致的 AppKit 渲染引擎，所见即所得")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Group ①: Sources & Chains (Unified Chain Cards + Config-Time Scanner)

    @ViewBuilder
    private var sourcesAndChainsTabContent: some View {
        switch vm.draft.kind {
        case .aeroRewards:
            Section {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lightbulb.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 12))
                        .padding(.top, 1)
                    Text("按「链」统一管理钱包、节点与质押仓位。仅当你点击「扫描链上仓位」时才会扫描全厂；勾选保存后，运行期直接查询已锁定仓位，毫秒级响应且不再扫厂。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // Unified Chain Source Cards: Card 0 = Primary Chain, Cards 1...N = Extra Chains
            Section {
                unifiedChainCard(
                    sourceID: vm.draft.id,
                    isPrimary: true,
                    enabled: .constant(true),
                    badgeText: vm.draft.aeroOptions.networkPreset.shortBadge,
                    labelBinding: nil,
                    presetBinding: Binding(
                        get: { vm.draft.aeroOptions.networkPreset },
                        set: { newPreset in
                            vm.draft.aeroOptions.networkPreset = newPreset
                            vm.applyPrimaryAeroPreset(newPreset)
                        }
                    ),
                    accountBinding: $vm.draft.accountAddress,
                    accountPrompt: "0x...（主钱包地址）",
                    rpcPoolBinding: $vm.draft.rpcPool,
                    multicall3Binding: $vm.draft.multicall3Address,
                    clFactoryBinding: $vm.draft.aeroOptions.clFactoryAddress,
                    positionManagerBinding: $vm.draft.aeroOptions.positionManagerAddress,
                    specificGaugeBinding: $vm.draft.aeroOptions.specificGaugeAddress,
                    pinnedPositionsBinding: $vm.draft.aeroOptions.primaryPinnedPositions,
                    selectedTokenIDsBinding: $vm.draft.aeroOptions.primarySelectedTokenIDs,
                    hasScannedBinding: $vm.draft.aeroOptions.primaryHasCompletedPositionScan,
                    sourceBuilder: { vm.primaryAeroSourceFromDraft() },
                    onRemove: nil
                )

                ForEach($vm.draft.aeroOptions.extraSources) { $extra in
                    let extraID = extra.id
                    let fallbackHint = isAddressValid
                        ? "留空沿用主钱包 \(NumberFormatterUtil.shortAddress(vm.draft.accountAddress))"
                        : "留空则沿用主钱包地址"

                    unifiedChainCard(
                        sourceID: extraID,
                        isPrimary: false,
                        enabled: $extra.enabled,
                        badgeText: extra.displayBadge,
                        labelBinding: $extra.label,
                        presetBinding: Binding(
                            get: { extra.networkPreset },
                            set: { newPreset in
                                extra.networkPreset = newPreset
                                if newPreset != .custom {
                                    extra.label = newPreset.shortBadge
                                    extra.clFactoryAddress = newPreset.defaultCLFactory
                                    extra.positionManagerAddress = newPreset.defaultPositionManager
                                    extra.rpcPool = newPreset.defaultRPCPool
                                }
                            }
                        ),
                        accountBinding: $extra.accountAddress,
                        accountPrompt: fallbackHint,
                        rpcPoolBinding: $extra.rpcPool,
                        multicall3Binding: $extra.multicall3Address,
                        clFactoryBinding: $extra.clFactoryAddress,
                        positionManagerBinding: $extra.positionManagerAddress,
                        specificGaugeBinding: $extra.specificGaugeAddress,
                        pinnedPositionsBinding: $extra.pinnedPositions,
                        selectedTokenIDsBinding: $extra.selectedTokenIDs,
                        hasScannedBinding: $extra.hasCompletedPositionScan,
                        sourceBuilder: { extra },
                        onRemove: { vm.removeExtraSource(extraID) }
                    )
                }

                HStack(spacing: 6) {
                    Button {
                        vm.addExtraSource(.presetBaseAerodrome())
                    } label: {
                        Label("添加 Base (Aero)", systemImage: "plus")
                    }
                    .controlSize(.small)

                    Button {
                        vm.addExtraSource(.presetBaseAerodromeLegacy())
                    } label: {
                        Label("Base (Aerodrome 旧版)", systemImage: "plus")
                    }
                    .controlSize(.small)

                    Button {
                        vm.addExtraSource(.presetEthereumAero())
                    } label: {
                        Label("Ethereum (Aero)", systemImage: "plus")
                    }
                    .controlSize(.small)

                    Button {
                        var custom = AeroChainSource.presetBaseAerodrome()
                        custom.networkPreset = .custom
                        custom.label = "Custom"
                        vm.addExtraSource(custom)
                    } label: {
                        Label("自定义链", systemImage: "plus")
                    }
                    .controlSize(.small)
                }
                .padding(.top, 2)
            } header: {
                Text("监控链与已锁定仓位（多链奖励自动汇总到状态栏）")
            }

        case .tokenBalance:
            Section("余额监控目标") {
                TextField("钱包地址", text: $vm.draft.accountAddress, prompt: Text("0x..."))
                    .font(.system(.body, design: .monospaced))
                if !vm.draft.accountAddress.isEmpty && !isAddressValid {
                    Text("请输入 0x 开头的 42 位十六进制地址")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                TextField("ERC-20 合约地址（留空查原生 ETH）", text: $vm.draft.tokenBalanceOptions.tokenContractAddress)
                    .font(.system(.body, design: .monospaced))
                TextField("自定义符号（可选）", text: $vm.draft.tokenBalanceOptions.customSymbol)
            }

            Section("RPC 节点池") {
                rpcEndpointListEditor(
                    pool: $vm.draft.rpcPool,
                    multicall3: vm.draft.multicall3Address,
                    showETHPresets: true,
                    showBasePresets: true
                )
            }

        case .customEthCall:
            Section("自定义只读合约调用") {
                TextField("钱包地址（作为第 1 参数时使用）", text: $vm.draft.accountAddress, prompt: Text("0x..."))
                    .font(.system(.body, design: .monospaced))
                TextField("目标合约地址", text: $vm.draft.customCallOptions.contractAddress)
                    .font(.system(.body, design: .monospaced))
                TextField("函数签名或 4-byte Selector", text: $vm.draft.customCallOptions.functionSignature, prompt: Text("earned(address) 或 0x008cc262"))
                    .font(.system(.body, design: .monospaced))
                Toggle("将账户地址作为第 1 个 ABI 参数传入", isOn: $vm.draft.customCallOptions.passAccountAsFirstArg)
                Stepper("数值精度 (decimals): \(vm.draft.customCallOptions.decimals)", value: $vm.draft.customCallOptions.decimals, in: 0...36)
                TextField("单位标签", text: $vm.draft.customCallOptions.unitLabel)
            }

            Section("RPC 节点池") {
                rpcEndpointListEditor(
                    pool: $vm.draft.rpcPool,
                    multicall3: vm.draft.multicall3Address,
                    showETHPresets: true,
                    showBasePresets: true
                )
            }
        }
    }

    @ViewBuilder
    private func unifiedChainCard(
        sourceID: UUID,
        isPrimary: Bool,
        enabled: Binding<Bool>,
        badgeText: String,
        labelBinding: Binding<String>?,
        presetBinding: Binding<AeroNetworkPreset>,
        accountBinding: Binding<String>,
        accountPrompt: String,
        rpcPoolBinding: Binding<RPCPoolConfig>,
        multicall3Binding: Binding<String>,
        clFactoryBinding: Binding<String>,
        positionManagerBinding: Binding<String>,
        specificGaugeBinding: Binding<String>,
        pinnedPositionsBinding: Binding<[PinnedAeroPosition]>,
        selectedTokenIDsBinding: Binding<[String]>,
        hasScannedBinding: Binding<Bool>,
        sourceBuilder: @escaping () -> AeroChainSource,
        onRemove: (() -> Void)?
    ) -> some View {
        let isCardExpanded = Binding<Bool>(
            get: { vm.expandedChainIDs.contains(sourceID) },
            set: { open in
                if open { vm.expandedChainIDs.insert(sourceID) } else { vm.expandedChainIDs.remove(sourceID) }
            }
        )
        let isRPCExpanded = Binding<Bool>(
            get: { vm.expandedRPCChainIDs.contains(sourceID) },
            set: { open in
                if open { vm.expandedRPCChainIDs.insert(sourceID) } else { vm.expandedRPCChainIDs.remove(sourceID) }
            }
        )
        let isAdvExpanded = Binding<Bool>(
            get: { vm.expandedAdvancedChainIDs.contains(sourceID) },
            set: { open in
                if open { vm.expandedAdvancedChainIDs.insert(sourceID) } else { vm.expandedAdvancedChainIDs.remove(sourceID) }
            }
        )

        let pinned = pinnedPositionsBinding.wrappedValue
        let effectiveAddr = accountBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? vm.draft.accountAddress
            : accountBinding.wrappedValue
        let addrOK = EVMAddressValidator.isValid(effectiveAddr)
        let rpcCount = rpcPoolBinding.wrappedValue.enabledEndpoints.count
        let rpcPreview = rpcPoolBinding.wrappedValue.enabledEndpoints.prefix(2).map(\.displayLabel).joined(separator: ", ")

        DisclosureGroup(isExpanded: isCardExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Chain preset & optional custom badge
                HStack(spacing: 8) {
                    Text("网络协议")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 58, alignment: .leading)

                    Picker("网络协议", selection: presetBinding) {
                        ForEach(AeroNetworkPreset.allCases) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .labelsHidden()

                    if let labelBinding {
                        TextField("徽章", text: labelBinding, prompt: Text("Base / ETH"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 78)
                    }
                }

                // 2. Wallet address
                HStack(spacing: 8) {
                    Text("钱包地址")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 58, alignment: .leading)

                    TextField("钱包地址", text: accountBinding, prompt: Text(accountPrompt))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                }
                if !accountBinding.wrappedValue.isEmpty && !addrOK {
                    Text("请输入 0x 开头的 42 位十六进制地址")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .padding(.leading, 66)
                }

                // 3. Pinned Positions & Config-Time Scanner (THE CORE!)
                pinnedPositionsBlock(
                    sourceID: sourceID,
                    isPrimary: isPrimary,
                    pinnedPositions: pinnedPositionsBinding,
                    selectedTokenIDs: selectedTokenIDsBinding,
                    hasScanned: hasScannedBinding,
                    sourceBuilder: sourceBuilder,
                    canScan: addrOK && rpcCount > 0
                )

                // 4. Collapsible RPC Nodes for THIS chain (tucked cleanly out of the way!)
                DisclosureGroup(isExpanded: isRPCExpanded) {
                    rpcEndpointListEditor(
                        pool: rpcPoolBinding,
                        multicall3: multicall3Binding.wrappedValue,
                        showETHPresets: presetBinding.wrappedValue == .ethereumMainnet || presetBinding.wrappedValue == .custom,
                        showBasePresets: presetBinding.wrappedValue == .baseMainnet || presetBinding.wrappedValue == .baseAerodromeLegacy || presetBinding.wrappedValue == .custom
                    )
                    .padding(.top, 4)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text("该链 RPC 节点")
                            .font(.caption.weight(.medium))
                        Text(rpcCount > 0 ? "（\(rpcCount) 个启用 · \(rpcPreview)）" : "（未启用有效节点！）")
                            .font(.caption2)
                            .foregroundStyle(rpcCount > 0 ? Color.secondary : Color.red)
                            .lineLimit(1)
                    }
                }

                // 5. Collapsible Advanced Contract Addresses (hidden by default!)
                DisclosureGroup(isExpanded: isAdvExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        inlineMonospaceField(label: "CLFactory", text: clFactoryBinding)
                        inlineMonospaceField(label: "PosManager", text: positionManagerBinding)
                        inlineMonospaceField(label: "Multicall3", text: multicall3Binding)
                        inlineMonospaceField(label: "指定 Gauge", text: specificGaugeBinding, prompt: "留空扫描该链全厂")
                        if isPrimary {
                            HStack(spacing: 8) {
                                Text("奖励符号")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 72, alignment: .leading)
                                TextField("奖励符号", text: $vm.draft.aeroOptions.rewardSymbol)
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 110)
                            }
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text("高级合约地址")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("（CLFactory / PositionManager / Multicall3）")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 2)
        } label: {
            HStack(spacing: 8) {
                if !isPrimary {
                    Toggle("", isOn: enabled)
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                }

                Text(badgeText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(enabled.wrappedValue ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill((enabled.wrappedValue ? Color.accentColor : Color.secondary).opacity(0.14))
                    )

                Text(presetBinding.wrappedValue.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(enabled.wrappedValue ? .primary : .secondary)

                if isPrimary {
                    Text("主链")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.secondary.opacity(0.12))
                        )
                }

                Spacer()

                // Pinned position count badge
                Text(pinned.isEmpty ? "待扫描锁定" : "已锁定 \(pinned.count) 仓")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(pinned.isEmpty ? Color.orange : Color.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill((pinned.isEmpty ? Color.orange : Color.green).opacity(0.13))
                    )

                if let onRemove {
                    Button(action: onRemove) {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("移除此链来源")
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func pinnedPositionsBlock(
        sourceID: UUID,
        isPrimary: Bool,
        pinnedPositions: Binding<[PinnedAeroPosition]>,
        selectedTokenIDs: Binding<[String]>,
        hasScanned: Binding<Bool>,
        sourceBuilder: @escaping () -> AeroChainSource,
        canScan: Bool
    ) -> some View {
        let isScanning = vm.scanningSourceIDs.contains(sourceID)
        let discovered = vm.discoveredPositions[sourceID] ?? []
        let pinned = pinnedPositions.wrappedValue

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("已锁定监控仓位")
                        .font(.caption.weight(.semibold))
                    Text(pinned.isEmpty
                        ? "请点右侧「扫描链上仓位」勾选要监控的已质押 NFT"
                        : "运行期直连下方 \(pinned.count) 个仓位，绝不扫全厂")
                        .font(.caption2)
                        .foregroundStyle(pinned.isEmpty ? Color.orange : Color.secondary)
                }

                Spacer()

                Button {
                    vm.scanStakedPositions(for: sourceBuilder(), isPrimary: isPrimary, controller: controller)
                } label: {
                    HStack(spacing: 5) {
                        if isScanning {
                            ProgressView().controlSize(.small).scaleEffect(0.68)
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10.5))
                        }
                        Text(isScanning ? "扫描中…" : "扫描链上仓位")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isScanning || !canScan)
                .help("仅在此时扫描该链全部 Gauge 中已质押的 NFT 仓位")
            }

            if let err = vm.scanErrorMessages[sourceID] {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else if let status = vm.scanStatusMessages[sourceID] {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // If user scanned in this session, show interactive checkboxes for ALL discovered staked NFTs
            if !discovered.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(discovered) { pos in
                        let isPinned = pinned.contains(where: { $0.id == pos.id })
                        HStack(spacing: 8) {
                            Toggle(isOn: Binding(
                                get: { isPinned },
                                set: { checked in
                                    hasScanned.wrappedValue = true
                                    if checked {
                                        if !pinnedPositions.wrappedValue.contains(where: { $0.id == pos.id }) {
                                            pinnedPositions.wrappedValue.append(pos.toPinnedPosition())
                                        }
                                    } else {
                                        pinnedPositions.wrappedValue.removeAll { $0.id == pos.id }
                                    }
                                    selectedTokenIDs.wrappedValue = pinnedPositions.wrappedValue.map(\.tokenID)
                                }
                            )) {
                                HStack(spacing: 6) {
                                    Text("\(pos.token0Symbol) / \(pos.token1Symbol)")
                                        .font(.system(size: 12, weight: .medium))
                                    Text("tickSpacing \(pos.tickSpacing)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.tertiary)
                                    Text("#\(pos.tokenID)")
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Circle()
                                        .fill(pos.inRange ? Color.green : Color.purple)
                                        .frame(width: 6, height: 6)
                                    Text(pos.inRange ? "区间内" : "超区间")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(pos.inRange ? Color.secondary : Color.purple)
                                }
                            }
                            .toggleStyle(.checkbox)

                            Spacer()

                            VStack(alignment: .trailing, spacing: 1) {
                                if let liq = pos.liquidityUSD {
                                    Text(NumberFormatterUtil.formatUSD(liq))
                                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                                }
                                Text("待领 \(NumberFormatterUtil.formatToken(pos.earnedReward))")
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isPinned ? Color.accentColor.opacity(0.08) : Color(nsColor: .windowBackgroundColor))
                        )
                    }
                }
            } else if !pinned.isEmpty {
                // Show persisted locked positions cleanly even before clicking Scan!
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(pinned) { pin in
                        HStack(spacing: 8) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.green)
                            Text("\(pin.token0Symbol) / \(pin.token1Symbol)")
                                .font(.system(size: 12, weight: .medium))
                            Text("tickSpacing \(pin.tickSpacing)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                            Text("#\(pin.tokenID)")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(NumberFormatterUtil.shortAddress(pin.poolAddress))
                                .font(.system(size: 10.5).monospaced())
                                .foregroundStyle(.tertiary)
                            Button {
                                hasScanned.wrappedValue = true
                                pinnedPositions.wrappedValue.removeAll { $0.id == pin.id }
                                selectedTokenIDs.wrappedValue = pinnedPositions.wrappedValue.map(\.tokenID)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("取消监控此仓位")
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.green.opacity(0.07))
                        )
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
        )
    }

    // MARK: - Group ②: On-Chain Price Source & Cross-Chain Quoter

    @ViewBuilder
    private var pricingTabContent: some View {
        switch vm.draft.kind {
        case .aeroRewards:
            let isPrimaryBase = vm.draft.aeroOptions.networkPreset == .baseMainnet
                || vm.draft.aeroOptions.networkPreset == .baseAerodromeLegacy
            onChainPriceTabBody(
                pool: $vm.draft.aeroOptions.pricePool,
                primaryPresets: [
                    ("Base QuoterV2 (1 AERO)", .baseAerodromeSlipstreamQuoterAeroUSDC(tickSpacing: 100, quoteInputAmount: 1.0, crossChain: !isPrimaryBase)),
                    ("Base CL 深度现货", .baseAerodromeCLSpotAeroUSDC(crossChain: !isPrimaryBase)),
                    ("Base V2 Quote (1 AERO)", .baseAerodromeV2QuoteAeroUSDC(quoteInputAmount: 1.0, crossChain: !isPrimaryBase))
                ],
                secondaryPresets: [
                    ("ETH UniV4 xAERO/USDC", .ethereumUniswapV4xAeroUSDC()),
                    ("ETH Aero CL xAERO/USDT", .ethereumAeroCLxAeroUSDT()),
                    ("Base V2 储备价", .baseAerodromeAeroUSDC())
                ],
                rewardSymbol: vm.draft.aeroOptions.rewardSymbol.isEmpty ? "AERO" : vm.draft.aeroOptions.rewardSymbol
            )
        case .tokenBalance:
            onChainPriceTabBody(
                pool: $vm.draft.tokenBalanceOptions.pricePool,
                primaryPresets: [
                    ("ETH · Aero CL USDC/WETH", .ethereumAeroUSDCWETH()),
                    ("ETH · UniV4 xAERO/USDC", .ethereumUniswapV4xAeroUSDC())
                ],
                secondaryPresets: [
                    ("Base QuoterV2 (1 AERO)", .baseAerodromeSlipstreamQuoterAeroUSDC(crossChain: true))
                ],
                rewardSymbol: vm.draft.tokenBalanceOptions.customSymbol.isEmpty ? "TOKEN" : vm.draft.tokenBalanceOptions.customSymbol
            )
        case .customEthCall:
            Section {
                Text("自定义只读合约调用模板直接显示合约返回值，无需美元价格源。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func onChainPriceTabBody(
        pool: Binding<OnChainPricePoolConfig>,
        primaryPresets: [(String, OnChainPricePoolConfig)],
        secondaryPresets: [(String, OnChainPricePoolConfig)],
        rewardSymbol: String
    ) -> some View {
        let currentPool = pool.wrappedValue

        Section {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(Color.accentColor)
                    .font(.system(size: 12))
                    .padding(.top, 1)
                Text("仅用于计算美元估值（$）与实时 APR，完全不影响待领代币数量。推荐使用 Base 跨链 QuoterV2 按 1 \(rewardSymbol) 模拟真实 Swap 获取最接近市价的深度报价。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section("① 选择取价方式与一键预设") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(primaryPresets, id: \.0) { title, presetConfig in
                        Button(title) {
                            pool.wrappedValue = presetConfig
                        }
                        .controlSize(.small)
                    }
                }
                if !secondaryPresets.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(secondaryPresets, id: \.0) { title, presetConfig in
                            Button(title) {
                                pool.wrappedValue = presetConfig
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            let isBaseMain = (vm.draft.kind == .aeroRewards)
                && (vm.draft.aeroOptions.networkPreset == .baseMainnet || vm.draft.aeroOptions.networkPreset == .baseAerodromeLegacy)
            Picker("价格来源方式", selection: Binding(
                get: { pool.wrappedValue.poolType },
                set: { newType in
                    pool.wrappedValue = pool.wrappedValue.switchingPoolType(to: newType, isBaseChain: isBaseMain)
                }
            )) {
                ForEach(PricePoolType.allCases) { t in
                    Text(t.displayName).tag(t)
                }
            }

            if currentPool.poolType != .disabled {
                LabeledContent("当前生效方案") {
                    Text(currentPool.displayLabelWithQuoteHint(tokenSymbol: rewardSymbol))
                        .foregroundStyle(.primary)
                }
            }
        }

        if currentPool.poolType != .disabled && currentPool.poolType.isQuoterMode {
            Section("② Swap 询价输入设置") {
                Picker("询价输入模式", selection: pool.quoteInputMode) {
                    ForEach(PriceQuoteInputMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if currentPool.quoteInputMode == .fixedAmount {
                    HStack(spacing: 8) {
                        Text("指定询价输入")
                        TextField(
                            "数量",
                            text: Binding(
                                get: {
                                    let v = pool.wrappedValue.quoteInputAmount
                                    return v == floor(v) ? String(format: "%.0f", v) : String(v)
                                },
                                set: { raw in
                                    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if let num = Double(cleaned), num > 0 {
                                        pool.wrappedValue.quoteInputAmount = num
                                    }
                                }
                            ),
                            prompt: Text("1")
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 82)
                        .monospacedDigit()

                        Text(rewardSymbol)
                            .foregroundStyle(.secondary)

                        Spacer()

                        ForEach([1.0, 10.0, 100.0, 1000.0], id: \.self) { quickAmt in
                            Button("\(Int(quickAmt))") {
                                pool.wrappedValue.quoteInputAmount = quickAmt
                            }
                            .controlSize(.mini)
                        }
                    }
                }

                if currentPool.poolType == .slipstreamQuoter {
                    HStack(spacing: 8) {
                        Text("池子 TickSpacing")
                        TextField("tickSpacing", value: pool.quoterTickSpacing, format: .number)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 76)
                            .monospacedDigit()
                        Spacer()
                        ForEach([100, 200, 2000], id: \.self) { ts in
                            Button("\(ts)") {
                                pool.wrappedValue.quoterTickSpacing = ts
                            }
                            .controlSize(.mini)
                        }
                    }
                }
            }
        }

        if currentPool.poolType != .disabled {
            Section {
                Toggle("使用跨链独立 RPC 节点取价（例如仓位在 ETH，但直连 Base 查价）", isOn: Binding(
                    get: { pool.wrappedValue.useIndependentRPC },
                    set: { enabled in
                        pool.wrappedValue.useIndependentRPC = enabled
                        if enabled && (pool.wrappedValue.customRPCPool == nil || pool.wrappedValue.customRPCPool?.endpoints.isEmpty == true) {
                            pool.wrappedValue.customRPCPool = .defaultBase()
                        }
                    }
                ))

                if currentPool.useIndependentRPC {
                    let customPoolBinding = Binding<RPCPoolConfig>(
                        get: { pool.wrappedValue.customRPCPool ?? .defaultBase() },
                        set: { pool.wrappedValue.customRPCPool = $0 }
                    )
                    rpcEndpointListEditor(
                        pool: customPoolBinding,
                        multicall3: currentPool.customMulticall3Address,
                        showETHPresets: true,
                        showBasePresets: true
                    )
                }
            } header: {
                Text(currentPool.poolType.isQuoterMode ? "③ 取价链 RPC 节点" : "② 取价链 RPC 节点")
            }

            Section {
                DisclosureGroup("查看 / 自定义底层池子合约与精度", isExpanded: $vm.showPriceAdvancedContracts) {
                    TextField("池子备注名称", text: pool.label)

                    if currentPool.poolType == .uniswapV4 {
                        TextField("Uniswap V4 StateView 合约", text: pool.poolOrStateViewAddress)
                            .font(.system(.caption, design: .monospaced))
                        TextField("Uniswap V4 Pool ID (bytes32)", text: pool.v4PoolID)
                            .font(.system(.caption, design: .monospaced))
                    } else {
                        TextField(
                            currentPool.poolType == .slipstreamQuoter ? "QuoterV2 合约地址 (0x...)" : "链上池合约地址 (0x...)",
                            text: pool.poolOrStateViewAddress
                        )
                        .font(.system(.caption, design: .monospaced))
                    }

                    if currentPool.poolType.isQuoterMode {
                        TextField("卖出代币地址 (tokenIn)", text: pool.tokenInAddress)
                            .font(.system(.caption, design: .monospaced))
                        if currentPool.poolType == .slipstreamQuoter {
                            TextField("买入稳定币地址 (tokenOut)", text: pool.tokenOutAddress)
                                .font(.system(.caption, design: .monospaced))
                        }
                    }

                    HStack {
                        TextField("计价稳定币", text: pool.quoteSymbol)
                            .frame(maxWidth: 140)
                        Spacer()
                        if !currentPool.poolType.isQuoterMode {
                            Toggle("目标代币为 token0", isOn: pool.baseIsToken0)
                        }
                    }

                    HStack {
                        Stepper("目标精度: \(currentPool.baseDecimals)", value: pool.baseDecimals, in: 0...18)
                        Spacer()
                        Stepper("稳定币精度: \(currentPool.quoteDecimals)", value: pool.quoteDecimals, in: 0...18)
                    }
                }
            } header: {
                Text("高级合约参数（使用预设时无需改动）")
            }
        }
    }

    // MARK: - Group ③: Status Bar & Popover Appearance

    @ViewBuilder
    private var appearanceTabContent: some View {
        let disp = vm.draft.statusBarDisplay
        let sampleSymbol = previewSampleValues.symbol

        Section("① 一键风格与双行布局") {
            HStack(spacing: 6) {
                Button("上大下小") { vm.draft.statusBarDisplay = .presetStackedHeroTop() }
                    .controlSize(.small)
                Button("双层紧凑") { vm.draft.statusBarDisplay = .presetStackedCompact() }
                    .controlSize(.small)
                Button("上小下大") { vm.draft.statusBarDisplay = .presetStackedLabelValue() }
                    .controlSize(.small)
                Button("标准单行") { vm.draft.statusBarDisplay = .presetStandard() }
                    .controlSize(.small)
                Button("隐藏 \(sampleSymbol)") { vm.draft.statusBarDisplay = .presetCompactDual() }
                    .controlSize(.small)
                Button("纯数字") { vm.draft.statusBarDisplay = .presetPureNumber() }
                    .controlSize(.small)
                Button("仅美元") { vm.draft.statusBarDisplay = .presetUSDOnly() }
                    .controlSize(.small)
            }

            Picker("布局模式", selection: $vm.draft.statusBarDisplay.layoutMode) {
                ForEach(StatusBarLayoutMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            Toggle("紧凑字号与间距（更省菜单栏宽度）", isOn: $vm.draft.statusBarDisplay.compactFont)

            if disp.layoutMode != .singleLine {
                Picker("双层对齐方式", selection: $vm.draft.statusBarDisplay.stackedAlignment) {
                    ForEach(StatusBarStackedAlignment.allCases) { align in
                        Text(align.displayName).tag(align)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 12) {
                    Stepper(
                        value: Binding(
                            get: { disp.resolvedTopFontSize() },
                            set: { vm.draft.statusBarDisplay.topFontSize = ($0 * 2).rounded() / 2 }
                        ),
                        in: 6.5...13.5,
                        step: 0.5
                    ) {
                        Text(
                            disp.topFontSize > 0
                                ? String(format: "上行字号：%.1f pt", disp.resolvedTopFontSize())
                                : String(format: "上行字号：自动 (%.1f pt)", disp.resolvedTopFontSize())
                        )
                        .monospacedDigit()
                    }

                    Spacer()

                    Stepper(
                        value: Binding(
                            get: { disp.resolvedBottomFontSize() },
                            set: { vm.draft.statusBarDisplay.bottomFontSize = ($0 * 2).rounded() / 2 }
                        ),
                        in: 6.5...13.0,
                        step: 0.5
                    ) {
                        Text(
                            disp.bottomFontSize > 0
                                ? String(format: "下行字号：%.1f pt", disp.resolvedBottomFontSize())
                                : String(format: "下行字号：自动 (%.1f pt)", disp.resolvedBottomFontSize())
                        )
                        .monospacedDigit()
                    }
                }

                if disp.topFontSize > 0 || disp.bottomFontSize > 0 {
                    HStack {
                        Text("已自定义双行字号，上方预览条实时同步效果")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("恢复自动字号") {
                            vm.draft.statusBarDisplay.topFontSize = 0
                            vm.draft.statusBarDisplay.bottomFontSize = 0
                        }
                        .controlSize(.mini)
                    }
                }

                Toggle("柔化较小副行亮度（让主余额数字更突出）", isOn: $vm.draft.statusBarDisplay.dimSecondaryLine)
            }
        }

        Section("② 状态字体颜色、装饰图标与前缀") {
            // Visual text-color legend showing how the entire status bar widget's font color communicates state
            HStack(spacing: 10) {
                Text("状态字体颜色")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 3) {
                    Text("31.4")
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                    Text("正常")
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 3) {
                    Text("31.4")
                        .fontWeight(.semibold)
                        .foregroundStyle(.red)
                    Text("断开/>60s")
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 3) {
                    Text("31.4")
                        .fontWeight(.semibold)
                        .foregroundStyle(.orange)
                    Text("延迟20–60s")
                        .foregroundStyle(.secondary)
                }
                if vm.draft.kind == .aeroRewards {
                    HStack(spacing: 3) {
                        Text("31.4")
                            .fontWeight(.semibold)
                            .foregroundStyle(disp.showOutOfRangeWarning ? Color.purple : Color.secondary)
                        Text(disp.showOutOfRangeWarning ? "超区间" : "超区间(关)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .font(.system(size: 11).monospacedDigit())

            if vm.draft.kind == .aeroRewards {
                Toggle("仓位超出区间时将状态栏文字变紫提醒", isOn: $vm.draft.statusBarDisplay.showOutOfRangeWarning)
            }

            Toggle("显示装饰图标（纯美观，不代表状态）", isOn: Binding(
                get: { disp.iconMode == .always },
                set: { vm.draft.statusBarDisplay.iconMode = $0 ? .always : .hidden }
            ))

            if disp.iconMode == .always {
                Picker("装饰图标样式", selection: $vm.draft.statusBarDisplay.iconStyle) {
                    ForEach(StatusBarIconStyle.allCases) { style in
                        Label(style.displayName, systemImage: style.sfSymbol(for: vm.draft.kind))
                            .tag(style)
                    }
                }
            }

            TextField("自定义前缀（留空不显示）", text: $vm.draft.statusBarDisplay.prefix, prompt: Text("例如 Aero / ◆"))
        }

        Section("③ 状态栏数值内容") {
            Toggle("显示代币余额数值", isOn: $vm.draft.statusBarDisplay.showTokenAmount)

            if disp.showTokenAmount {
                Picker("余额小数位数", selection: $vm.draft.statusBarDisplay.tokenDecimals) {
                    Text("自动").tag(-1)
                    Text("0 位（整数）").tag(0)
                    Text("1 位").tag(1)
                    Text("2 位").tag(2)
                    Text("3 位").tag(3)
                    Text("4 位").tag(4)
                    Text("5 位").tag(5)
                    Text("6 位").tag(6)
                }
            }

            Toggle("显示代币名称（如 \(sampleSymbol)）", isOn: $vm.draft.statusBarDisplay.showTokenSymbol)
            Toggle("显示美元估值", isOn: $vm.draft.statusBarDisplay.showUSDValue)

            if disp.showUSDValue {
                Toggle("显示美元符号 ($)", isOn: $vm.draft.statusBarDisplay.showDollarSign)
                Picker("美元小数位数", selection: $vm.draft.statusBarDisplay.usdDecimals) {
                    Text("自动").tag(-1)
                    Text("0 位（整数）").tag(0)
                    Text("1 位").tag(1)
                    Text("2 位").tag(2)
                    Text("3 位").tag(3)
                    Text("4 位").tag(4)
                }
            }

            if disp.showTokenAmount && disp.showUSDValue {
                Picker(disp.layoutMode == .stackedLabelValue ? "大字主值项" : "显示顺序", selection: $vm.draft.statusBarDisplay.valueOrder) {
                    if disp.layoutMode == .stackedLabelValue {
                        Text("代币大字在下（上小美元）").tag(StatusBarValueOrder.tokenFirst)
                        Text("美元大字在下（上小代币）").tag(StatusBarValueOrder.usdFirst)
                    } else if disp.layoutMode == .stackedValueDetail {
                        Text("代币在上（大字） / 美元在下（小字）").tag(StatusBarValueOrder.tokenFirst)
                        Text("美元在上（大字） / 代币在下（小字）").tag(StatusBarValueOrder.usdFirst)
                    } else if disp.layoutMode == .stackedEqual {
                        Text("代币在上 / 美元在下").tag(StatusBarValueOrder.tokenFirst)
                        Text("美元在上 / 代币在下").tag(StatusBarValueOrder.usdFirst)
                    } else {
                        ForEach(StatusBarValueOrder.allCases) { order in
                            Text(order.displayName).tag(order)
                        }
                    }
                }

                if disp.layoutMode == .singleLine {
                    Picker("分隔样式", selection: $vm.draft.statusBarDisplay.separator) {
                        ForEach(StatusBarSeparator.allCases) { sep in
                            Text(sep.displayName).tag(sep)
                        }
                    }
                }
            }

            if vm.draft.kind == .aeroRewards {
                Toggle("附加日产出（+x.x/d）", isOn: $vm.draft.statusBarDisplay.showDailyRate)
                Toggle("附加估算 APR（xx.x%）", isOn: $vm.draft.statusBarDisplay.showAPR)
            }
        }

        Section {
            Toggle("弹窗与总览显示各链三档 Claim Gas 费用", isOn: $vm.draft.statusBarDisplay.showClaimGasInPopover)
            Toggle("弹窗显示钱包地址", isOn: $vm.draft.statusBarDisplay.showAddressInPopover)
            if vm.draft.kind == .aeroRewards {
                Toggle("弹窗与总览显示仓位 NFT ID", isOn: $vm.draft.statusBarDisplay.showPositionID)
            }
        } header: {
            Text("④ 弹窗与总览显示（隐私与 Gas 估算）")
        } footer: {
            Text("以上选项仅控制点击状态栏弹出的详情弹窗与主界面总览，不影响顶部状态栏内容；钱包地址与 NFT ID 默认关闭以防截屏泄露，Claim Gas 刷新间隔可在「④ 通用与策略」配置。")
                .font(.caption2)
        }
    }

    // MARK: - Group ④: General, Polling & RPC Strategy

    @ViewBuilder
    private var generalAndStrategyTabContent: some View {
        let enabledCount = vm.draft.rpcPool.enabledEndpoints.count
        let maxK = max(1, enabledCount)

        Section("监控项基本信息") {
            TextField("显示名称", text: $vm.draft.name)

            LabeledContent("预设模板") {
                Label(vm.draft.kind.displayName, systemImage: vm.draft.kind.systemImage)
                    .foregroundStyle(.secondary)
            }

            Picker("轮询间隔", selection: $vm.draft.refreshIntervalSeconds) {
                Text("10 秒").tag(10)
                Text("15 秒（推荐）").tag(15)
                Text("30 秒").tag(30)
                Text("60 秒").tag(60)
                Text("5 分钟").tag(300)
            }

            Picker("Claim Gas 更新间隔", selection: $vm.draft.gasRefreshIntervalSeconds) {
                Text("30 秒").tag(30)
                Text("1 分钟").tag(60)
                Text("2 分钟（推荐）").tag(120)
                Text("5 分钟").tag(300)
                Text("10 分钟").tag(600)
                Text("仅手动刷新").tag(0)
            }

            if vm.draft.id != controller.config.activeMonitorID {
                Button("设为当前状态栏显示项") {
                    controller.saveMonitor(vm.draft, makeActive: true)
                    vm.showSavedFeedback()
                }
            }
        }

        Section {
            Picker("多节点访问模式", selection: $vm.draft.rpcPool.routingMode) {
                ForEach(RPCRoutingMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            if vm.draft.rpcPool.routingMode == .fastestKOfN {
                Stepper(
                    "随机并发数：每次从 \(enabledCount) 个启用节点中随机选 \(min(vm.draft.rpcPool.sampleCount, maxK)) 个竞速",
                    value: Binding(
                        get: { min(vm.draft.rpcPool.sampleCount, maxK) },
                        set: { vm.draft.rpcPool.sampleCount = max(1, $0) }
                    ),
                    in: 1...maxK
                )
            }

            Toggle("仅采用 blockNumber > 本地最新区块的返回（防卡块节点抢占）", isOn: $vm.draft.rpcPool.requireMonotonicBlock)

            if vm.selectedID == controller.activeMonitor.id, let snap = controller.state.latestSnapshot {
                HStack {
                    Text("当前本地区块水位：#\(snap.blockNumber)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重置水位") {
                        controller.resetMonotonicWatermarkAndRefresh()
                    }
                    .controlSize(.mini)
                    .help("清空本地最高区块记录并重新拉取")
                }
            }

            Stepper(
                "单节点超时：\(vm.draft.rpcPool.requestTimeoutSeconds) 秒",
                value: $vm.draft.rpcPool.requestTimeoutSeconds,
                in: 3...25
            )
        } header: {
            Text("RPC 竞速与块高单调保护策略")
        } footer: {
            Text("各链的具体 RPC URL 已收纳在「① 仓位与链」对应链卡片内；所有配置自动持久化保存在 ~/Library/Application Support/ChainBar/config.json。")
                .font(.caption2)
        }
    }

    // MARK: - Reusable Compact Helpers

    private func inlineMonospaceField(label: String, text: Binding<String>, prompt: String = "") -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            TextField(label, text: text, prompt: prompt.isEmpty ? nil : Text(prompt))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10.5, design: .monospaced))
        }
    }

    @ViewBuilder
    private func rpcEndpointListEditor(
        pool: Binding<RPCPoolConfig>,
        multicall3: String,
        showETHPresets: Bool,
        showBasePresets: Bool
    ) -> some View {
        let enabledCount = pool.wrappedValue.enabledEndpoints.count

        VStack(alignment: .leading, spacing: 6) {
            ForEach(pool.endpoints) { $ep in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Toggle("", isOn: $ep.enabled)
                            .labelsHidden()
                            .toggleStyle(.checkbox)

                        TextField("名称", text: $ep.label, prompt: Text("节点名"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)

                        TextField("URL", text: $ep.url, prompt: Text("https://..."))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))

                        Button {
                            vm.probeSingle(ep, multicall3: multicall3, controller: controller)
                        } label: {
                            if vm.testingEndpointIDs.contains(ep.id) {
                                ProgressView().controlSize(.small).scaleEffect(0.65)
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .font(.system(size: 10.5))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(vm.testingEndpointIDs.contains(ep.id) || ep.url.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help("测试此节点延迟与块高")

                        Button {
                            if pool.wrappedValue.endpoints.count > 1 {
                                pool.wrappedValue.endpoints.removeAll { $0.id == ep.id }
                            }
                        } label: {
                            Image(systemName: "minus.circle")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .disabled(pool.wrappedValue.endpoints.count <= 1)
                        .help("移除此节点")
                    }

                    if let res = vm.probeResults[ep.id] {
                        HStack(spacing: 4) {
                            Image(systemName: res.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 9.5))
                                .foregroundStyle(res.success ? Color.green : Color.red)
                            Text(res.message)
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(res.success ? Color.secondary : Color.red)
                                .lineLimit(2)
                        }
                        .padding(.leading, 22)
                    }
                }
            }

            HStack(spacing: 6) {
                Button {
                    pool.wrappedValue.endpoints.append(RPCEndpoint(label: "", url: "", enabled: true))
                } label: {
                    Label("加节点", systemImage: "plus")
                }
                .controlSize(.mini)

                Menu("预设节点") {
                    Button("本地节点 (127.0.0.1:8545)") {
                        pool.wrappedValue.endpoints.append(RPCEndpoint(label: "本地节点", url: "http://127.0.0.1:8545", enabled: true))
                    }
                    if showETHPresets {
                        Divider()
                        Button("PublicNode (Ethereum)") {
                            pool.wrappedValue.endpoints.append(RPCEndpoint(label: "PublicNode ETH", url: "https://ethereum-rpc.publicnode.com", enabled: true))
                        }
                        Button("LlamaRPC (Ethereum)") {
                            pool.wrappedValue.endpoints.append(RPCEndpoint(label: "LlamaRPC ETH", url: "https://eth.llamarpc.com", enabled: true))
                        }
                        Button("DRPC (Ethereum)") {
                            pool.wrappedValue.endpoints.append(RPCEndpoint(label: "DRPC ETH", url: "https://eth.drpc.org", enabled: true))
                        }
                    }
                    if showBasePresets {
                        Divider()
                        Button("Base PublicNode") {
                            pool.wrappedValue.endpoints.append(RPCEndpoint(label: "Base PublicNode", url: "https://base-rpc.publicnode.com", enabled: true))
                        }
                        Button("Base 官方节点") {
                            pool.wrappedValue.endpoints.append(RPCEndpoint(label: "Base 官方", url: "https://mainnet.base.org", enabled: true))
                        }
                        Button("Base DRPC") {
                            pool.wrappedValue.endpoints.append(RPCEndpoint(label: "Base DRPC", url: "https://base.drpc.org", enabled: true))
                        }
                    }
                }
                .menuStyle(.borderedButton)
                .controlSize(.mini)

                Spacer()

                Button {
                    vm.probePool(pool.wrappedValue, multicall3: multicall3, controller: controller)
                } label: {
                    if vm.isTestingAllRPCs {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else {
                        Text("测试全部")
                    }
                }
                .controlSize(.mini)
                .disabled(vm.isTestingAllRPCs || enabledCount == 0)
            }
        }
    }
}
