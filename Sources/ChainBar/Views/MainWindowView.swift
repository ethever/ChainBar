import AppKit
import SwiftUI

enum MainWindowTab: String, CaseIterable, Identifiable {
    case dashboard = "总览"
    case settings = "配置"
    var id: String { rawValue }
}

@MainActor
final class MainWindowViewModel: ObservableObject {
    @Published var selectedID: UUID
    @Published var activeTab: MainWindowTab
    @Published var draft: MonitorItemConfig
    @Published var probeResults: [UUID: RPCEndpointProbeResult] = [:]
    @Published var testingEndpointIDs: Set<UUID> = []
    @Published var isTestingAllRPCs = false
    @Published var showAdvancedAero = false
    @Published var saveToast = false
    @Published var copiedKey: String? = nil

    // Multi-position scanner & multi-chain source UI state (Issues #5 & #7)
    @Published var discoveredPositions: [UUID: [DiscoveredStakedPosition]] = [:]
    @Published var scanningSourceIDs: Set<UUID> = []
    @Published var scanStatusMessages: [UUID: String] = [:]
    @Published var scanErrorMessages: [UUID: String] = [:]
    @Published var expandedExtraSourceIDs: Set<UUID> = []

    init(controller: AppController, initialTab: MainWindowTab) {
        let active = controller.activeMonitor
        self.selectedID = active.id
        self.activeTab = initialTab
        self.draft = active
    }

    func selectMonitor(_ id: UUID, controller: AppController) {
        selectedID = id
        if let found = controller.config.monitors.first(where: { $0.id == id }) {
            draft = found
            probeResults = [:]
            discoveredPositions = [:]
            scanStatusMessages = [:]
            scanErrorMessages = [:]
        }
    }

