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
                .tint(position.inRange ? Color.accentColor : Color.purple)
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

/// Per-chain 3-tier (慢/中/快) Claim Rewards Gas Estimator card with live relative update age.
struct ClaimGasSectionView: View {
    @ObservedObject var controller: AppController
    let compact: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: compact ? 8 : 10) {
                HStack(spacing: 6) {
                    Image(systemName: "fuelpump.fill")
                        .font(.system(size: compact ? 10.5 : 11.5))
                        .foregroundStyle(.secondary)
                    Text("Claim Gas 估算")
                        .font(.system(size: compact ? 11.5 : 13, weight: .semibold))
                        .foregroundStyle(compact ? .secondary : .primary)

                    Spacer()

                    if let report = controller.claimGasReport {
                        let age = report.updateAgeSeconds(at: context.date)
                        Text("\(NumberFormatterUtil.formatRelativeAge(age))更新")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    } else if controller.isRefreshingGas {
                        Text("估算中…")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }

                    Button {
                        controller.refreshGasNow(force: true)
                    } label: {
                        Group {
                            if controller.isRefreshingGas {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isRefreshingGas)
                    .help(refreshTooltip)
                }

                if let report = controller.claimGasReport, !report.chains.isEmpty {
                    VStack(alignment: .leading, spacing: compact ? 7 : 10) {
                        ForEach(report.chains) { chain in
                            chainGasRow(chain, now: context.date)
                        }
                    }
                } else if controller.isRefreshingGas {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在通过各链节点估算 Claim Gas（慢 / 中 / 快）…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                } else {
                    HStack {
                        Text("暂无 Gas 估算数据")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Button("立即估算") {
                            controller.refreshGasNow(force: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
        }
    }

    private var refreshTooltip: String {
        let interval = controller.activeMonitor.gasRefreshIntervalSeconds
        if interval <= 0 {
            return "立即刷新各链 Claim Gas（当前为仅手动刷新）"
        } else if interval < 60 {
            return "立即刷新各链 Claim Gas（每 \(interval) 秒自动更新）"
        } else {
            return "立即刷新各链 Claim Gas（每 \(interval / 60) 分钟自动更新）"
        }
    }

    @ViewBuilder
    private func chainGasRow(_ chain: ChainClaimGas, now: Date) -> some View {
        if let err = chain.error {
            HStack(spacing: 6) {
                chainBadge(chain.chainLabel)
                Text("估算失败：\(err)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(err)
        } else {
            VStack(alignment: .leading, spacing: compact ? 4 : 6) {
                HStack(spacing: 6) {
                    chainBadge(chain.chainLabel)

                    let prefix = chain.isEstimatedFallback ? "估算 " : ""
                    let txSuffix = chain.txCount > 1 ? " · \(chain.txCount)笔" : ""
                    Text("\(prefix)\(NumberFormatterUtil.formatGasUnits(chain.gasUnits)) gas\(txSuffix)")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)

                    if !compact {
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(.quaternary)
                        Text("Base \(NumberFormatterUtil.formatGwei(chain.baseFeeGwei)) Gwei")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.tertiary)
                        if chain.l1DataFeeEth > 0 {
                            Text("· 含 L1 数据费")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Spacer()

                    if !compact {
                        let age = chain.updateAgeSeconds(at: now)
                        Text("\(NumberFormatterUtil.formatRelativeAge(age)) · \(chain.usedRPCLabel)")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                HStack(spacing: compact ? 5 : 8) {
                    tierPill(tier: chain.slow, accent: .green, nativeSymbol: chain.nativeSymbol)
                    tierPill(tier: chain.standard, accent: .blue, nativeSymbol: chain.nativeSymbol)
                    tierPill(tier: chain.fast, accent: .orange, nativeSymbol: chain.nativeSymbol)
                }
            }
            .help(chainTooltip(chain, at: now))
        }
    }

    private func chainBadge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
            )
    }

    private func tierPill(tier: GasTierQuote, accent: Color, nativeSymbol: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Circle()
                    .fill(accent)
                    .frame(width: 5, height: 5)
                Text(tier.label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                if let usd = tier.usdCost {
                    Text(NumberFormatterUtil.formatGasUSD(usd))
                        .font(.system(size: compact ? 11.5 : 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text(String(format: "%.5f", tier.ethCost))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 3) {
                Text("\(NumberFormatterUtil.formatGwei(tier.totalFeeGwei)) Gwei")
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if !compact {
                    Spacer(minLength: 2)
                    let ethStr = tier.ethCost >= 0.0001
                        ? String(format: "%.5f", tier.ethCost)
                        : String(format: "%.6f", tier.ethCost)
                    Text("\(ethStr) \(nativeSymbol)")
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, compact ? 6 : 9)
        .padding(.vertical, compact ? 5 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func chainTooltip(_ c: ChainClaimGas, at now: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let age = c.updateAgeSeconds(at: now)
        let mode = c.isEstimatedFallback ? "默认估算（无锁定仓位或 estimateGas 回退）" : "链上 eth_estimateGas 实测"
        var lines: [String] = [
            "[\(c.chainLabel)] Claim Rewards Gas 估算（Chain \(c.chainID) · #\(c.blockNumber)）",
            "消耗：\(c.gasUnits) gas（\(c.txCount) 笔交易 · \(mode)）",
            "BaseFee：\(NumberFormatterUtil.formatGwei(c.baseFeeGwei)) Gwei" + (c.nativePriceUSD.map { String(format: " · %@ 链上价 $%.2f", c.nativeSymbol, $0) } ?? "")
        ]
        if c.l1DataFeeEth > 0 {
            let l1Usd = c.nativePriceUSD.map { " (\((NumberFormatterUtil.formatGasUSD(c.l1DataFeeEth * $0))))" } ?? ""
            lines.append(String(format: "L1 数据费：%.7f %@%@", c.l1DataFeeEth, c.nativeSymbol, l1Usd))
        }
        for t in [c.slow, c.standard, c.fast] {
            let usd = t.usdCost.map { NumberFormatterUtil.formatGasUSD($0) } ?? "-"
            lines.append("• \(t.label)：\(usd)（\(NumberFormatterUtil.formatGwei(t.totalFeeGwei)) Gwei · \(String(format: "%.6f", t.ethCost)) \(c.nativeSymbol)）")
        }
        lines.append("更新时间：\(f.string(from: c.updatedAt))（\(NumberFormatterUtil.formatRelativeAge(age))）· 节点 \(c.usedRPCLabel)")
        return lines.joined(separator: "\n")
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
                                                .fill(pos.inRange ? Color.green : Color.purple)
                                                .frame(width: 6, height: 6)
                                            Text(pos.inRange ? "区间内" : "超出区间")
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(pos.inRange ? Color.secondary : Color.purple)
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

                    // Per-Chain 3-Tier Claim Gas Estimator (Issue #2)
                    if controller.activeMonitor.statusBarDisplay.showClaimGasInPopover {
                        Divider().padding(.horizontal, 16)
                        ClaimGasSectionView(controller: controller, compact: true)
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
