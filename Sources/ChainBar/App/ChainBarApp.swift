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

    // MARK: - Built-in Self Test (Keccak-256 + Multicall3 Codec + On-Chain Pool Price Math)

    private static func runSelfTest() {
        let cases: [(String, String)] = [
            ("aggregate3((address,bool,bytes)[])", "82ad56cb"),
            ("getBlockNumber()", "42cbb15c"),
            ("getCurrentBlockTimestamp()", "0f28c97d"),
            ("getChainId()", "3408e470"),
            ("getSlot0(bytes32)", "c815641c"),
            ("allPoolsLength()", "efde4e64"),
            ("allPools(uint256)", "41d1de97"),
            ("earned(address)", "008cc262"),
            ("earned(address,uint256)", "3e491d47"),
            ("earned(address,uint256[])", "d942be03"),
            ("balanceOf(address)", "70a08231"),
            ("stakedValues(address)", "4b937763"),
            ("positions(uint256)", "99fbab88")
        ]
        for (sig, expected) in cases {
            guard let got = try? ABICodec.selectorFromSignatureOrHex(sig), got == expected else {
                fputs("FAIL: selector mismatch for \(sig), expected \(expected)\n", stderr)
                exit(1)
            }
        }

        // Verify signed int24 negative decoding
        let negTickWord = "fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff6" // -10
        assert(ABICodec.decodeInt(word: negTickWord) == -10, "Negative int24 decode failed")

        // Verify Multicall3 aggregate3 encoding has expected selector prefix
        let encodedMC3 = (try? ABICodec.encodeAggregate3([
            Multicall3Call(target: MonitorItemConfig.canonicalMulticall3, callData: "0x42cbb15c"),
            Multicall3Call(target: MonitorItemConfig.canonicalMulticall3, callData: "0x0f28c97d")
        ])) ?? ""
        assert(encodedMC3.hasPrefix("0x82ad56cb"), "Multicall3 encodeAggregate3 prefix invalid")

        // Verify Uniswap V4 xAERO/USDC sqrtPriceX96 decoding: 47904633768178556859516 -> ~$0.3656
        let sqrtHex = "0x000000000000000000000000000000000000000000000a25c39c30a15ef61b7c"
        let decodedV4Price = ABICodec.decodePricePoolUSD(hexResult: sqrtHex, pool: .ethereumUniswapV4xAeroUSDC()) ?? 0
        assert(abs(decodedV4Price - 0.36559) < 0.001, "Uniswap V4 price math failed: \(decodedV4Price)")

        // Verify StatusBarDisplayOptions mix-and-match combinations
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

        // Verify strict monotonic block filter (accept > local block; local = 0 when absent) & K-of-N wave partitioning
        let genesisHead = ChainHeadInfo(blockNumber: 0, blockTimestamp: 0, chainID: 1, usedMulticall3: true)
        let firstHead = ChainHeadInfo(blockNumber: 1, blockTimestamp: 1000, chainID: 1, usedMulticall3: true)
        let staleHead = ChainHeadInfo(blockNumber: 99, blockTimestamp: 1000, chainID: 1, usedMulticall3: true)
        let equalHead = ChainHeadInfo(blockNumber: 100, blockTimestamp: 1000, chainID: 1, usedMulticall3: true)
        let newerHead = ChainHeadInfo(blockNumber: 101, blockTimestamp: 1012, chainID: 1, usedMulticall3: true)
        let otherChainHead = ChainHeadInfo(blockNumber: 50, blockTimestamp: 1000, chainID: 8453, usedMulticall3: true)
        let otherChainZero = ChainHeadInfo(blockNumber: 0, blockTimestamp: 0, chainID: 8453, usedMulticall3: true)
        assert(!RPCPoolClient.isBlockAcceptable(genesisHead, enforceMonotonic: true, minBlock: 0, expectedChainID: nil), "Genesis block 0 should not satisfy > 0")
        assert(RPCPoolClient.isBlockAcceptable(firstHead, enforceMonotonic: true, minBlock: 0, expectedChainID: nil), "Block 1 should satisfy > 0 when local is 0")
        assert(!RPCPoolClient.isBlockAcceptable(staleHead, enforceMonotonic: true, minBlock: 100, expectedChainID: 1), "Stale block < local should be rejected")
        assert(!RPCPoolClient.isBlockAcceptable(equalHead, enforceMonotonic: true, minBlock: 100, expectedChainID: 1), "Equal block == local MUST be rejected so stuck fast RPCs cannot starve fresher nodes")
        assert(RPCPoolClient.isBlockAcceptable(newerHead, enforceMonotonic: true, minBlock: 100, expectedChainID: 1), "Strictly newer block > local should be accepted")
        assert(RPCPoolClient.isBlockAcceptable(staleHead, enforceMonotonic: false, minBlock: 100, expectedChainID: 1), "Disabled monotonic should accept stale")
        assert(RPCPoolClient.isBlockAcceptable(otherChainHead, enforceMonotonic: true, minBlock: 100, expectedChainID: 1), "Different chain resets local watermark to 0 and accepts > 0")
        assert(!RPCPoolClient.isBlockAcceptable(otherChainZero, enforceMonotonic: true, minBlock: 100, expectedChainID: 1), "Different chain block 0 should still be rejected")

        let fiveRPCs = (1...5).map { RPCEndpoint(label: "RPC-\($0)", url: "https://rpc\($0).example", enabled: true) }
        let waves = RPCPoolClient.planWaves(for: fiveRPCs, mode: .fastestKOfN, sampleCount: 2)
        assert(waves.map(\.count) == [2, 2, 1], "K-of-N waves shape mismatch")
        assert(Set(waves.flatMap { $0.map(\.id) }).count == 5, "K-of-N waves must cover all enabled endpoints without duplication")

        print("SELF_TEST_OK: Keccak-256 (\(cases.count) selectors), Multicall3 ABI, V4 xAERO/USDC ($\(String(format: "%.4f", decodedV4Price))), status bar formatters, RPCPool K-of-N waves & monotonic guard verified")
    }

    // MARK: - Headless One-Shot Verification CLI (Full + Lightweight Multicall3 comparison)

    private static func runOnceCLI() {
        let sem = DispatchSemaphore(value: 0)

        Task {
            let cfg = ConfigStore.load()
            let item = cfg.activeMonitor
            let provider = MonitorProviderRegistry.provider(for: item.kind)
            do {
                // 1. First fetch (local block = 0 => requires block > 0)
                let fullSnap = try await provider.fetchSnapshot(
                    config: item,
                    mode: .full,
                    lastSnapshot: nil,
                    forceDiscovery: true
                )
                // 2. Verify strict '>' guard against immediate same-block re-query
                let strictGuardStatus: String
                do {
                    let newer = try await provider.fetchSnapshot(
                        config: item,
                        mode: .lightweight,
                        lastSnapshot: fullSnap,
                        forceDiscovery: false
                    )
                    strictGuardStatus = "advanced to #\(newer.blockNumber) (> #\(fullSnap.blockNumber))"
                } catch RPCPoolError.staleBlock(let got, let local) {
                    strictGuardStatus = "rejected same/older block #\(got) <= #\(local) (OK)"
                }
                // 3. Benchmark lightweight single-Multicall3 path with synthetic watermark (block - 1)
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
                    heroTitle: fullSnap.heroTitle,
                    heroPrimaryValue: fullSnap.heroPrimaryValue,
                    heroSecondaryValue: fullSnap.heroSecondaryValue,
                    dailyRateText: fullSnap.dailyRateText,
                    estimatedAPRPercent: fullSnap.estimatedAPRPercent,
                    priceSourceSummary: fullSnap.priceSourceSummary,
                    metrics: fullSnap.metrics,
                    aeroPositions: fullSnap.aeroPositions,
                    note: fullSnap.note
                )
                let lightSnap = try await provider.fetchSnapshot(
                    config: item,
                    mode: .lightweight,
                    lastSnapshot: priorWatermark,
                    forceDiscovery: false
                )
                print("=== ChainBar --once (100% On-Chain Multicall3) ===")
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
                    print("Position:   #\(pos.tokenID) \(pos.token0Symbol)/\(pos.token1Symbol) ts=\(pos.tickSpacing) inRange=\(pos.inRange) liq=\(liqStr) earned=\(NumberFormatterUtil.formatToken(pos.earnedReward))")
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

        let hasAlert = (freshness != .fresh) || rangeWarning
        let shouldShowIcon: Bool
        switch display.iconMode {
        case .always: shouldShowIcon = true
        case .warningsOnly: shouldShowIcon = hasAlert
        case .hidden: shouldShowIcon = false
        }

        let resolvedIcon: (image: NSImage, isTinted: Bool)? = {
            guard shouldShowIcon else { return nil }
            let symbolName: String
            let tintColor: NSColor?
            switch freshness {
            case .critical:
                symbolName = "exclamationmark.triangle.fill"
                tintColor = .systemRed
            case .warning:
                symbolName = "exclamationmark.circle.fill"
                tintColor = .systemYellow
            case .fresh:
                if rangeWarning {
                    symbolName = "exclamationmark.circle.fill"
                    tintColor = .systemOrange
                } else {
                    symbolName = display.iconStyle.sfSymbol(for: controller.activeMonitor.kind)
                    tintColor = nil
                }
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
        let topFont: NSFont
        let botFont: NSFont
        let topY: CGFloat
        let botY: CGFloat

        switch layoutMode {
        case .stackedLabelValue:
            topFont = NSFont.monospacedDigitSystemFont(ofSize: display.compactFont ? 7.5 : 8.2, weight: .semibold)
            botFont = NSFont.monospacedDigitSystemFont(ofSize: display.compactFont ? 10.8 : 11.8, weight: .bold)
            topY = display.compactFont ? 11.4 : 11.5
            botY = display.compactFont ? -0.2 : -0.5
        default: // .stackedEqual
            topFont = NSFont.monospacedDigitSystemFont(ofSize: display.compactFont ? 8.8 : 9.6, weight: .medium)
            botFont = NSFont.monospacedDigitSystemFont(ofSize: display.compactFont ? 8.8 : 9.6, weight: .medium)
            topY = display.compactFont ? 10.4 : 10.2
            botY = display.compactFont ? 0.4 : 0.0
        }

        let kern: CGFloat = display.compactFont ? -0.25 : -0.1
        let topMeasure = NSAttributedString(string: topLine, attributes: [.font: topFont, .kern: kern]).size()
        let botMeasure = NSAttributedString(string: bottomLine, attributes: [.font: botFont, .kern: kern]).size()

        let textBlockW = ceil(max(topMeasure.width, botMeasure.width))
        let iconW: CGFloat = (leadingIcon != nil) ? 13.0 : 0.0
        let iconGap: CGFloat = (leadingIcon != nil) ? 3.5 : 0.0
        let padH: CGFloat = 1.0
        let totalW = max(12.0, padH + iconW + iconGap + textBlockW + padH)
        let totalH: CGFloat = 22.0

        let alignment = display.stackedAlignment
        let drawIcon: NSImage? = {
            guard let leadingIcon else { return nil }
            if isTintedAlert { return leadingIcon }
            let blackSymbol = leadingIcon.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.black])) ?? leadingIcon
            blackSymbol.isTemplate = false
            return blackSymbol
        }()

        let img = NSImage(size: NSSize(width: totalW, height: totalH), flipped: false) { _ in
            let textColor: NSColor = isTintedAlert ? .labelColor : .black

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
                .foregroundColor: textColor,
                .kern: kern
            ]
            let botAttrs: [NSAttributedString.Key: Any] = [
                .font: botFont,
                .foregroundColor: textColor,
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