    func applyAeroPreset(_ preset: AeroNetworkPreset) {
        guard preset != .custom else { return }
        draft.aeroOptions.clFactoryAddress = preset.defaultCLFactory
        draft.aeroOptions.positionManagerAddress = preset.defaultPositionManager
        draft.aeroOptions.pricePool = preset.defaultPricePool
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

    func addEndpoint(label: String, url: String) {
        if !url.isEmpty, draft.rpcPool.endpoints.contains(where: { $0.url.caseInsensitiveCompare(url) == .orderedSame }) {
            return
        }
        draft.rpcPool.endpoints.append(RPCEndpoint(label: label, url: url, enabled: true))
    }

    func removeEndpoint(_ id: UUID) {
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

    func probeAll(controller: AppController) {
        isTestingAllRPCs = true
        let pool = draft.rpcPool
        let mc3 = draft.multicall3Address
        Task { [weak self] in
            let results = await controller.probeAllEnabled(pool: pool, multicall3Address: mc3)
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
            selectedTokenIDs: draft.aeroOptions.primarySelectedTokenIDs
        )
    }

    func scanStakedPositions(for source: AeroChainSource, controller: AppController) {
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
        scanStatusMessages[sid] = "正在扫描链上 Gauge 质押仓位…"

        Task { [weak self] in
            do {
                let (found, gaugeCount) = try await controller.discoverStakedPositions(for: resolved)
                self?.discoveredPositions[sid] = found
                if found.isEmpty {
                    self?.scanStatusMessages[sid] = "未在该地址发现已质押的 NFT 仓位（已扫描 \(gaugeCount) 个 Gauge）"
                } else {
                    self?.scanStatusMessages[sid] = "已扫描 \(gaugeCount) 个 Gauge，发现 \(found.count) 个已质押仓位（可多选勾选）"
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
        expandedExtraSourceIDs.insert(source.id)
    }

    func removeExtraSource(_ id: UUID) {
        draft.aeroOptions.extraSources.removeAll { $0.id == id }
        expandedExtraSourceIDs.remove(id)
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
        (try? ABICodec.normalizeAddress(vm.draft.accountAddress)) != nil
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
                    settingsForm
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

                // Keep ToolbarItem buttons completely isolated from TimelineView so clicks never drop!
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
                            controller.refreshNow(mode: .full, forceDiscovery: true)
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
                    .help("立即完整刷新链上数据")
                }
            }
        }
        .frame(minWidth: 780, minHeight: 540)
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

    // MARK: - Tab 1: Clean Native macOS Dashboard Canvas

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
                    // Top quiet live status bar (outside toolbar so it never blocks toolbar clicks)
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

                    // Unified Hero + KPI Native Surface (Apple System Settings / Battery style)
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

                    // Staked Positions Section
                    if !snap.aeroPositions.isEmpty {
                        let isMultiChain = snap.chainHeads.count > 1
                        VStack(alignment: .leading, spacing: 8) {
                            Text(isMultiChain ? "质押仓位（已汇总 \(snap.chainHeads.count) 条链 · \(snap.aeroPositions.count) 个仓位）" : "质押仓位")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)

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
                                                        .fill(pos.inRange ? Color.green : Color.orange)
                                                        .frame(width: 7, height: 7)
                                                    Text(pos.inRange ? "区间内" : "超出区间")
                                                        .font(.system(size: 12, weight: .medium))
                                                        .foregroundStyle(pos.inRange ? Color.primary : Color.orange)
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

                    if let note = snap.note {
                        nativeSurface {
                            Text(note)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // Quiet Infrastructure Footer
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
                                    Text("链上取价池：\(src)")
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

                        Text("访问策略：\(controller.activeMonitor.rpcPool.modeSummary)\(controller.activeMonitor.rpcPool.requireMonotonicBlock ? " · 区块号单调递增校验已开启" : "") · 休眠与熄屏自动暂停")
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

    // MARK: - Tab 2: Native macOS Grouped Settings Form

    private var settingsForm: some View {
        VStack(spacing: 0) {
            stickyStatusBarPreviewBar

            Divider()

            Form {
                Section("基本设置") {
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

                    if vm.draft.id != controller.config.activeMonitorID {
                        Button("设为当前状态栏显示项") {
                            controller.saveMonitor(vm.draft, makeActive: true)
                            vm.showSavedFeedback()
                        }
                    }
                }

                statusBarAppearanceSection

                rpcPoolSection

                Section("Multicall3 与账户地址") {
                    TextField("Multicall3 合约地址", text: $vm.draft.multicall3Address)
                        .font(.system(.caption, design: .monospaced))

                    TextField("钱包地址", text: $vm.draft.accountAddress, prompt: Text("0x..."))
                        .font(.system(.body, design: .monospaced))

                    if !vm.draft.accountAddress.isEmpty && !isAddressValid {
                        Text("请输入 0x 开头的 42 位十六进制地址")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                templateSpecificSections
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if vm.saveToast {
                    Label("已保存并立即刷新", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if hasUnsavedChanges {
                    Text("有未保存的更改")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("纯链上直连 · 零外部价格 API")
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

                Button("保存并刷新") {
                    controller.saveMonitor(vm.draft, makeActive: vm.draft.id == controller.config.activeMonitorID)
                    vm.showSavedFeedback()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isAddressValid || vm.draft.rpcPool.enabledEndpoints.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var previewSampleValues: (amount: Double, symbol: String, usd: Double?, daily: Double?, apr: Double?) {
        let liveSnap = (vm.selectedID == controller.activeMonitor.id) ? controller.state.latestSnapshot : nil
        let sampleAmount = liveSnap?.rawPrimaryAmount ?? 27.0502
        let sampleSymbol: String = {
            if let s = liveSnap?.rawPrimarySymbol { return s }
            switch vm.draft.kind {
            case .aeroRewards: return vm.draft.aeroOptions.rewardSymbol.isEmpty ? "AERO" : vm.draft.aeroOptions.rewardSymbol
            case .tokenBalance: return vm.draft.tokenBalanceOptions.customSymbol.isEmpty ? "ETH" : vm.draft.tokenBalanceOptions.customSymbol
            case .customEthCall: return vm.draft.customCallOptions.unitLabel
            }
        }()
        let sampleUSD = liveSnap?.rawUSDValue ?? (vm.draft.kind == .customEthCall ? nil : 9.61)
        let sampleDaily = liveSnap?.rawDailyAmount ?? (vm.draft.kind == .aeroRewards ? 6.5 : nil)
        let sampleAPR = liveSnap?.estimatedAPRPercent ?? (vm.draft.kind == .aeroRewards ? 21.4 : nil)
        return (sampleAmount, sampleSymbol, sampleUSD, sampleDaily, sampleAPR)
    }

    /// Always-visible sticky header pinned above the scrollable Settings Form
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

        let topWeight: Font.Weight
        let botWeight: Font.Weight
        let topOpacity: Double
        let botOpacity: Double
        switch rendered.layoutMode {
        case .stackedValueDetail:
            topWeight = topPt >= botPt ? .semibold : .medium
            botWeight = botPt > topPt ? .semibold : .regular
            topOpacity = (disp.dimSecondaryLine && botPt > topPt + 0.4) ? 0.65 : 1.0
            botOpacity = (disp.dimSecondaryLine && topPt >= botPt) ? 0.62 : 1.0
        case .stackedLabelValue:
            topWeight = topPt > botPt + 0.4 ? .semibold : .medium
            botWeight = .bold
            topOpacity = (disp.dimSecondaryLine && botPt >= topPt) ? 0.68 : 1.0
            botOpacity = (disp.dimSecondaryLine && topPt > botPt + 0.4) ? 0.62 : 1.0
        default:
            if topPt > botPt + 0.4 {
                topWeight = .semibold; botWeight = .regular
                topOpacity = 1.0; botOpacity = disp.dimSecondaryLine ? 0.62 : 1.0
            } else if botPt > topPt + 0.4 {
                topWeight = .regular; botWeight = .semibold
                topOpacity = disp.dimSecondaryLine ? 0.68 : 1.0; botOpacity = 1.0
            } else {
                topWeight = .medium; botWeight = .medium
                topOpacity = 1.0; botOpacity = 1.0
            }
        }

        let subtitle: String = {
            var parts = [disp.layoutMode.shortName]
            if disp.compactFont { parts.append("紧凑") }
            if rendered.isStacked {
                parts.append(disp.stackedAlignment.displayName)
                parts.append(String(format: "上 %.1f / 下 %.1fpt", topPt, botPt))
            }
            return parts.joined(separator: " · ")
        }()

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("状态栏实时预览")
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            // Realistic macOS dark menu-bar preview strip (exact proportions to NSStatusItem)
            HStack(spacing: 4) {
                if disp.iconMode == .always {
                    Image(systemName: disp.iconStyle.sfSymbol(for: vm.draft.kind))
                        .font(.system(size: disp.compactFont ? 11 : 12, weight: .medium))
                }
                if rendered.isStacked, let bottom = rendered.bottomLine {
                    let hAlign: HorizontalAlignment = {
                        switch disp.stackedAlignment {
                        case .leading: return .leading
                        case .center: return .center
                        case .trailing: return .trailing
                        }
                    }()
                    VStack(alignment: hAlign, spacing: -1.5) {
                        Text(rendered.topLine)
                            .font(.system(size: topPt, weight: topWeight).monospacedDigit())
                            .opacity(topOpacity)
                            .lineLimit(1)
                        Text(bottom)
                            .font(.system(size: botPt, weight: botWeight).monospacedDigit())
                            .opacity(botOpacity)
                            .lineLimit(1)
                    }
                } else if !rendered.topLine.isEmpty {
                    Text(rendered.topLine)
                        .font(.system(size: disp.compactFont ? 11.5 : 12.5, weight: .medium).monospacedDigit())
                        .lineLimit(1)
                }
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 1.0)), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
            )
            .help("上方固定预览栏会随下方任意外观设置实时更新")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var statusBarAppearanceSection: some View {
        let disp = vm.draft.statusBarDisplay
        let sample = previewSampleValues
        let sampleSymbol = sample.symbol

        return Section {
            // Quick presets (including top-large stacked hero preset for Issue #8 & Issue #1)
            VStack(alignment: .leading, spacing: 6) {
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
            }

            // Layout & density controls (Issues #1 & #8)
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
                        Text("已自定义双行字号，可在上方预览条实时对比清晰度")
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

            // Icon controls (Issue #4: includes cat.fill & cat)
            Picker("前置图标", selection: $vm.draft.statusBarDisplay.iconMode) {
                ForEach(StatusBarIconMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            if disp.iconMode != .hidden {
                Picker("图标样式", selection: $vm.draft.statusBarDisplay.iconStyle) {
                    ForEach(StatusBarIconStyle.allCases) { style in
                        Label(style.displayName, systemImage: style.sfSymbol(for: vm.draft.kind))
                            .tag(style)
                    }
                }
            }

            TextField("自定义前缀（留空不显示）", text: $vm.draft.statusBarDisplay.prefix, prompt: Text("例如 Aero / ◆"))

            // Token controls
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

            // USD controls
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

            // Mix-and-match order & separator when both are visible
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

            // Extra telemetry toggles
            if vm.draft.kind == .aeroRewards {
                Toggle("附加日产出（+x.x/d）", isOn: $vm.draft.statusBarDisplay.showDailyRate)
                Toggle("附加估算 APR（xx.x%）", isOn: $vm.draft.statusBarDisplay.showAPR)
            }

            Toggle("状态栏弹窗显示钱包地址", isOn: $vm.draft.statusBarDisplay.showAddressInPopover)
            if vm.draft.kind == .aeroRewards {
                Toggle("显示仓位 NFT ID", isOn: $vm.draft.statusBarDisplay.showPositionID)
            }
        } header: {
            Text("状态栏与弹窗外观（支持自由混搭）")
        } footer: {
            Text("顶部预览条固定置顶，向下滚动调整任意开关均可实时看到效果；仅修改外观时保存会立刻生效，无需等待链上请求。")
                .font(.caption2)
        }
    }

    private var rpcPoolSection: some View {
        let enabledCount = vm.draft.rpcPool.enabledEndpoints.count
        let maxK = max(1, enabledCount)

        return Section {
            ForEach($vm.draft.rpcPool.endpoints) { $ep in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Toggle("", isOn: $ep.enabled)
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                            .help("启用或禁用此节点")

                        TextField("名称", text: $ep.label, prompt: Text("节点名称"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 118)

                        TextField("URL", text: $ep.url, prompt: Text("https://..."))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))

                        Button {
                            vm.probeSingle(ep, controller: controller)
                        } label: {
                            if vm.testingEndpointIDs.contains(ep.id) {
                                ProgressView().controlSize(.small).scaleEffect(0.7)
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .font(.system(size: 11))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(vm.testingEndpointIDs.contains(ep.id) || ep.url.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help("单独测试此节点延迟与块高")

                        Button {
                            vm.removeEndpoint(ep.id)
                        } label: {
                            Image(systemName: "minus.circle")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .disabled(vm.draft.rpcPool.endpoints.count <= 1)
                        .help("移除此节点")
                    }

                    if let res = vm.probeResults[ep.id] {
                        HStack(spacing: 5) {
                            Image(systemName: res.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(res.success ? Color.green : Color.red)
                            Text(res.message)
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(res.success ? Color.secondary : Color.red)
                                .lineLimit(2)
                        }
                        .padding(.leading, 24)
                    }
                }
                .padding(.vertical, 2)
            }

            if enabledCount == 0 {
                Text("请至少启用一个有效的 RPC 节点")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Button {
                    vm.addEndpoint(label: "", url: "")
                } label: {
                    Label("添加节点", systemImage: "plus")
                }
                .controlSize(.small)

                Menu("添加预设节点") {
                    Button("本地节点 (127.0.0.1:8545)") {
                        vm.addEndpoint(label: "本地节点", url: "http://127.0.0.1:8545")
                    }
                    Button("PublicNode (Ethereum)") {
                        vm.addEndpoint(label: "PublicNode ETH", url: "https://ethereum-rpc.publicnode.com")
                    }
                    Button("LlamaRPC (Ethereum)") {
                        vm.addEndpoint(label: "LlamaRPC ETH", url: "https://eth.llamarpc.com")
                    }
                    Button("DRPC (Ethereum)") {
                        vm.addEndpoint(label: "DRPC ETH", url: "https://eth.drpc.org")
                    }
                    Divider()
                    Button("Base 官方节点") {
                        vm.addEndpoint(label: "Base 官方", url: "https://mainnet.base.org")
                    }
                    Button("PublicNode (Base)") {
                        vm.addEndpoint(label: "PublicNode Base", url: "https://base-rpc.publicnode.com")
                    }
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)

                Spacer()

                Button {
                    vm.probeAll(controller: controller)
                } label: {
                    if vm.isTestingAllRPCs {
                        ProgressView().controlSize(.small).scaleEffect(0.75)
                    } else {
                        Text("测试全部启用节点")
                    }
                }
                .controlSize(.small)
                .disabled(vm.isTestingAllRPCs || enabledCount == 0)
            }

            Picker("访问模式", selection: $vm.draft.rpcPool.routingMode) {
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

            Toggle("仅采用 blockNumber > 本地最新区块的返回（本地无记录时为 0）", isOn: $vm.draft.rpcPool.requireMonotonicBlock)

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
                in: 3...20
            )
        } header: {
            Text("RPC 节点池与访问策略（本地持久化）")
        } footer: {
            Text("所有配置自动持久化保存在 ~/Library/Application Support/ChainBar/config.json。竞速模式下收到首个满足区块号条件的结果即刻取消其余请求以节约资源。")
                .font(.caption2)
        }
    }

    @ViewBuilder
    private var templateSpecificSections: some View {
        switch vm.draft.kind {
        case .aeroRewards:
            Section {
                Picker("主链网络预设", selection: Binding(
                    get: { vm.draft.aeroOptions.networkPreset },
                    set: { newPreset in
                        vm.draft.aeroOptions.networkPreset = newPreset
                        vm.applyAeroPreset(newPreset)
                    }
                )) {
                    ForEach(AeroNetworkPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }

                // Primary chain staked NFT position scanner & multi-select (Issue #7)
                stakedPositionPickerBlock(
                    sourceID: vm.draft.id,
                    sourceBuilder: { vm.primaryAeroSourceFromDraft() },
                    selectedTokenIDs: $vm.draft.aeroOptions.primarySelectedTokenIDs,
                    canScan: isAddressValid && !vm.draft.rpcPool.enabledEndpoints.isEmpty
                )

                DisclosureGroup("高级合约地址", isExpanded: $vm.showAdvancedAero) {
                    TextField("CLFactory", text: $vm.draft.aeroOptions.clFactoryAddress)
                        .font(.system(.caption, design: .monospaced))
                    TextField("PositionManager", text: $vm.draft.aeroOptions.positionManagerAddress)
                        .font(.system(.caption, design: .monospaced))
                    TextField("奖励符号", text: $vm.draft.aeroOptions.rewardSymbol)
                    TextField("指定单个 Gauge（留空自动扫描）", text: $vm.draft.aeroOptions.specificGaugeAddress)
                        .font(.system(.caption, design: .monospaced))
                }
            } header: {
                Text("Aero 主链协议与仓位筛选")
            } footer: {
                Text("留空筛选时自动跟踪该钱包全部已质押仓位；点击「扫描已质押仓位」后可勾选指定单个或多个 NFT。")
                    .font(.caption2)
            }

            extraChainSourcesSection

            let isPrimaryBase = vm.draft.aeroOptions.networkPreset == .baseMainnet || vm.draft.aeroOptions.networkPreset == .baseAerodromeLegacy
            onChainPricePoolSection(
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
            Section("余额模板参数") {
                TextField("ERC-20 合约地址（留空查原生 ETH）", text: $vm.draft.tokenBalanceOptions.tokenContractAddress)
                    .font(.system(.body, design: .monospaced))
                TextField("自定义符号（可选）", text: $vm.draft.tokenBalanceOptions.customSymbol)
            }

            onChainPricePoolSection(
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
            Section("自定义只读调用参数") {
                TextField("目标合约地址", text: $vm.draft.customCallOptions.contractAddress)
                    .font(.system(.body, design: .monospaced))
                TextField("函数签名或 4-byte Selector", text: $vm.draft.customCallOptions.functionSignature, prompt: Text("earned(address) 或 0x008cc262"))
                    .font(.system(.body, design: .monospaced))
                Toggle("将账户地址作为第 1 个 ABI 参数传入", isOn: $vm.draft.customCallOptions.passAccountAsFirstArg)
                Stepper("数值精度 (decimals): \(vm.draft.customCallOptions.decimals)", value: $vm.draft.customCallOptions.decimals, in: 0...36)
                TextField("单位标签", text: $vm.draft.customCallOptions.unitLabel)
            }
        }
    }

    // MARK: - Staked NFT Position Scanner & Multi-Select (Issue #7)

    @ViewBuilder
    private func stakedPositionPickerBlock(
        sourceID: UUID,
        sourceBuilder: @escaping () -> AeroChainSource,
        selectedTokenIDs: Binding<[String]>,
        canScan: Bool
    ) -> some View {
        let isScanning = vm.scanningSourceIDs.contains(sourceID)
        let discovered = vm.discoveredPositions[sourceID] ?? []
        let selectedCount = selectedTokenIDs.wrappedValue.count

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("监控仓位筛选")
                        .font(.system(size: 12.5, weight: .medium))
                    Text(selectedCount == 0
                        ? "当前：自动跟踪该链下全部已质押仓位"
                        : "当前：仅跟踪已勾选的 \(selectedCount) 个 NFT 仓位")
                        .font(.caption)
                        .foregroundStyle(selectedCount == 0 ? Color.secondary : Color.accentColor)
                }

                Spacer()

                if selectedCount > 0 {
                    Button("全部自动") {
                        selectedTokenIDs.wrappedValue = []
                    }
                    .controlSize(.small)
                    .help("清空筛选并恢复自动聚合全部已质押仓位")
                }

                Button {
                    vm.scanStakedPositions(for: sourceBuilder(), controller: controller)
                } label: {
                    HStack(spacing: 5) {
                        if isScanning {
                            ProgressView().controlSize(.small).scaleEffect(0.7)
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 11))
                        }
                        Text(isScanning ? "扫描中…" : "扫描已质押仓位")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isScanning || !canScan)
                .help("直连当前 RPC 扫描该地址在各 Gauge 中质押的 NFT 仓位")
            }

            if let err = vm.scanErrorMessages[sourceID] {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let status = vm.scanStatusMessages[sourceID] {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !discovered.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(discovered) { pos in
                        let isChecked = selectedTokenIDs.wrappedValue.isEmpty
                            || selectedTokenIDs.wrappedValue.contains(pos.tokenID)
                        let isOnlyRemainingChecked = !selectedTokenIDs.wrappedValue.isEmpty
                            && selectedTokenIDs.wrappedValue.count == 1
                            && selectedTokenIDs.wrappedValue.contains(pos.tokenID)

                        HStack(spacing: 8) {
                            Toggle(isOn: Binding(
                                get: { isChecked },
                                set: { newVal in
                                    let allIDs = discovered.map(\.tokenID)
                                    if newVal {
                                        if !selectedTokenIDs.wrappedValue.isEmpty,
                                           !selectedTokenIDs.wrappedValue.contains(pos.tokenID) {
                                            selectedTokenIDs.wrappedValue.append(pos.tokenID)
                                        }
                                    } else {
                                        if selectedTokenIDs.wrappedValue.isEmpty {
                                            let remaining = allIDs.filter { $0 != pos.tokenID }
                                            if !remaining.isEmpty {
                                                selectedTokenIDs.wrappedValue = remaining
                                            }
                                        } else if selectedTokenIDs.wrappedValue.count > 1 {
                                            selectedTokenIDs.wrappedValue.removeAll { $0 == pos.tokenID }
                                        }
                                    }
                                }
                            )) {
                                HStack(spacing: 6) {
                                    Text("\(pos.token0Symbol) / \(pos.token1Symbol)")
                                        .font(.system(size: 12.5, weight: .medium))
                                    Text("tickSpacing \(pos.tickSpacing)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.tertiary)
                                    Text("#\(pos.tokenID)")
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Circle()
                                        .fill(pos.inRange ? Color.green : Color.orange)
                                        .frame(width: 6, height: 6)
                                    Text(pos.inRange ? "区间内" : "超区间")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(pos.inRange ? Color.secondary : Color.orange)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(isOnlyRemainingChecked)

                            Spacer()

                            VStack(alignment: .trailing, spacing: 1) {
                                if let liq = pos.liquidityUSD {
                                    Text(NumberFormatterUtil.formatUSD(liq))
                                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                }
                                Text("待领 \(NumberFormatterUtil.formatToken(pos.earnedReward))")
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
                        )
                    }
                }
            } else if selectedCount > 0 {
                // Show previously saved tokenID filters even before clicking Scan in this session
                HStack(spacing: 6) {
                    Text("已固定 NFT ID：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(selectedTokenIDs.wrappedValue, id: \.self) { tid in
                        HStack(spacing: 3) {
                            Text("#\(tid)")
                                .font(.system(size: 11).monospacedDigit())
                            Button {
                                selectedTokenIDs.wrappedValue.removeAll { $0 == tid }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.accentColor.opacity(0.12))
                        )
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Multi-Chain / Extra Aero Sources (Issue #5)

    private var extraChainSourcesSection: some View {
        Section {
            if vm.draft.aeroOptions.extraSources.isEmpty {
                Text("当前仅监控上方主链。如需同时汇总 Base Aerodrome 或其它钱包/链上的已质押 NFT 仓位，点击下方按钮即可添加。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach($vm.draft.aeroOptions.extraSources) { $source in
                    let srcID = source.id
                    let isExpanded = Binding<Bool>(
                        get: { vm.expandedExtraSourceIDs.contains(srcID) },
                        set: { open in
                            if open {
                                vm.expandedExtraSourceIDs.insert(srcID)
                            } else {
                                vm.expandedExtraSourceIDs.remove(srcID)
                            }
                        }
                    )

                    DisclosureGroup(isExpanded: isExpanded) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text("标签")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 48, alignment: .leading)
                                TextField("链标签", text: $source.label, prompt: Text("Base / ETH"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 100)

                                Picker("预设", selection: Binding(
                                    get: { source.networkPreset },
                                    set: { newPreset in
                                        source.networkPreset = newPreset
                                        if newPreset != .custom {
                                            source.label = newPreset.shortBadge
                                            source.clFactoryAddress = newPreset.defaultCLFactory
                                            source.positionManagerAddress = newPreset.defaultPositionManager
                                            source.rpcPool = newPreset.defaultRPCPool
                                        }
                                    }
                                )) {
                                    ForEach(AeroNetworkPreset.allCases) { p in
                                        Text(p.displayName).tag(p)
                                    }
                                }
                            }

                            HStack(spacing: 8) {
                                Text("钱包")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 48, alignment: .leading)
                                TextField("钱包地址", text: $source.accountAddress, prompt: Text("留空则沿用主钱包地址"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.caption, design: .monospaced))
                            }

                            // Compact RPC endpoints for this extra chain
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("该链 RPC 节点")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        source.rpcPool.endpoints.append(RPCEndpoint(label: "", url: "", enabled: true))
                                    } label: {
                                        Label("加节点", systemImage: "plus")
                                    }
                                    .controlSize(.mini)
                                }

                                ForEach($source.rpcPool.endpoints) { $ep in
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Toggle("", isOn: $ep.enabled)
                                                .labelsHidden()
                                                .toggleStyle(.checkbox)
                                            TextField("名称", text: $ep.label, prompt: Text("节点名"))
                                                .labelsHidden()
                                                .textFieldStyle(.roundedBorder)
                                                .frame(width: 100)
                                            TextField("URL", text: $ep.url, prompt: Text("https://..."))
                                                .labelsHidden()
                                                .textFieldStyle(.roundedBorder)
                                                .font(.system(.caption, design: .monospaced))
                                            Button {
                                                vm.probeSingle(ep, multicall3: source.multicall3Address, controller: controller)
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

                                            Button {
                                                if source.rpcPool.endpoints.count > 1 {
                                                    source.rpcPool.endpoints.removeAll { $0.id == ep.id }
                                                }
                                            } label: {
                                                Image(systemName: "minus.circle")
                                                    .font(.system(size: 11))
                                            }
                                            .buttonStyle(.borderless)
                                            .foregroundStyle(.secondary)
                                            .disabled(source.rpcPool.endpoints.count <= 1)
                                        }
                                        if let res = vm.probeResults[ep.id] {
                                            Text(res.message)
                                                .font(.system(size: 10.5).monospacedDigit())
                                                .foregroundStyle(res.success ? Color.secondary : Color.red)
                                                .padding(.leading, 22)
                                        }
                                    }
                                }
                            }

                            Divider()

                            let effectiveAddr = source.accountAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? vm.draft.accountAddress
                                : source.accountAddress
                            let sourceAddrValid = (try? ABICodec.normalizeAddress(effectiveAddr)) != nil

                            stakedPositionPickerBlock(
                                sourceID: srcID,
                                sourceBuilder: { source },
                                selectedTokenIDs: $source.selectedTokenIDs,
                                canScan: sourceAddrValid && !source.rpcPool.enabledEndpoints.isEmpty
                            )

                            HStack(spacing: 8) {
                                Text("CLFactory")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 64, alignment: .leading)
                                TextField("CLFactory", text: $source.clFactoryAddress)
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 10.5, design: .monospaced))
                            }
                            HStack(spacing: 8) {
                                Text("PosManager")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 64, alignment: .leading)
                                TextField("PositionManager", text: $source.positionManagerAddress)
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 10.5, design: .monospaced))
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        HStack(spacing: 8) {
                            Toggle("", isOn: $source.enabled)
                                .labelsHidden()
                                .toggleStyle(.checkbox)

                            Text(source.displayBadge)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(source.enabled ? Color.accentColor : Color.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill((source.enabled ? Color.accentColor : Color.secondary).opacity(0.14))
                                )

                            Text(source.networkPreset.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(source.enabled ? .primary : .secondary)

                            Text(source.selectedTokenIDs.isEmpty ? "全部仓位" : "已选 \(source.selectedTokenIDs.count) 仓")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Spacer()

                            Button {
                                vm.removeExtraSource(srcID)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("移除此多链来源")
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                Button {
                    vm.addExtraSource(.presetBaseAerodrome())
                } label: {
                    Label("Base (Aero)", systemImage: "plus")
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
        } header: {
            Text("多链 / 额外仓位聚合（不同链 NFT 统一汇总）")
        } footer: {
            Text("支持将 Ethereum 与 Base 等多条链上的 Aero / Aerodrome 质押 NFT 仓位并发拉取并汇总到同一状态栏；每条链维护独立的 RPC 节点池与区块水位。")
                .font(.caption2)
        }
    }

    // MARK: - On-Chain Price Source & Cross-Chain Quoter (Issue #6)

    @ViewBuilder
    private func onChainPricePoolSection(
        pool: Binding<OnChainPricePoolConfig>,
        primaryPresets: [(String, OnChainPricePoolConfig)],
        secondaryPresets: [(String, OnChainPricePoolConfig)],
        rewardSymbol: String
    ) -> some View {
        let currentPool = pool.wrappedValue
        Section {
            Picker("价格来源方式", selection: pool.poolType) {
                ForEach(PricePoolType.allCases) { t in
                    Text(t.displayName).tag(t)
                }
            }

            if currentPool.poolType != .disabled {
                VStack(alignment: .leading, spacing: 6) {
                    Text("一键预设（推荐 Base 跨链深度池 / QuoterV2 真实询价）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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

                LabeledContent("当前取价方式") {
                    Text(currentPool.displayLabelWithQuoteHint(tokenSymbol: rewardSymbol))
                }

                LabeledContent(currentPool.poolType == .uniswapV4 ? "当前 Pool ID" : "当前合约地址") {
                    Text(currentPool.fullIdentifier)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                // Quoter / Router Swap Input Controls (Issue #6)
                if currentPool.poolType.isQuoterMode {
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

                    TextField("卖出代币地址 (tokenIn)", text: pool.tokenInAddress, prompt: Text("Base AERO: 0x9401..."))
                        .font(.system(.caption, design: .monospaced))

                    if currentPool.poolType == .slipstreamQuoter {
                        TextField("买入稳定币地址 (tokenOut)", text: pool.tokenOutAddress, prompt: Text("Base USDC: 0x8335..."))
                            .font(.system(.caption, design: .monospaced))

                        HStack(spacing: 8) {
                            Text("池子 TickSpacing")
                            TextField(
                                "tickSpacing",
                                value: pool.quoterTickSpacing,
                                format: .number
                            )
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

                // Cross-chain independent RPC toggle & endpoints (Issue #6)
                Toggle("使用跨链独立 RPC 节点取价（例如主链 ETH，价格直连 Base）", isOn: Binding(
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

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("取价链独立 RPC 节点池")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Base 预设") {
                                pool.wrappedValue.customRPCPool = .defaultBase()
                            }
                            .controlSize(.mini)
                            Button("ETH 预设") {
                                pool.wrappedValue.customRPCPool = .defaultEthereum()
                            }
                            .controlSize(.mini)
                            Button {
                                var p = pool.wrappedValue.customRPCPool ?? .defaultBase()
                                p.endpoints.append(RPCEndpoint(label: "", url: "", enabled: true))
                                pool.wrappedValue.customRPCPool = p
                            } label: {
                                Label("加节点", systemImage: "plus")
                            }
                            .controlSize(.mini)
                        }

                        ForEach(customPoolBinding.endpoints) { $ep in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Toggle("", isOn: $ep.enabled)
                                        .labelsHidden()
                                        .toggleStyle(.checkbox)
                                    TextField("名称", text: $ep.label, prompt: Text("Base RPC"))
                                        .labelsHidden()
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 108)
                                    TextField("URL", text: $ep.url, prompt: Text("https://..."))
                                        .labelsHidden()
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(.caption, design: .monospaced))
                                    Button {
                                        vm.probeSingle(ep, multicall3: currentPool.customMulticall3Address, controller: controller)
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

                                    Button {
                                        if var p = pool.wrappedValue.customRPCPool, p.endpoints.count > 1 {
                                            p.endpoints.removeAll { $0.id == ep.id }
                                            pool.wrappedValue.customRPCPool = p
                                        }
                                    } label: {
                                        Image(systemName: "minus.circle")
                                            .font(.system(size: 11))
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .disabled((pool.wrappedValue.customRPCPool?.endpoints.count ?? 1) <= 1)
                                }
                                if let res = vm.probeResults[ep.id] {
                                    Text(res.message)
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(res.success ? Color.secondary : Color.red)
                                        .padding(.leading, 22)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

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
            Text("链上价格来源池与跨链询价（USDC / USDT · 零外部 API）")
        } footer: {
            Text("支持同链现货读取，也支持跨链直连 Base Aerodrome 深度池或 QuoterV2 模拟真实 Swap（默认指定 1 AERO 单价，也可切换按当前待领余额计算真实滑点价），100% 纯链上零外部联网。")
                .font(.caption2)
        }
    }
}
