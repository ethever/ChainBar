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

        if args.contains("--test-gas") {
            runGasProbeCLI()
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

        // Verify status bar widget foreground-color alerts (Issue #10 + Issue #12: entire text colored by state; icon is purely cosmetic)
        var alertOpt = StatusBarDisplayOptions()
        alertOpt.iconStyle = .catFill
        alertOpt.iconMode = .hidden
        assert(alertOpt.showOutOfRangeWarning == true, "showOutOfRangeWarning should default true")
        assert(alertOpt.resolvedAlert(freshness: .critical, outOfRange: true) == .critical, "Critical should take top priority")
        assert(alertOpt.resolvedAlert(freshness: .warning, outOfRange: true) == .latency, "Latency should resolve to yellow text")
        assert(alertOpt.resolvedAlert(freshness: .fresh, outOfRange: true) == .outOfRange, "Out-of-range should resolve to purple text")
        assert(StatusBarAlertKind.critical.colorLabel != StatusBarAlertKind.latency.colorLabel && StatusBarAlertKind.latency.colorLabel != StatusBarAlertKind.outOfRange.colorLabel, "All alert states must have distinct colors")
        let legacyWarnMode = try! JSONDecoder().decode(StatusBarIconMode.self, from: #""warnings_only""#.data(using: .utf8)!)
        assert(legacyWarnMode == .hidden, "Legacy warnings_only iconMode must migrate cleanly to .hidden")
        MainActor.assumeIsolated {
            // Hidden icon mode must NEVER pop up any icon even during alerts
            assert(StatusBarRenderer.resolvedSymbolName(kind: .aeroRewards, display: alertOpt) == nil, "Hidden iconMode must never display an icon")
            // Alert colors apply to the entire widget text even when icon is hidden
            assert(StatusBarRenderer.resolvedAlertTintColor(display: alertOpt, freshness: .fresh, outOfRange: false) == nil, "Normal state must use default system text color")
            assert(StatusBarRenderer.resolvedAlertTintColor(display: alertOpt, freshness: .critical, outOfRange: true) == .systemRed, "Critical state must color text red")
            assert(StatusBarRenderer.resolvedAlertTintColor(display: alertOpt, freshness: .warning, outOfRange: true) == StatusBarRenderer.latencyTintColor, "Latency state must color text yellow")
            assert(StatusBarRenderer.resolvedAlertTintColor(display: alertOpt, freshness: .fresh, outOfRange: true) == .systemPurple, "Out-of-range state must color text purple")
            let coloredTitle = StatusBarRenderer.singleLineAttributedTitle(text: "23.05", hasLeadingIcon: false, display: alertOpt, foregroundColor: .systemPurple)
            assert((coloredTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == .systemPurple, "Single-line title must apply state foregroundColor")
            var withCosmeticIcon = alertOpt
            withCosmeticIcon.iconMode = .always
            assert(StatusBarRenderer.resolvedSymbolName(kind: .aeroRewards, display: withCosmeticIcon) == "cat.fill", "Always iconMode must render purely cosmetic chosen icon")
        }
        alertOpt.showOutOfRangeWarning = false
        assert(alertOpt.resolvedAlert(freshness: .fresh, outOfRange: true) == nil, "Disabled showOutOfRangeWarning must suppress out-of-range color")
        assert(alertOpt.resolvedAlert(freshness: .warning, outOfRange: true) == .latency, "Disabled showOutOfRangeWarning must NOT suppress RPC latency color")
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
        assert(migrated.gasRefreshIntervalSeconds == 120 && migrated.statusBarDisplay.showClaimGasInPopover == true, "Default Claim Gas config mismatch")

        // Verify safe poolType switching auto-fills valid contracts & tokens (prevents silent nil USD)
        let switchedQuoter = OnChainPricePoolConfig.ethereumUniswapV4xAeroUSDC().switchingPoolType(to: .slipstreamQuoter, isBaseChain: false)
        assert(switchedQuoter.poolType == .slipstreamQuoter && EVMAddressValidator.isValid(switchedQuoter.tokenInAddress) && EVMAddressValidator.isValid(switchedQuoter.tokenOutAddress) && switchedQuoter.useIndependentRPC, "switchingPoolType(.slipstreamQuoter) failed")

        // Verify freshness aging across sleep/offline durations & loopback URL detection (v0.4.3)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        let agingSnap = MonitorSnapshot(
            monitorID: UUID(),
            fetchedAt: baseDate,
            blockNumber: 26_000_000,
            blockTimestamp: baseDate.timeIntervalSince1970 - 5,
            chainID: 1,
            usedMulticall3: true,
            usedRPCURL: "https://ethereum-rpc.publicnode.com",
            usedRPCLabel: "PublicNode",
            latencyMs: 50,
            rawPrimaryAmount: 10.0,
            rawPrimarySymbol: "AERO",
            rawUSDValue: 4.0,
            rawDailyAmount: nil,
            statusBarText: "10.00",
            statusBarBadgeWarning: false,
            heroTitle: "AERO",
            heroPrimaryValue: "10.00 AERO",
            heroSecondaryValue: "$4.00",
            dailyRateText: nil,
            estimatedAPRPercent: nil,
            priceSourceSummary: nil,
            metrics: [],
            aeroPositions: [],
            note: nil
        )
        assert(agingSnap.freshnessLevel(at: baseDate.addingTimeInterval(5), hasError: false) == .fresh, "10s old block should be fresh")
        assert(agingSnap.freshnessLevel(at: baseDate.addingTimeInterval(25), hasError: false) == .warning, "30s old block should be warning (yellow)")
        assert(agingSnap.freshnessLevel(at: baseDate.addingTimeInterval(65), hasError: false) == .critical, "70s old block should be critical (red)")
        assert(agingSnap.freshnessLevel(at: baseDate.addingTimeInterval(28_800), hasError: false) == .critical, "8h post-sleep block must be critical (red)")
        // Verify exact one-shot freshness deadline scheduling (0 idle wakeups when healthy or critical)
        let dFresh = agingSnap.nextFreshnessTransitionDelay(at: baseDate.addingTimeInterval(5)) ?? -1
        assert(abs(dFresh - 11.1) < 0.05, "Expected 11.1s until 21.1s warning threshold, got \(dFresh)")
        let dWarn = agingSnap.nextFreshnessTransitionDelay(at: baseDate.addingTimeInterval(25)) ?? -1
        assert(abs(dWarn - 30.1) < 0.05, "Expected 30.1s until 60.1s critical threshold, got \(dWarn)")
        assert(agingSnap.nextFreshnessTransitionDelay(at: baseDate.addingTimeInterval(65)) == nil, "Critical state must schedule zero timers")
        MainActor.assumeIsolated {
            assert(AppController.isLoopbackURL("http://127.0.0.1:8545") && AppController.isLoopbackURL("http://localhost:8545"), "Loopback URL check failed")
            assert(!AppController.isLoopbackURL("https://ethereum-rpc.publicnode.com") && !AppController.isLoopbackURL("http://10.0.0.2:8545"), "Non-loopback URL misclassified")
        }

        print("SELF_TEST_OK: \(rustResult) | Swift UI/Config/Alerts/Gas/Wake/Formatters verified")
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

    private static func runGasProbeCLI() {
        let sem = DispatchSemaphore(value: 0)
        Task {
            let cfg = ConfigStore.load()
            var item = cfg.activeMonitor
            // Also include a Base source if user currently has only ETH configured, to exercise multi-chain gas estimation
            if item.kind == .aeroRewards && !item.aeroOptions.extraSources.contains(where: { $0.enabled && $0.networkPreset == .baseMainnet }) {
                var baseSrc = AeroChainSource.presetBaseAerodrome(accountAddress: item.accountAddress)
                baseSrc.label = "Base"
                item.aeroOptions.extraSources.append(baseSrc)
            }
            let t0 = Date()
            do {
                let report = try await RustCoreBridge.estimateClaimGas(config: item)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                print("=== Per-Chain 3-Tier Claim Gas Probe (Rust+Alloy · \(ms)ms · \(report.chains.count) chains) ===")
                for c in report.chains {
                    if let err = c.error {
                        print("  [\(c.chainLabel)] ERROR: \(err)")
                        continue
                    }
                    let srcTag = c.isEstimatedFallback ? "估算" : "实测"
                    let ethPx = c.nativePriceUSD.map { String(format: "$%.2f", $0) } ?? "N/A"
                    let l1Tag = c.l1DataFeeEth > 0 ? String(format: " · L1=%.8f %@", c.l1DataFeeEth, c.nativeSymbol) : ""
                    print("  [\(c.chainLabel)] Chain \(c.chainID) · #\(c.blockNumber) · \(c.usedRPCLabel) · \(srcTag) \(c.gasUnits) gas (\(c.txCount) tx) · baseFee=\(NumberFormatterUtil.formatGwei(c.baseFeeGwei)) Gwei · \(c.nativeSymbol)=\(ethPx)\(l1Tag)")
                    for t in [c.slow, c.standard, c.fast] {
                        let usd = t.usdCost.map { NumberFormatterUtil.formatGasUSD($0) } ?? "N/A"
                        print("     \(t.label): \(usd) (\(NumberFormatterUtil.formatGwei(t.totalFeeGwei)) Gwei · \(String(format: "%.6f", t.ethCost)) \(c.nativeSymbol))")
                    }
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
        if let alert {
            button.toolTip = "\(controller.activeMonitor.name) · \(alert.tooltipHint)"
        } else {
            button.toolTip = controller.activeMonitor.name
        }

        let alertColor = StatusBarRenderer.resolvedAlertTintColor(
            display: display,
            freshness: freshness,
            outOfRange: rangeWarning
        )
        let resolvedIcon = StatusBarRenderer.resolveIcon(
            kind: controller.activeMonitor.kind,
            display: display,
            alertTintColor: alertColor,
            forDarkPreview: false
        )

        // 2-row stacked compact layout (shared StatusBarRenderer guarantees pixel-identical preview & status bar)
        if content.isStacked, let bottomLine = content.bottomLine {
            let stackedImg = StatusBarRenderer.renderStackedImage(
                topLine: content.topLine,
                bottomLine: bottomLine,
                layoutMode: content.layoutMode,
                display: display,
                leadingIcon: resolvedIcon?.image,
                alertTintColor: alertColor,
                forDarkPreview: false
            )
            button.attributedTitle = NSAttributedString()
            button.imagePosition = .imageOnly
            button.image = stackedImg
            return
        }

        // Single-line layout
        button.imagePosition = .imageLeading
        button.image = resolvedIcon?.image
        button.attributedTitle = StatusBarRenderer.singleLineAttributedTitle(
            text: content.topLine,
            hasLeadingIcon: resolvedIcon != nil,
            display: display,
            foregroundColor: alertColor
        )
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
