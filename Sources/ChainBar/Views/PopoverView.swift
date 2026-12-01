import AppKit
import SwiftUI

@MainActor
final class PopoverViewModel: ObservableObject {
    @Published var copiedFeedback = false

    func triggerCopied() {
        copiedFeedback = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            self?.copiedFeedback = false
        }
    }
}

/// Live block freshness strip (`● 6秒前 · #26513518`), ticking 1s ONLY while visible on screen.
struct FreshnessStatusLine: View {
    let snapshot: MonitorSnapshot?
    let hasError: Bool
    let isRefreshing: Bool
    let showTransportMeta: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 6) {
                let level = freshnessLevel(at: context.date)
                Circle()
                    .fill(dotColor(for: level))
                    .frame(width: 7, height: 7)

                if let snap = snapshot {
                    let blockAge = snap.blockAgeSeconds(at: context.date)
                    let fetchAge = snap.fetchAgeSeconds(at: context.date)

                    Text(NumberFormatterUtil.formatRelativeAge(blockAge))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(level == .fresh ? Color.secondary : dotColor(for: level))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(.quaternary)

                    if snap.chainHeads.count > 1 {
                        Text("\(snap.chainHeads.count) 链 · #\(snap.blockNumber)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .textSelection(.enabled)
                    } else {
                        Text("#\(snap.blockNumber)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .textSelection(.enabled)
                    }

                    if blockAge > 60 && fetchAge <= 20 && !hasError {
                        Text("节点滞后")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.red)
                    } else if showTransportMeta {
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(.quaternary)
                        Text("\(snap.usedMulticall3 ? "Multicall3" : "RPC") · \(snap.latencyMs)ms")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                } else if hasError {
                    Text("节点连接失败")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.red)
                } else if isRefreshing {
                    Text("正在同步区块…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .help(tooltipText(at: context.date))
        }
    }

    private func freshnessLevel(at now: Date) -> FreshnessLevel {
        if hasError { return .critical }
        guard let snap = snapshot else { return .fresh }
        return snap.freshnessLevel(at: now, hasError: false)
    }

    private func dotColor(for level: FreshnessLevel) -> Color {
        switch level {
        case .fresh: return .green
        case .warning: return .yellow
        case .critical: return .red
        }
    }

    private func tooltipText(at now: Date) -> String {
        guard let snap = snapshot else { return "等待节点返回最新区块" }
        let blockDate = Date(timeIntervalSince1970: snap.blockTimestamp)
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let blockAge = snap.blockAgeSeconds(at: now)
        let fetchAge = snap.fetchAgeSeconds(at: now)
        let mc = snap.usedMulticall3 ? "Multicall3" : "批量 eth_call"
        if snap.chainHeads.count > 1 {
            let headDetails = snap.chainHeads.map { h in
                let d = Date(timeIntervalSince1970: h.blockTimestamp)
                let age = max(0, Int(now.timeIntervalSince1970 - h.blockTimestamp))
                return "• \(h.label) (Chain \(h.chainID)): #\(h.blockNumber) (\(f.string(from: d)), \(NumberFormatterUtil.formatRelativeAge(age))) · \(h.usedRPCLabel) · \(h.latencyMs)ms"
            }.joined(separator: "\n")
            return "多链实时区块（\(snap.chainHeads.count) 条链）：\n\(headDetails)\n上次请求：\(NumberFormatterUtil.formatRelativeAge(fetchAge)) · \(mc) · 总耗时 \(snap.latencyMs)ms\n状态灯：绿 ≤20s · 黄 20–60s · 红 >60s"
        }
        return "最新区块 #\(snap.blockNumber)（出块于 \(f.string(from: blockDate))，\(NumberFormatterUtil.formatRelativeAge(blockAge))）\n胜出节点：\(snap.usedRPCLabel)（\(snap.usedRPCURL)）\n上次请求：\(NumberFormatterUtil.formatRelativeAge(fetchAge)) · \(mc) · \(snap.latencyMs)ms\n状态灯：绿 ≤20s · 黄 20–60s · 红 >60s"
    }
}

/// Clean macOS-native linear price range indicator
struct PositionRangeTrack: View {
    let position: AeroPositionDetail

    private var clampedPrice: Double {
        min(position.rangeMaxPrice, max(position.rangeMinPrice, position.currentPrice))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if position.rangeMaxPrice > position.rangeMinPrice {
                Gauge(value: clampedPrice, in: position.rangeMinPrice...position.rangeMaxPrice) {
                    EmptyView()
                }
                .gaugeStyle(.accessoryLinearCapacity)
                .tint(position.inRange ? Color.accentColor : Color.orange)
            }

            HStack {
                Text(formatPrice(position.rangeMinPrice))
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer()
                Text("现价 \(formatPrice(position.currentPrice)) \(position.priceUnitLabel)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatPrice(position.rangeMaxPrice))
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func formatPrice(_ p: Double) -> String {
        if p >= 100 {
            return String(format: "%.0f", p)
        } else if p >= 1 {
            return String(format: "%.2f", p)
        } else {
            return String(format: "%.4f", p)
        }
    }
}

struct PopoverView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var viewModel: PopoverViewModel
    let onOpenMainWindow: (_ initialTab: MainWindowTab) -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. Clean 2-line Header (Title never collides with block info!)
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    monitorTitleControl
                    FreshnessStatusLine(
                        snapshot: controller.state.latestSnapshot,
                        hasError: controller.state.errorMessage != nil,
                        isRefreshing: controller.isRefreshing,
                        showTransportMeta: false
                    )
                }

                Spacer(minLength: 8)

                Button {
                    controller.refreshNow(mode: .full, forceDiscovery: true)
                } label: {
                    Group {
                        if controller.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                        }
                    }
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(controller.isRefreshing)
                .help("立即完整刷新")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()

            // Optional error banner
            if let err = controller.state.errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.system(size: 12))
                        .padding(.top, 1)
                    Text(err)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()
            }

            // 2. Main Content (auto-sized to natural height, zero scrollbar)
            if let snap = controller.state.latestSnapshot {
                VStack(alignment: .leading, spacing: 0) {
                    // Primary Emission Block (clean hierarchy, generous breathing room)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(snap.heroTitle)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if controller.activeMonitor.statusBarDisplay.showAddressInPopover {
                                Text(NumberFormatterUtil.shortAddress(controller.activeMonitor.accountAddress))
                                    .font(.system(size: 11).monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(snap.heroPrimaryValue)
                                .font(.system(size: 26, weight: .semibold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.78)
                            Spacer(minLength: 4)
                            if let sec = snap.heroSecondaryValue {
                                Text(sec)
                                    .font(.system(size: 15, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let rate = snap.dailyRateText {
                            HStack(spacing: 6) {
                                Text(rate)
                                if let apr = snap.estimatedAPRPercent {
                                    Text("·")
                                        .foregroundStyle(.quaternary)
                                    Text(String(format: "APR %.1f%%", apr))
                                }
                            }
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)

                    // Position Block
                    if !snap.aeroPositions.isEmpty {
                        Divider().padding(.horizontal, 16)

                        VStack(alignment: .leading, spacing: 12) {
                            let isMultiChain = snap.chainHeads.count > 1
                            ForEach(snap.aeroPositions) { pos in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 6) {
                                        if isMultiChain && !pos.chainLabel.isEmpty {
                                            Text(pos.chainLabel)
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                        .fill(Color.accentColor.opacity(0.14))
                                                )
                                        }
                                        Text("\(pos.token0Symbol) / \(pos.token1Symbol)")
                                            .font(.system(size: 13, weight: .medium))
                                        if controller.activeMonitor.statusBarDisplay.showPositionID {
                                            Text("#\(pos.tokenID)")
                                                .font(.system(size: 11.5).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        HStack(spacing: 4) {
                                            Circle()
                                                .fill(pos.inRange ? Color.green : Color.orange)
                                                .frame(width: 6, height: 6)
                                            Text(pos.inRange ? "区间内" : "超出区间")
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(pos.inRange ? Color.secondary : Color.orange)
                                        }
                                    }

                                    PositionRangeTrack(position: pos)

                                    if snap.aeroPositions.count > 1 {
                                        HStack(spacing: 8) {
                                            if let liq = pos.liquidityUSD {
                                                Text("流动性 \(NumberFormatterUtil.formatUSD(liq))")
                                            }
                                            Spacer()
                                            let sym = snap.rawPrimarySymbol ?? "AERO"
                                            Text("待领 \(NumberFormatterUtil.formatToken(pos.earnedReward)) \(sym)")
                                                .fontWeight(.medium)
                                        }
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }

                    // Compact Key-Value Summary Table
                    if !snap.metrics.isEmpty || !snap.aeroPositions.isEmpty {
                        Divider().padding(.horizontal, 16)

                        VStack(spacing: 7) {
                            let showAddr = controller.activeMonitor.statusBarDisplay.showAddressInPopover
                            ForEach(snap.metrics.filter { $0.label != "实时估算 APR" && (showAddr || $0.label != "查询地址") }) { m in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(m.label)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(m.value)
                                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                                }
                            }

                            if let pos = snap.aeroPositions.first, snap.aeroPositions.count == 1 {
                                HStack(alignment: .firstTextBaseline) {
                                    Text("仓位组成")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(NumberFormatterUtil.formatToken(pos.amount0, maxDecimals: 1)) \(pos.token0Symbol) + \(NumberFormatterUtil.formatToken(pos.amount1, maxDecimals: 3)) \(pos.token1Symbol)")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    }

                    if let note = snap.note {
                        Divider().padding(.horizontal, 16)
                        Text(note)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取链上数据…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            }

            Divider()

            // 3. Clean Native Footer Action Strip
            HStack(spacing: 8) {
                Button("打开主界面") {
                    onOpenMainWindow(.dashboard)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if let revertURL = controller.activeMonitor.revertFinanceURL {
                    Button("Revert") {
                        NSWorkspace.shared.open(revertURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button(viewModel.copiedFeedback ? "已复制" : "复制") {
                    controller.copySummaryToClipboard()
                    viewModel.triggerCopied()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("完全退出") {
                    onQuit()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
                .help("完全退出 ChainBar 应用")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 332)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var monitorTitleControl: some View {
        if controller.config.monitors.count > 1 {
            Menu {
                ForEach(controller.config.monitors) { item in
                    Button {
                        controller.selectActiveMonitor(item.id)
                    } label: {
                        HStack {
                            Text(item.name)
                            if item.id == controller.activeMonitor.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(controller.activeMonitor.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } else {
            Text(controller.activeMonitor.name)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
        }
    }
}
