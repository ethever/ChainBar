import AppKit
import CoreGraphics
import SwiftUI

private final class OffscreenScreenshotWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
enum ScreenshotRenderer {
    static func renderAll(to outputDirPath: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let outDir = URL(fileURLWithPath: outputDirPath, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        } catch {
            fputs("ERROR: failed to create output dir \(outputDirPath): \(error)\n", stderr)
            exit(1)
        }

        let (controller, demoPoolEndpoints) = makeDemoController()
        let lightAppearance = NSAppearance(named: .aqua)

        // 1. Popover Screenshot (Menu bar + real PopoverView)
        let popVM = PopoverViewModel()
        let popoverView = PopoverView(
            controller: controller,
            viewModel: popVM,
            onOpenMainWindow: { _ in },
            onQuit: {}
        )
        let popoverRep = captureSwiftUIView(
            popoverView,
            fixedWidth: 330,
            fixedHeight: nil,
            appearance: lightAppearance
        )
        let framedPopover = frameMenuBarPopover(
            popoverRep: popoverRep,
            topLine: "31.42",
            bottomLine: "$12.58"
        )
        writePNG(framedPopover, to: outDir.appendingPathComponent("popover.png"))

        // 2. Main Window — Dashboard Overview Screenshot
        let dashVM = MainWindowViewModel(controller: controller, initialTab: .dashboard)
        let dashView = MainWindowView(
            controller: controller,
            vm: dashVM,
            onQuit: {}
        )
        let dashRep = captureSwiftUIView(
            dashView,
            fixedWidth: 880,
            fixedHeight: 1030,
            appearance: lightAppearance,
            includeWindowToolbarChrome: true
        )
        let framedDash = frameDesktopWindow(windowRep: dashRep, title: "ChainBar")
        writePNG(framedDash, to: outDir.appendingPathComponent("dashboard.png"))

        // 3. Main Window — Settings Screenshot (Grouped Tab ③: Status Bar Appearance + Pipeline Diagram)
        let appearanceVM = MainWindowViewModel(controller: controller, initialTab: .settings, initialSettingsTab: .appearance)
        let appearanceView = MainWindowView(
            controller: controller,
            vm: appearanceVM,
            onQuit: {}
        )
        let appearanceRep = captureSwiftUIView(
            appearanceView,
            fixedWidth: 900,
            fixedHeight: 760,
            appearance: lightAppearance,
            includeWindowToolbarChrome: true,
            scrollOffsetY: 0
        )
        let framedAppearance = frameDesktopWindow(windowRep: appearanceRep, title: "ChainBar — 外观配置")
        writePNG(framedAppearance, to: outDir.appendingPathComponent("appearance.png"))

        // 4. Main Window — Settings Screenshot (Grouped Tab ①: Unified Chains, Pinned Positions & RPC Pool + Pipeline Diagram)
        let sourcesVM = MainWindowViewModel(controller: controller, initialTab: .settings, initialSettingsTab: .sources)
        sourcesVM.expandedRPCChainIDs.insert(controller.activeMonitor.id)
        if demoPoolEndpoints.count >= 3 {
            sourcesVM.probeResults[demoPoolEndpoints[0].id] = RPCEndpointProbeResult(
                endpointID: demoPoolEndpoints[0].id,
                success: true,
                message: "Chain 1 · #26513816 (6秒前) · MC3 · 5ms",
                blockNumber: 26513816,
                latencyMs: 5
            )
            sourcesVM.probeResults[demoPoolEndpoints[1].id] = RPCEndpointProbeResult(
                endpointID: demoPoolEndpoints[1].id,
                success: true,
                message: "Chain 1 · #26513816 (6秒前) · MC3 · 118ms",
                blockNumber: 26513816,
                latencyMs: 118
            )
            sourcesVM.probeResults[demoPoolEndpoints[2].id] = RPCEndpointProbeResult(
                endpointID: demoPoolEndpoints[2].id,
                success: true,
                message: "Chain 1 · #26513815 (18秒前) · MC3 · 164ms",
                blockNumber: 26513815,
                latencyMs: 164
            )
        }
        let rpcPoolView = MainWindowView(
            controller: controller,
            vm: sourcesVM,
            onQuit: {}
        )
        let rpcPoolRep = captureSwiftUIView(
            rpcPoolView,
            fixedWidth: 900,
            fixedHeight: 780,
            appearance: lightAppearance,
            includeWindowToolbarChrome: true,
            scrollOffsetY: 0
        )
        let framedRPCPool = frameDesktopWindow(windowRep: rpcPoolRep, title: "ChainBar — 仓位与链配置")
        writePNG(framedRPCPool, to: outDir.appendingPathComponent("rpc-pool.png"))

        print("SCREENSHOTS_OK: \(outDir.path)/{popover,dashboard,appearance,rpc-pool}.png")
    }

