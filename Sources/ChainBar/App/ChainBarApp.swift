import AppKit
import SwiftUI

@main
struct ChainBarMain {
    static func main() {
        let args = CommandLine.arguments

        if args.contains("--self-test") {
            runSelfTest()
            return
        }

        if args.contains("--once") {
            runOnceCLI()
            return
        }

        if args.contains("--test-base-price") {
            runBasePriceProbeCLI()
            return
        }

        if args.contains("--scan-base") {
            runScanBaseCLI()
            return
        }

        if let idx = args.firstIndex(of: "--render-screenshots") {
            let outDir = (idx + 1 < args.count) ? args[idx + 1] : "docs/screenshots"
            MainActor.assumeIsolated {
                ScreenshotRenderer.renderAll(to: outDir)
            }
            return
        }

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AppDelegate()
            app.delegate = delegate
            app.run()
        }
    }

    // MARK: - Built-in Self Test (Rust + Alloy Core + SwiftUI Config / Formatter / Alert Math)

    private static func runSelfTest() {
        let rustResult: String
        do {
            rustResult = try RustCoreBridge.runCoreSelfTest()
        } catch {
            fputs("FAIL: Rust + Alloy core self-test failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        // Verify EVM address validation helper
        assert(EVMAddressValidator.isValid(MonitorItemConfig.canonicalMulticall3), "Valid canonical Multicall3 address rejected")
        assert(!EVMAddressValidator.isValid("0x1234"), "Short invalid address accepted")

        // Verify backward-compatible JSON decode for OnChainPricePoolConfig & AeroTemplateOptions
        let legacyPoolJSON = #"{"poolType":"uniswap_v4","label":"V4","poolOrStateViewAddress":"0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227","v4PoolID":"0x09289be6aecf0391b22d9b1af27db7b29996cb27f7a296c0d01b2fdb148b58a0","quoteSymbol":"USDC","baseIsToken0":true,"baseDecimals":18,"quoteDecimals":6}"#.data(using: .utf8)!
        let decodedPool = try! JSONDecoder().decode(OnChainPricePoolConfig.self, from: legacyPoolJSON)
        assert(!decodedPool.useIndependentRPC && decodedPool.quoteInputMode == .fixedAmount && decodedPool.quoteInputAmount == 1.0, "Legacy OnChainPricePoolConfig decode failed")

        let legacyAeroJSON = #"{"networkPreset":"ethereum","clFactoryAddress":"0xF4Fd2E6c5B60c5b365cd1B96DD6245E6D60414c2","positionManagerAddress":"0x4857DB576eE0e45F10525eC59527BfD10beeC60b","rewardSymbol":"AERO","specificGaugeAddress":"","pricePool":{"poolType":"uniswap_v4","label":"V4","poolOrStateViewAddress":"0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227","v4PoolID":"0x09289be6aecf0391b22d9b1af27db7b29996cb27f7a296c0d01b2fdb148b58a0","quoteSymbol":"USDC","baseIsToken0":true,"baseDecimals":18,"quoteDecimals":6}}"#.data(using: .utf8)!
        let decodedAero = try! JSONDecoder().decode(AeroTemplateOptions.self, from: legacyAeroJSON)
        assert(decodedAero.primarySelectedTokenIDs.isEmpty && decodedAero.extraSources.isEmpty, "Legacy AeroTemplateOptions decode failed")

        // Verify Base Aero unified contracts & automatic v0.1.5 -> v0.1.6 Base migration + PinnedAeroPosition zero-scan state
        assert(AeroNetworkPreset.baseMainnet.defaultCLFactory == AeroNetworkPreset.baseAeroCLFactory, "Base Aero CLFactory mismatch")
        assert(AeroNetworkPreset.baseMainnet.defaultPositionManager == AeroNetworkPreset.baseAeroPositionManager, "Base Aero PM mismatch")
        let v015BaseSourceJSON = #"{"networkPreset":"base","clFactoryAddress":"0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A","positionManagerAddress":"0x827922686190790b37229fd06084350E74485b72"}"#.data(using: .utf8)!
        let migratedBaseSrc = try! JSONDecoder().decode(AeroChainSource.self, from: v015BaseSourceJSON)
        assert(migratedBaseSrc.clFactoryAddress == AeroNetworkPreset.baseAeroCLFactory && migratedBaseSrc.positionManagerAddress == AeroNetworkPreset.baseAeroPositionManager, "v0.1.5 Base source migration failed")
        assert(!migratedBaseSrc.hasCompletedPositionScan && migratedBaseSrc.pinnedPositions.isEmpty, "Legacy unpinned source must trigger one-time auto-pin")
        let freshBaseSrc = AeroChainSource.presetBaseAerodrome()
        assert(freshBaseSrc.hasCompletedPositionScan && freshBaseSrc.pinnedPositions.isEmpty, "Newly added Base source must NOT scan factory at runtime until user clicks Scan")
        let pin = PinnedAeroPosition(tokenID: "10240", poolAddress: "0xd661623947EF2Ead12D577b47021C167d163B0c5", gaugeAddress: "0x9De929252c9017FE8A4Cd5986475a658aD87Ce33", token0Symbol: "USDC", token1Symbol: "WETH", decimals0: 6, decimals1: 18, tickSpacing: 50, usesArrayEarned: true)
        let pinRoundTrip = try! JSONDecoder().decode(PinnedAeroPosition.self, from: try! JSONEncoder().encode(pin))
        assert(pinRoundTrip == pin, "PinnedAeroPosition Codable round-trip failed")

        // Verify StatusBarDisplayOptions mix-and-match combinations + cat icons (Issue #4) + top-large stacked layout (Issue #8)
        assert(StatusBarIconStyle.catFill.sfSymbol(for: .aeroRewards) == "cat.fill", "cat.fill icon style mismatch")
        assert(StatusBarIconStyle.catOutline.sfSymbol(for: .aeroRewards) == "cat", "cat icon style mismatch")
        let heroTop = StatusBarDisplayOptions.presetStackedHeroTop()
        let heroTopContent = heroTop.renderContent(amount: 27.0502, symbol: "AERO", usd: 10.82)
        assert(heroTopContent.isStacked && heroTopContent.layoutMode == .stackedValueDetail && heroTopContent.topLine == "27.05" && heroTopContent.bottomLine == "$10.82", "Hero-top stacked layout mismatch: \(heroTopContent)")
        assert(heroTop.resolvedTopFontSize() > heroTop.resolvedBottomFontSize(), "Hero-top font hierarchy mismatch")

        // Verify distinct non-conflicting alert icons & out-of-range warning toggle (Issue #10)
        var alertOpt = StatusBarDisplayOptions()
        assert(alertOpt.showOutOfRangeWarning == true, "showOutOfRangeWarning should default true")
        assert(alertOpt.resolvedAlert(freshness: .critical, outOfRange: true) == .critical, "Critical should take top priority")
        assert(alertOpt.resolvedAlert(freshness: .warning, outOfRange: true) == .latency, "Latency should resolve to yellow clock")
        assert(alertOpt.resolvedAlert(freshness: .fresh, outOfRange: true) == .outOfRange, "Out-of-range should resolve to purple range badge")
        assert(StatusBarAlertKind.latency.sfSymbolName != StatusBarAlertKind.outOfRange.sfSymbolName, "Latency and out-of-range must use distinct symbols")
        alertOpt.showOutOfRangeWarning = false
        assert(alertOpt.resolvedAlert(freshness: .fresh, outOfRange: true) == nil, "Disabled showOutOfRangeWarning must suppress out-of-range alert")
        assert(alertOpt.resolvedAlert(freshness: .warning, outOfRange: true) == .latency, "Disabled showOutOfRangeWarning must NOT suppress RPC latency alert")
        var optPure4 = StatusBarDisplayOptions.presetPureNumber()
        optPure4.tokenDecimals = 4
        assert(optPure4.format(amount: 22.46521, symbol: "AERO", usd: 8.21) == "22.4652", "Pure 4-decimal failed")

        var optMix = StatusBarDisplayOptions()
        optMix.iconMode = .hidden
        optMix.showTokenSymbol = false
        optMix.tokenDecimals = 1
        optMix.usdDecimals = 0
        optMix.valueOrder = .usdFirst
        optMix.separator = .parentheses
        assert(optMix.format(amount: 22.465, symbol: "AERO", usd: 8.21) == "$8 (22.5)", "Mixed format failed")
        let legacyDisplayJSON = #"{"tokenDecimals":4,"showTokenSymbol":false}"#.data(using: .utf8)!
        let decodedDisplay = try! JSONDecoder().decode(StatusBarDisplayOptions.self, from: legacyDisplayJSON)
        assert(decodedDisplay.tokenDecimals == 4 && !decodedDisplay.showTokenSymbol && !decodedDisplay.showAddressInPopover && !decodedDisplay.showPositionID && decodedDisplay.layoutMode == .singleLine && !decodedDisplay.compactFont, "Backward-compatible StatusBarDisplayOptions decode failed")

        // Verify 2-row stacked status bar layouts (Issue #1)
        let stackedDual = StatusBarDisplayOptions.presetStackedCompact()
        let dualContent = stackedDual.renderContent(amount: 27.0502, symbol: "AERO", usd: 9.6)
        assert(dualContent.isStacked && dualContent.topLine == "27.05" && dualContent.bottomLine == "9.6", "Stacked equal layout mismatch: \(dualContent)")

        let stackedLV = StatusBarDisplayOptions.presetStackedLabelValue()
        let lvContent = stackedLV.renderContent(amount: 27.0502, symbol: "AERO", usd: 9.6)
        assert(lvContent.isStacked && lvContent.topLine == "AERO" && lvContent.bottomLine == "27.05", "Stacked label+value layout mismatch: \(lvContent)")

        // Verify RPCPoolConfig persistence round-trip & legacy rpcURL migration
        let legacyJSON = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"Legacy","kind":"aero_rewards","rpcURL":"http://127.0.0.1:8545","accountAddress":"0x1234567890abcdef1234567890abcdef12345678"}
        """.data(using: .utf8)!
        let migrated = try! JSONDecoder().decode(MonitorItemConfig.self, from: legacyJSON)
        assert(migrated.rpcPool.enabledEndpoints.count == 1 && migrated.rpcPool.enabledEndpoints[0].url == "http://127.0.0.1:8545", "Legacy rpcURL migration failed")
        assert(migrated.rpcPool.requireMonotonicBlock == true && migrated.rpcPool.routingMode == .fastestKOfN, "Default RPC pool settings mismatch")

        print("SELF_TEST_OK: \(rustResult) | Swift UI/Config/Alerts/Formatters verified")
    }

    // MARK: - Headless One-Shot Verification CLI (Full + Lightweight Multicall3 comparison)

    private static func runOnceCLI() {
        let sem = DispatchSemaphore(value: 0)

        Task {
            let cfg = ConfigStore.load()
            let item = cfg.activeMonitor
            do {
                // 1. First fetch (local block = 0 => requires block > 0)
                let fullSnap = try await RustCoreBridge.fetchSnapshot(
                    config: item,
                    mode: .full,
                    lastSnapshot: nil
                )
                // 2. Verify strict '>' guard against immediate same-block re-query
                let strictGuardStatus: String
                do {
                    let newer = try await RustCoreBridge.fetchSnapshot(
                        config: item,
                        mode: .lightweight,
                        lastSnapshot: fullSnap
                    )
                    strictGuardStatus = "advanced to #\(newer.blockNumber) (> #\(fullSnap.blockNumber))"
                } catch RPCPoolError.staleBlock(let got, let local) {
                    strictGuardStatus = "rejected same/older block #\(got) <= #\(local) (OK)"
                }
                // 3. Benchmark lightweight single-Multicall3 path with synthetic watermark (block - 1)
                let priorHeads = fullSnap.chainHeads.map {
                    ChainSourceHead(
                        sourceID: $0.sourceID,
                        label: $0.label,
                        chainID: $0.chainID,
                        blockNumber: $0.blockNumber > 0 ? $0.blockNumber - 1 : 0,
                        blockTimestamp: $0.blockTimestamp,
                        usedMulticall3: $0.usedMulticall3,
                        usedRPCURL: $0.usedRPCURL,
                        usedRPCLabel: $0.usedRPCLabel,
                        latencyMs: $0.latencyMs
                    )
                }
                let priorWatermark = MonitorSnapshot(
                    monitorID: fullSnap.monitorID,
                    fetchedAt: fullSnap.fetchedAt,
                    blockNumber: fullSnap.blockNumber > 0 ? fullSnap.blockNumber - 1 : 0,
                    blockTimestamp: fullSnap.blockTimestamp,
                    chainID: fullSnap.chainID,
                    usedMulticall3: fullSnap.usedMulticall3,
                    usedRPCURL: fullSnap.usedRPCURL,
                    usedRPCLabel: fullSnap.usedRPCLabel,
                    latencyMs: fullSnap.latencyMs,
                    rawPrimaryAmount: fullSnap.rawPrimaryAmount,
                    rawPrimarySymbol: fullSnap.rawPrimarySymbol,
                    rawUSDValue: fullSnap.rawUSDValue,
                    rawDailyAmount: fullSnap.rawDailyAmount,
                    statusBarText: fullSnap.statusBarText,
                    statusBarBadgeWarning: fullSnap.statusBarBadgeWarning,
                    hasPartialSyncWarning: fullSnap.hasPartialSyncWarning,
                    heroTitle: fullSnap.heroTitle,
                    heroPrimaryValue: fullSnap.heroPrimaryValue,
                    heroSecondaryValue: fullSnap.heroSecondaryValue,
                    dailyRateText: fullSnap.dailyRateText,
                    estimatedAPRPercent: fullSnap.estimatedAPRPercent,
                    priceSourceSummary: fullSnap.priceSourceSummary,
                    metrics: fullSnap.metrics,
                    aeroPositions: fullSnap.aeroPositions,
                    chainHeads: priorHeads,
                    note: fullSnap.note
                )
                let lightSnap = try await RustCoreBridge.fetchSnapshot(
                    config: item,
                    mode: .lightweight,
                    lastSnapshot: priorWatermark
                )
                print("=== ChainBar --once (\(RustCoreBridge.coreVersion())) ===")
                print("Monitor:    \(item.name) (\(item.kind.rawValue))")
                print("WinnerRPC:  \(lightSnap.usedRPCLabel) (\(lightSnap.usedRPCURL)) · strategy=\(item.rpcPool.modeSummary) · strictGreater=\(item.rpcPool.requireMonotonicBlock)")
                print("Strict>:    \(strictGuardStatus)")
                print("Chain:      chainID=\(lightSnap.chainID), multicall3=\(lightSnap.usedMulticall3)")
                print("Block:      #\(lightSnap.blockNumber) (blockTime=\(Int(lightSnap.blockTimestamp)), age=\(NumberFormatterUtil.formatRelativeAge(lightSnap.blockAgeSeconds())))")
                print("Latency:    full=\(fullSnap.latencyMs)ms, lightweight=\(lightSnap.latencyMs)ms")
                print("StatusBar:  \(lightSnap.statusBarText)")
                print("Hero:       \(lightSnap.heroTitle) => \(lightSnap.heroPrimaryValue) \(lightSnap.heroSecondaryValue ?? "")")
                if let src = lightSnap.priceSourceSummary {
                    print("PricePool:  \(src)")
                }
                if let rate = fullSnap.dailyRateText {
                    print("Rate:       \(rate)")
                }
                if let apr = fullSnap.estimatedAPRPercent {
                    print(String(format: "Est APR:    %.2f%%", apr))
                }
                for m in fullSnap.metrics {
                    print("Metric:     \(m.label) = \(m.value) \(m.secondary ?? "")")
                }
                for pos in fullSnap.aeroPositions {
                    let liqStr = pos.liquidityUSD.map { NumberFormatterUtil.formatUSD($0) } ?? "N/A"
                    let chainTag = pos.chainLabel.isEmpty ? "" : "[\(pos.chainLabel)] "
                    print("Position:   \(chainTag)#\(pos.tokenID) \(pos.token0Symbol)/\(pos.token1Symbol) tickSpacing=\(pos.tickSpacing) inRange=\(pos.inRange) liq=\(liqStr) earned=\(NumberFormatterUtil.formatToken(pos.earnedReward))")
                    print("            price=\(String(format: "%.2f", pos.currentPrice)) [\(String(format: "%.2f", pos.rangeMinPrice)) .. \(String(format: "%.2f", pos.rangeMaxPrice))] \(pos.priceUnitLabel)")
                }
                fflush(stdout)
                exit(0)
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                fflush(stderr)
                exit(1)
            }
        }

        sem.wait()
    }

    private static func runBasePriceProbeCLI() {
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let res = try await RustCoreBridge.probeBasePricesLive()
                print("=== Base Cross-Chain Price Probe (Rust+Alloy · Chain \(res.chainID) · #\(res.blockNumber) · \(res.winnerLabel) · \(res.latencyMs)ms) ===")
                for entry in res.entries {
                    print(String(format: "OK: %-38s => $%.6f USDC", (entry.label as NSString).utf8String!, entry.priceUSD))
                }
                fflush(stdout)
                exit(0)
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                fflush(stderr)
                exit(1)
            }
        }
        sem.wait()
    }

    private static func runScanBaseCLI() {
        let sem = DispatchSemaphore(value: 0)
        Task {
            let cfg = ConfigStore.load()
            let addr = cfg.activeMonitor.accountAddress
            let src = AeroChainSource.presetBaseAerodrome(accountAddress: addr)
            let t0 = Date()
            do {
                let (found, gaugeCount) = try await RustCoreBridge.discoverStakedPositions(for: src)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                print("=== Base Aero Staked Scan (Rust+Alloy · \(ms)ms · scanned \(gaugeCount) gauges) ===")
                print("Found: \(found.count) staked positions")
                for p in found {
                    let liq = p.liquidityUSD.map { NumberFormatterUtil.formatUSD($0) } ?? "N/A"
                    print("  [\(p.chainLabel)] #\(p.tokenID) \(p.token0Symbol)/\(p.token1Symbol) tickSpacing=\(p.tickSpacing) inRange=\(p.inRange) liq=\(liq) earned=\(NumberFormatterUtil.formatToken(p.earnedReward))")
                }
                fflush(stdout)
                exit(0)
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                fflush(stderr)
                exit(1)
            }
        }
        sem.wait()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let controller = AppController()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var mainWindow: NSWindow?
    private var mainWindowVM: MainWindowViewModel?

    private var lastRenderedContent: StatusBarRenderedContent?
    private var lastRenderedFreshness: FreshnessLevel?
    private var lastRenderedRangeWarning: Bool?
    private var lastRenderedDisplay: StatusBarDisplayOptions?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        controller.onStatusBarUpdate = { [weak self] content, freshness, rangeWarning, display in
            self?.updateStatusButton(content: content, freshness: freshness, rangeWarning: rangeWarning, display: display)
        }
        controller.notifyStatusBar()
        controller.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(statusBarClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let bootContent = StatusBarRenderedContent(layoutMode: .singleLine, topLine: "同步中…", bottomLine: nil)
        updateStatusButton(content: bootContent, freshness: .fresh, rangeWarning: false, display: controller.activeMonitor.statusBarDisplay)
    }

    private func updateStatusButton(
        content: StatusBarRenderedContent,
        freshness: FreshnessLevel,
        rangeWarning: Bool,
        display: StatusBarDisplayOptions
    ) {
        if lastRenderedContent == content
            && lastRenderedFreshness == freshness
            && lastRenderedRangeWarning == rangeWarning
            && lastRenderedDisplay == display {
            return
        }
        lastRenderedContent = content
        lastRenderedFreshness = freshness
        lastRenderedRangeWarning = rangeWarning
        lastRenderedDisplay = display

        guard let button = statusItem?.button else { return }

        let alert = display.resolvedAlert(freshness: freshness, outOfRange: rangeWarning)
        let hasAlert = (alert != nil)
        let shouldShowIcon: Bool
        switch display.iconMode {
        case .always: shouldShowIcon = true
        case .warningsOnly: shouldShowIcon = hasAlert
        case .hidden: shouldShowIcon = false
        }

        if let alert {
            button.toolTip = "\(controller.activeMonitor.name) · \(alert.tooltipHint)"
        } else {
            button.toolTip = controller.activeMonitor.name
        }

        let resolvedIcon: (image: NSImage, isTinted: Bool)? = {
            guard shouldShowIcon else { return nil }
            let symbolName: String
            let tintColor: NSColor?
            if let alert {
                symbolName = alert.sfSymbolName
                switch alert {
                case .critical: tintColor = .systemRed
                case .latency: tintColor = .systemYellow
                case .outOfRange: tintColor = .systemPurple
                }
            } else {
                symbolName = display.iconStyle.sfSymbol(for: controller.activeMonitor.kind)
                tintColor = nil
            }

            let ptSize: CGFloat = display.compactFont ? 11.0 : 12.0
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: ptSize, weight: .medium)
            guard let baseImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ChainBar")?.withSymbolConfiguration(symbolConfig) else {
                return nil
            }
            if let tintColor {
                let tinted = baseImg.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [tintColor])) ?? baseImg
                tinted.isTemplate = false
                return (tinted, true)
            } else {
                baseImg.isTemplate = true
                return (baseImg, false)
            }
        }()

        // 2-row stacked compact layout (renders crisp template/adaptive NSImage matching native macOS menu bar)
        if content.isStacked, let bottomLine = content.bottomLine {
            let stackedImg = renderStackedStatusBarImage(
                topLine: content.topLine,
                bottomLine: bottomLine,
                layoutMode: content.layoutMode,
                display: display,
                leadingIcon: resolvedIcon?.image,
                isTintedAlert: resolvedIcon?.isTinted ?? false
            )
            button.attributedTitle = NSAttributedString()
            button.imagePosition = .imageOnly
            button.image = stackedImg
            return
        }

        // Single-line layout
        button.imagePosition = .imageLeading
        button.image = resolvedIcon?.image

        let fontSize: CGFloat = display.compactFont ? 11.5 : 12.5
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        let kern: CGFloat = display.compactFont ? -0.2 : 0.0
        let text = content.topLine
        let titleString = (resolvedIcon != nil && !text.isEmpty) ? (display.compactFont ? " \(text)" : " \(text)") : text
        button.attributedTitle = NSAttributedString(
            string: titleString,
            attributes: [.font: font, .kern: kern]
        )
    }

    private func renderStackedStatusBarImage(
        topLine: String,
        bottomLine: String,
        layoutMode: StatusBarLayoutMode,
        display: StatusBarDisplayOptions,
        leadingIcon: NSImage?,
        isTintedAlert: Bool
    ) -> NSImage {
        let topPt = CGFloat(display.resolvedTopFontSize())
        let botPt = CGFloat(display.resolvedBottomFontSize())

        let topWeight: NSFont.Weight
        let botWeight: NSFont.Weight
        let topAlpha: CGFloat
        let botAlpha: CGFloat

        switch layoutMode {
        case .stackedValueDetail:
            topWeight = topPt >= botPt ? .semibold : .medium
            botWeight = botPt > topPt ? .semibold : .regular
            topAlpha = (display.dimSecondaryLine && botPt > topPt + 0.4) ? 0.65 : 1.0
            botAlpha = (display.dimSecondaryLine && topPt >= botPt) ? 0.62 : 1.0
        case .stackedLabelValue:
            topWeight = topPt > botPt + 0.4 ? .semibold : .medium
            botWeight = .bold
            topAlpha = (display.dimSecondaryLine && botPt >= topPt) ? 0.68 : 1.0
            botAlpha = (display.dimSecondaryLine && topPt > botPt + 0.4) ? 0.62 : 1.0
        default: // .stackedEqual
            if topPt > botPt + 0.4 {
                topWeight = .semibold
                botWeight = .regular
                topAlpha = 1.0
                botAlpha = display.dimSecondaryLine ? 0.62 : 1.0
            } else if botPt > topPt + 0.4 {
                topWeight = .regular
                botWeight = .semibold
                topAlpha = display.dimSecondaryLine ? 0.68 : 1.0
                botAlpha = 1.0
            } else {
                topWeight = .medium
                botWeight = .medium
                topAlpha = 1.0
                botAlpha = 1.0
            }
        }

        let topFont = NSFont.monospacedDigitSystemFont(ofSize: topPt, weight: topWeight)
        let botFont = NSFont.monospacedDigitSystemFont(ofSize: botPt, weight: botWeight)

        let totalH: CGFloat = 22.0
        // Exact cap-height & descender centering so any custom top/bottom font pair (6.5–13.5pt)
        // stays vertically centered inside the 22pt macOS menu bar with zero clipping or overlap.
        let topCap = max(4.5, topFont.capHeight)
        let botCap = max(4.5, botFont.capHeight)
        let gap = max(1.2, min(2.3, (totalH - topCap - botCap) * 0.26))
        let visualStackH = topCap + gap + botCap
        let botBaselineY = max(2.2, (totalH - visualStackH) / 2.0)
        let topBaselineY = botBaselineY + botCap + gap
        let botY = botBaselineY + botFont.descender
        let topY = topBaselineY + topFont.descender

        let kern: CGFloat = display.compactFont ? -0.25 : -0.1
        let topMeasure = NSAttributedString(string: topLine, attributes: [.font: topFont, .kern: kern]).size()
        let botMeasure = NSAttributedString(string: bottomLine, attributes: [.font: botFont, .kern: kern]).size()

        let textBlockW = ceil(max(topMeasure.width, botMeasure.width))
        let iconW: CGFloat = (leadingIcon != nil) ? 13.0 : 0.0
        let iconGap: CGFloat = (leadingIcon != nil) ? 3.5 : 0.0
        let padH: CGFloat = 1.0
        let totalW = max(12.0, padH + iconW + iconGap + textBlockW + padH)

        let alignment = display.stackedAlignment
        let drawIcon: NSImage? = {
            guard let leadingIcon else { return nil }
            if isTintedAlert { return leadingIcon }
            let blackSymbol = leadingIcon.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.black])) ?? leadingIcon
            blackSymbol.isTemplate = false
            return blackSymbol
        }()

        let img = NSImage(size: NSSize(width: totalW, height: totalH), flipped: false) { _ in
            let baseColor: NSColor = isTintedAlert ? .labelColor : .black

            if let icon = drawIcon {
                let iconSz = icon.size
                let drawH = min(13.0, iconSz.height > 0 ? iconSz.height : 12.0)
                let drawW = iconSz.height > 0 ? (iconSz.width / iconSz.height) * drawH : 12.0
                let iconRect = NSRect(
                    x: padH + (iconW - drawW) / 2.0,
                    y: (totalH - drawH) / 2.0,
                    width: drawW,
                    height: drawH
                )
                icon.draw(in: iconRect)
            }

            let textOriginX = padH + iconW + iconGap
            func alignedX(for width: CGFloat) -> CGFloat {
                switch alignment {
                case .leading: return textOriginX
                case .center: return textOriginX + (textBlockW - width) / 2.0
                case .trailing: return textOriginX + (textBlockW - width)
                }
            }

            let topAttrs: [NSAttributedString.Key: Any] = [
                .font: topFont,
                .foregroundColor: baseColor.withAlphaComponent(topAlpha),
                .kern: kern
            ]
            let botAttrs: [NSAttributedString.Key: Any] = [
                .font: botFont,
                .foregroundColor: baseColor.withAlphaComponent(botAlpha),
                .kern: kern
            ]

            NSAttributedString(string: topLine, attributes: topAttrs)
                .draw(at: NSPoint(x: alignedX(for: topMeasure.width), y: topY))
            NSAttributedString(string: bottomLine, attributes: botAttrs)
                .draw(at: NSPoint(x: alignedX(for: botMeasure.width), y: botY))

            return true
        }
        img.isTemplate = !isTintedAlert
        return img
    }

    @objc private func statusBarClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu(sender)
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }

        let vm = PopoverViewModel()
        let rootView = PopoverView(
            controller: controller,
            viewModel: vm,
            onOpenMainWindow: { [weak self] tab in
                self?.popover.performClose(nil)
                self?.openMainWindow(initialTab: tab)
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        controller.surfaceDidOpen()
        // Activate accessory app so buttons inside NSPopover respond on the very first click
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        controller.surfaceDidClose()
    }

    private func showContextMenu(_ sender: NSStatusBarButton) {
        popover.performClose(nil)
        let menu = NSMenu()

        let openMainItem = NSMenuItem(title: "打开主界面", action: #selector(menuOpenMainWindow), keyEquivalent: "o")
        openMainItem.target = self
        menu.addItem(openMainItem)

        let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(menuRefresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        if controller.activeMonitor.revertFinanceURL != nil {
            let revertItem = NSMenuItem(title: "在 Revert Finance 打开", action: #selector(menuOpenRevert), keyEquivalent: "")
            revertItem.target = self
            menu.addItem(revertItem)
        }

        let copyItem = NSMenuItem(title: "复制收益摘要", action: #selector(menuCopySummary), keyEquivalent: "c")
        copyItem.target = self
        menu.addItem(copyItem)

        if controller.config.monitors.count > 1 {
            menu.addItem(.separator())
            for item in controller.config.monitors {
                let mi = NSMenuItem(title: item.name, action: #selector(menuSwitchMonitor(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = item.id
                mi.state = (item.id == controller.activeMonitor.id) ? .on : .off
                menu.addItem(mi)
            }
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "节点与模板配置…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "完全退出 ChainBar", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        sender.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuOpenMainWindow() {
        openMainWindow(initialTab: .dashboard)
    }

    @objc private func menuRefresh() {
        controller.refreshNow(mode: .full, forceDiscovery: true)
    }

    @objc private func menuOpenRevert() {
        if let url = controller.activeMonitor.revertFinanceURL {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func menuCopySummary() {
        controller.copySummaryToClipboard()
    }

    @objc private func menuSwitchMonitor(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            controller.selectActiveMonitor(id)
        }
    }

    @objc private func menuOpenSettings() {
        openMainWindow(initialTab: .settings)
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    private func openMainWindow(initialTab: MainWindowTab) {
        if let win = mainWindow, let vm = mainWindowVM {
            vm.activeTab = initialTab
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let vm = MainWindowViewModel(controller: controller, initialTab: initialTab)
        let view = MainWindowView(
            controller: controller,
            vm: vm,
            onQuit: {
                NSApp.terminate(nil)
            }
        )
        let hosting = NSHostingController(rootView: view)

        let win = NSWindow(contentViewController: hosting)
        win.title = "ChainBar"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.toolbarStyle = .unified
        win.setContentSize(NSSize(width: 820, height: 560))
        win.center()
        // Must be false under Swift ARC: setting true causes double-free crash on red close button!
        // We release the SwiftUI hosting controller & window cleanly in windowWillClose.
        win.isReleasedWhenClosed = false
        win.delegate = self

        mainWindowVM = vm
        mainWindow = win
        controller.surfaceDidOpen()

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        mainWindow?.contentViewController = nil
        mainWindow?.delegate = nil
        mainWindow = nil
        mainWindowVM = nil
        controller.surfaceDidClose()
    }
}