    // MARK: - Demo Fixture (Sanitized, Zero Private Address / LAN IP)

    private static func makeDemoController() -> (AppController, [RPCEndpoint]) {
        let ep1 = RPCEndpoint(label: "Local Reth", url: "http://127.0.0.1:8545", enabled: true)
        let ep2 = RPCEndpoint(label: "PublicNode ETH", url: "https://ethereum-rpc.publicnode.com", enabled: true)
        let ep3 = RPCEndpoint(label: "LlamaRPC ETH", url: "https://eth.llamarpc.com", enabled: true)
        let endpoints = [ep1, ep2, ep3]

        let aeroID = UUID()
        var aeroDisplay = StatusBarDisplayOptions.presetStackedHeroTop()
        aeroDisplay.iconMode = .always
        aeroDisplay.iconStyle = .catFill
        aeroDisplay.tokenDecimals = 2
        aeroDisplay.usdDecimals = 2
        aeroDisplay.showDollarSign = true
        aeroDisplay.showAddressInPopover = false
        aeroDisplay.showPositionID = false

        var baseSource = AeroChainSource.presetBaseAerodrome()
        baseSource.pinnedPositions = [
            PinnedAeroPosition(
                tokenID: "20488",
                poolAddress: "0xa4FDd479eda160671636e2eCF8f993Cbf86258a8",
                gaugeAddress: "0x4F09bAb2f0E15e2A078A227FE1537665F55b8360",
                token0Symbol: "USDC",
                token1Symbol: "AERO",
                decimals0: 6,
                decimals1: 18,
                tickSpacing: 100,
                usesArrayEarned: true
            )
        ]
        var aeroOpts = AeroTemplateOptions()
        aeroOpts.primaryPinnedPositions = [
            PinnedAeroPosition(
                tokenID: "10240",
                poolAddress: "0xd661623947EF2Ead12D577b47021C167d163B0c5",
                gaugeAddress: "0x9De929252c9017FE8A4Cd5986475a658aD87Ce33",
                token0Symbol: "USDC",
                token1Symbol: "WETH",
                decimals0: 6,
                decimals1: 18,
                tickSpacing: 50,
                usesArrayEarned: true
            )
        ]
        aeroOpts.primaryHasCompletedPositionScan = true
        aeroOpts.pricePool = .baseAerodromeSlipstreamQuoterAeroUSDC(tickSpacing: 100, quoteInputAmount: 1.0, crossChain: true)
        aeroOpts.extraSources = [baseSource]

        let aeroMonitor = MonitorItemConfig(
            id: aeroID,
            name: "Aero 收益 (ETH + Base)",
            kind: .aeroRewards,
            rpcPool: RPCPoolConfig(
                endpoints: endpoints,
                routingMode: .fastestKOfN,
                sampleCount: 2,
                requireMonotonicBlock: true,
                requestTimeoutSeconds: 8
            ),
            multicall3Address: MonitorItemConfig.canonicalMulticall3,
            accountAddress: "0x1234567890abcdef1234567890abcdef12345678",
            refreshIntervalSeconds: 15,
            statusBarDisplay: aeroDisplay,
            aeroOptions: aeroOpts,
            tokenBalanceOptions: TokenBalanceOptions(),
            customCallOptions: CustomCallOptions()
        )

        var ethMonitor = MonitorItemConfig.fromTemplate(.tokenBalance)
        ethMonitor.name = "ETH 主网余额"
        ethMonitor.accountAddress = "0x1234567890abcdef1234567890abcdef12345678"
        ethMonitor.rpcPool = RPCPoolConfig(endpoints: [ep1, ep2])

        var customMonitor = MonitorItemConfig.fromTemplate(.customEthCall)
        customMonitor.name = "自定义合约读取"
        customMonitor.accountAddress = "0x1234567890abcdef1234567890abcdef12345678"
        customMonitor.rpcPool = RPCPoolConfig(endpoints: [ep1, ep2])

        let cfg = AppConfig(
            schemaVersion: AppConfig.currentSchemaVersion,
            monitors: [aeroMonitor, ethMonitor, customMonitor],
            activeMonitorID: aeroID
        )

        let controller = AppController(config: cfg)
        let now = Date()
        let posETH = AeroPositionDetail(
            chainID: 1,
            chainLabel: "ETH",
            tokenID: "10240",
            poolAddress: "0xd661623947EF2Ead12D577b47021C167d163B0c5",
            gaugeAddress: "0x9De929252c9017FE8A4Cd5986475a658aD87Ce33",
            token0Symbol: "USDC",
            token1Symbol: "WETH",
            tickSpacing: 50,
            tickLower: -202200,
            tickUpper: -195000,
            currentTick: -201185,
            inRange: true,
            amount0: 1620.4,
            amount1: 1.336,
            liquidityUSD: 3825.0,
            priceUnitLabel: "USDC/WETH",
            currentPrice: 1650.48,
            rangeMinPrice: 1490.75,
            rangeMaxPrice: 3062.54,
            earnedReward: 22.59,
            deferredReward: 0
        )

        let posBase = AeroPositionDetail(
            chainID: 8453,
            chainLabel: "Base",
            tokenID: "20488",
            poolAddress: "0xa4FDd479eda160671636e2eCF8f993Cbf86258a8",
            gaugeAddress: "0x4F09bAb2f0E15e2A078A227FE1537665F55b8360",
            token0Symbol: "USDC",
            token1Symbol: "AERO",
            tickSpacing: 100,
            tickLower: -288400,
            tickUpper: -282200,
            currentTick: -285300,
            inRange: true,
            amount0: 780.0,
            amount1: 1945.0,
            liquidityUSD: 1560.0,
            priceUnitLabel: "USDC/AERO",
            currentPrice: 0.4005,
            rangeMinPrice: 0.3120,
            rangeMaxPrice: 0.5680,
            earnedReward: 8.83,
            deferredReward: 0
        )

        let heads = [
            ChainSourceHead(
                sourceID: aeroID,
                label: "ETH",
                chainID: 1,
                blockNumber: 26513816,
                blockTimestamp: now.timeIntervalSince1970 - 6,
                usedMulticall3: true,
                usedRPCURL: ep1.url,
                usedRPCLabel: ep1.displayLabel,
                latencyMs: 5
            ),
            ChainSourceHead(
                sourceID: baseSource.id,
                label: "Base",
                chainID: 8453,
                blockNumber: 38129402,
                blockTimestamp: now.timeIntervalSince1970 - 2,
                usedMulticall3: true,
                usedRPCURL: "https://base-rpc.publicnode.com",
                usedRPCLabel: "Base PublicNode",
                latencyMs: 42
            )
        ]

        let snap = MonitorSnapshot(
            monitorID: aeroID,
            fetchedAt: now.addingTimeInterval(-2),
            blockNumber: 26513816,
            blockTimestamp: now.timeIntervalSince1970 - 6,
            chainID: 1,
            usedMulticall3: true,
            usedRPCURL: ep1.url,
            usedRPCLabel: ep1.displayLabel,
            latencyMs: 44,
            rawPrimaryAmount: 31.42,
            rawPrimarySymbol: "AERO",
            rawUSDValue: 12.58,
            rawDailyAmount: 8.95,
            statusBarText: "31.42 AERO · $12.58",
            statusBarBadgeWarning: false,
            heroTitle: "待领 AERO 奖励",
            heroPrimaryValue: "31.42 AERO",
            heroSecondaryValue: "≈ $12.58",
            dailyRateText: "+8.95 AERO/天 · ~$3.58/天",
            estimatedAPRPercent: 24.3,
            priceSourceSummary: "Base QuoterV2 · AERO / USDC · 询价 1 AERO (0x254c…15b0)",
            metrics: [
                KeyMetric(label: "质押流动性", value: "$5,385", secondary: "2 个仓位 · 2 条链"),
                KeyMetric(label: "AERO 链上价", value: "$0.4005 (USDC)", secondary: "Base QuoterV2 · 询价 1 AERO"),
                KeyMetric(label: "实时估算 APR", value: "24.3%", secondary: "近 10 分钟链上产出")
            ],
            aeroPositions: [posETH, posBase],
            chainHeads: heads,
            note: nil
        )

        controller.state = MonitorLoadState.loaded(snap)
        controller.claimGasReport = ClaimGasReport(
            updatedAt: now.addingTimeInterval(-18),
            chains: [
                ChainClaimGas(
                    sourceID: aeroID.uuidString,
                    chainID: 1,
                    chainLabel: "ETH",
                    nativeSymbol: "ETH",
                    updatedAt: now.addingTimeInterval(-18),
                    blockNumber: 26513816,
                    usedRPCLabel: ep1.displayLabel,
                    gasUnits: 364_970,
                    txCount: 1,
                    isEstimatedFallback: false,
                    baseFeeGwei: 0.33,
                    l1DataFeeEth: 0,
                    nativePriceUSD: 1650.48,
                    slow: GasTierQuote(label: "慢", totalFeeGwei: 0.34, priorityFeeGwei: 0.01, ethCost: 0.000124, usdCost: 0.20),
                    standard: GasTierQuote(label: "中", totalFeeGwei: 0.45, priorityFeeGwei: 0.12, ethCost: 0.000164, usdCost: 0.27),
                    fast: GasTierQuote(label: "快", totalFeeGwei: 1.37, priorityFeeGwei: 1.00, ethCost: 0.000500, usdCost: 0.83),
                    error: nil
                ),
                ChainClaimGas(
                    sourceID: baseSource.id.uuidString,
                    chainID: 8453,
                    chainLabel: "Base",
                    nativeSymbol: "ETH",
                    updatedAt: now.addingTimeInterval(-18),
                    blockNumber: 38129402,
                    usedRPCLabel: "Base PublicNode",
                    gasUnits: 318_400,
                    txCount: 1,
                    isEstimatedFallback: false,
                    baseFeeGwei: 0.005,
                    l1DataFeeEth: 0.000000004,
                    nativePriceUSD: 1650.48,
                    slow: GasTierQuote(label: "慢", totalFeeGwei: 0.0055, priorityFeeGwei: 0.0005, ethCost: 0.00000175, usdCost: 0.0029),
                    standard: GasTierQuote(label: "中", totalFeeGwei: 0.006, priorityFeeGwei: 0.001, ethCost: 0.00000191, usdCost: 0.0032),
                    fast: GasTierQuote(label: "快", totalFeeGwei: 0.011, priorityFeeGwei: 0.0054, ethCost: 0.00000350, usdCost: 0.0058),
                    error: nil
                )
            ]
        )
        return (controller, endpoints)
    }

    // MARK: - Offscreen 2x Retina View Capture

    private static func captureSwiftUIView<V: View>(
        _ rootView: V,
        fixedWidth: CGFloat,
        fixedHeight: CGFloat?,
        appearance: NSAppearance?,
        includeWindowToolbarChrome: Bool = false,
        scrollOffsetY: CGFloat = 0
    ) -> NSBitmapImageRep {
        let hosting = NSHostingController(rootView: rootView)
        if fixedHeight == nil {
            hosting.sizingOptions = [.preferredContentSize]
        }

        let initialHeight = fixedHeight ?? 520
        let styleMask: NSWindow.StyleMask = includeWindowToolbarChrome
            ? [.titled, .closable, .miniaturizable, .resizable]
            : [.borderless]

        let window = OffscreenScreenshotWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: fixedWidth, height: initialHeight),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.title = "ChainBar"
        window.titlebarAppearsTransparent = false
        window.backgroundColor = .windowBackgroundColor
        window.contentViewController = hosting
        if let fixedHeight {
            window.setContentSize(NSSize(width: fixedWidth, height: fixedHeight))
            hosting.view.frame = NSRect(x: 0, y: 0, width: fixedWidth, height: fixedHeight)
        }

        // Force layout offscreen
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        if fixedHeight == nil {
            hosting.view.layoutSubtreeIfNeeded()
            let fitting = hosting.view.fittingSize
            let targetH = max(240, ceil(fitting.height))
            window.setContentSize(NSSize(width: fixedWidth, height: targetH))
            hosting.view.frame = NSRect(x: 0, y: 0, width: fixedWidth, height: targetH)
            hosting.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }

        if scrollOffsetY > 0 {
            if let scrollView = findPrimaryDetailScrollView(in: hosting.view) {
                let clipView = scrollView.contentView
                clipView.scroll(to: NSPoint(x: 0, y: scrollOffsetY))
                scrollView.reflectScrolledClipView(clipView)
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            }
        }

        let targetView: NSView
        if includeWindowToolbarChrome, let themeFrame = window.contentView?.superview {
            targetView = themeFrame
        } else {
            targetView = hosting.view
        }

        targetView.layoutSubtreeIfNeeded()
        targetView.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let bounds = targetView.bounds
        let scale = 2
        let pxW = max(1, Int(ceil(bounds.width)) * scale)
        let pxH = max(1, Int(ceil(bounds.height)) * scale)

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            fatalError("Failed to allocate NSBitmapImageRep")
        }
        rep.size = bounds.size

        targetView.cacheDisplay(in: bounds, to: rep)
        window.orderOut(nil)
        window.contentViewController = nil
        return rep
    }

    private static func findPrimaryDetailScrollView(in root: NSView) -> NSScrollView? {
        var candidates: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let sv = v as? NSScrollView, sv.bounds.width > 320 {
                candidates.append(sv)
            }
            for sub in v.subviews {
                walk(sub)
            }
        }
        walk(root)
        return candidates.max(by: { $0.bounds.width < $1.bounds.width })
    }

    // MARK: - Presentation Framing (Wallpaper + Native Shadow + Menu Bar)

    private static func frameMenuBarPopover(
        popoverRep: NSBitmapImageRep,
        topLine: String,
        bottomLine: String
    ) -> NSBitmapImageRep {
        let popW = popoverRep.size.width
        let popH = popoverRep.size.height
        let padX: CGFloat = 56
        let menuBarH: CGFloat = 28
        let arrowH: CGFloat = 10
        let padBottom: CGFloat = 46

        let canvasW = popW + padX * 2
        let canvasH = menuBarH + arrowH + 4 + popH + padBottom

        return renderCanvas(widthPt: canvasW, heightPt: canvasH) { ctx, w, h in
            drawBackdropGradient(ctx: ctx, w: w, h: h)

            // Translucent macOS Menu Bar at top
            let barRect = CGRect(x: 0, y: h - menuBarH, width: w, height: menuBarH)
            ctx.setFillColor(CGColor(red: 0.97, green: 0.98, blue: 0.99, alpha: 0.86))
            ctx.fill(barRect)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.08))
            ctx.fill(CGRect(x: 0, y: h - menuBarH, width: w, height: 0.5))

            // Compact top-large 2-row stacked ChainBar status item pill (with cat.fill symbol) centered above popover
            let pillW: CGFloat = 78
            let pillH: CGFloat = 24
            let pillX = (w - pillW) / 2.0
            let pillY = h - menuBarH + (menuBarH - pillH) / 2.0
            let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(pillPath)
            ctx.setFillColor(CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.11))
            ctx.fillPath()

            if let catImg = NSImage(systemSymbolName: "cat.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium))?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [NSColor(calibratedWhite: 0.10, alpha: 1.0)])) {
                let sz = catImg.size
                let drawH = min(13.0, sz.height > 0 ? sz.height : 12.0)
                let drawW = sz.height > 0 ? (sz.width / sz.height) * drawH : 12.0
                catImg.draw(in: NSRect(x: pillRect.minX + 8, y: pillY + (pillH - drawH) / 2.0, width: drawW, height: drawH))
            }

            let topFont = NSFont.monospacedDigitSystemFont(ofSize: 11.2, weight: .semibold)
            let botFont = NSFont.monospacedDigitSystemFont(ofSize: 8.0, weight: .regular)
            let topAttr = NSAttributedString(string: topLine, attributes: [
                .font: topFont,
                .foregroundColor: NSColor(calibratedWhite: 0.08, alpha: 1.0),
                .kern: -0.1
            ])
            let botAttr = NSAttributedString(string: bottomLine, attributes: [
                .font: botFont,
                .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 0.62),
                .kern: -0.1
            ])
            let topSz = topAttr.size()
            let botSz = botAttr.size()
            let rightEdge = pillRect.maxX - 9
            topAttr.draw(at: NSPoint(x: rightEdge - topSz.width, y: pillY + 9.4))
            botAttr.draw(at: NSPoint(x: rightEdge - botSz.width, y: pillY + 1.8))

            // Subtle mock right-side macOS clock for realism
            let timeStr = NSAttributedString(
                string: "10:02",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor(calibratedWhite: 0.22, alpha: 0.85)
                ]
            )
            let tSize = timeStr.size()
            timeStr.draw(at: NSPoint(x: w - tSize.width - 14, y: pillY + (pillH - tSize.height) / 2.0 + 0.5))

            // Popover surface + arrow shadow
            let popRect = CGRect(x: padX, y: padBottom, width: popW, height: popH)
            let popRadius: CGFloat = 12
            let popPath = CGPath(roundedRect: popRect, cornerWidth: popRadius, cornerHeight: popRadius, transform: nil)

            let arrowBaseY = popRect.maxY
            let arrowTipY = arrowBaseY + arrowH
            let midX = w / 2.0
            let arrowPath = CGMutablePath()
            arrowPath.move(to: CGPoint(x: midX - 10, y: arrowBaseY))
            arrowPath.addLine(to: CGPoint(x: midX, y: arrowTipY))
            arrowPath.addLine(to: CGPoint(x: midX + 10, y: arrowBaseY))
            arrowPath.closeSubpath()

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34))
            ctx.addPath(popPath)
            ctx.setFillColor(CGColor(red: 0.965, green: 0.965, blue: 0.97, alpha: 1.0))
            ctx.fillPath()
            ctx.restoreGState()

            // Popover caret triangle
            ctx.addPath(arrowPath)
            ctx.setFillColor(CGColor(red: 0.965, green: 0.965, blue: 0.97, alpha: 1.0))
            ctx.fillPath()

            // Clip & draw actual captured PopoverView
            if let cgImg = popoverRep.cgImage {
                ctx.saveGState()
                ctx.addPath(popPath)
                ctx.clip()
                ctx.draw(cgImg, in: popRect)
                ctx.restoreGState()
            }

            // Crisp subtle popover border
            ctx.addPath(popPath)
            ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.14))
            ctx.setLineWidth(0.75)
            ctx.strokePath()
        }
    }

    private static func frameDesktopWindow(windowRep: NSBitmapImageRep, title: String) -> NSBitmapImageRep {
        let winW = windowRep.size.width
        let winH = windowRep.size.height
        let padX: CGFloat = 44
        let padY: CGFloat = 40
        let canvasW = winW + padX * 2
        let canvasH = winH + padY * 2

        return renderCanvas(widthPt: canvasW, heightPt: canvasH) { ctx, w, h in
            drawBackdropGradient(ctx: ctx, w: w, h: h)

            let winRect = CGRect(x: padX, y: padY, width: winW, height: winH)
            let winPath = CGPath(roundedRect: winRect, cornerWidth: 12, cornerHeight: 12, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 34, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36))
            ctx.addPath(winPath)
            ctx.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1.0))
            ctx.fillPath()
            ctx.restoreGState()

            if let cgImg = windowRep.cgImage {
                ctx.saveGState()
                ctx.addPath(winPath)
                ctx.clip()
                ctx.draw(cgImg, in: winRect)
                ctx.restoreGState()
            }

            ctx.addPath(winPath)
            ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.16))
            ctx.setLineWidth(0.75)
            ctx.strokePath()
        }
    }

    private static func drawBackdropGradient(ctx: CGContext, w: CGFloat, h: CGFloat) {
        let cs = CGColorSpaceCreateDeviceRGB()
        let colors = [
            CGColor(red: 0.13, green: 0.18, blue: 0.31, alpha: 1.0),
            CGColor(red: 0.10, green: 0.24, blue: 0.38, alpha: 1.0),
            CGColor(red: 0.17, green: 0.19, blue: 0.33, alpha: 1.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.55, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 0, y: h),
                end: CGPoint(x: w, y: 0),
                options: []
            )
        }

        // Subtle ambient soft highlight
        let glowColors = [
            CGColor(red: 0.30, green: 0.65, blue: 0.96, alpha: 0.22),
            CGColor(red: 0.30, green: 0.65, blue: 0.96, alpha: 0.0)
        ] as CFArray
        if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                glow,
                startCenter: CGPoint(x: w * 0.25, y: h * 0.78),
                startRadius: 10,
                endCenter: CGPoint(x: w * 0.25, y: h * 0.78),
                endRadius: max(w, h) * 0.65,
                options: []
            )
        }
    }

    private static func renderCanvas(
        widthPt: CGFloat,
        heightPt: CGFloat,
        draw: (CGContext, CGFloat, CGFloat) -> Void
    ) -> NSBitmapImageRep {
        let scale: CGFloat = 2.0
        let pxW = Int(ceil(widthPt * scale))
        let pxH = Int(ceil(heightPt * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            fatalError("Failed to create canvas rep")
        }
        rep.size = NSSize(width: widthPt, height: heightPt)

        NSGraphicsContext.saveGraphicsState()
        guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
            fatalError("Failed to create graphics context")
        }
        NSGraphicsContext.current = nsCtx
        let ctx = nsCtx.cgContext
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high
        draw(ctx, widthPt, heightPt)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private static func writePNG(_ rep: NSBitmapImageRep, to url: URL) {
        guard let data = rep.representation(using: .png, properties: [:]) else {
            fatalError("PNG encoding failed for \(url.lastPathComponent)")
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            fatalError("Failed to write \(url.path): \(error)")
        }
    }
}
