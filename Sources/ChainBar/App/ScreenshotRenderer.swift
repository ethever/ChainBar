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
            topLine: "22.5910",
            bottomLine: "$8.26"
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
            fixedWidth: 860,
            fixedHeight: 735,
            appearance: lightAppearance,
            includeWindowToolbarChrome: true
        )
        let framedDash = frameDesktopWindow(windowRep: dashRep, title: "ChainBar")
        writePNG(framedDash, to: outDir.appendingPathComponent("dashboard.png"))

        // 3. Main Window — Settings Screenshot (Status Bar & Popover Appearance)
        let settingsVM = MainWindowViewModel(controller: controller, initialTab: .settings)
        if demoPoolEndpoints.count >= 3 {
            settingsVM.probeResults[demoPoolEndpoints[0].id] = RPCEndpointProbeResult(
                endpointID: demoPoolEndpoints[0].id,
                success: true,
                message: "Chain 1 · #26513816 (6秒前) · MC3 · 5ms",
                blockNumber: 26513816,
                latencyMs: 5
            )
            settingsVM.probeResults[demoPoolEndpoints[1].id] = RPCEndpointProbeResult(
                endpointID: demoPoolEndpoints[1].id,
                success: true,
                message: "Chain 1 · #26513816 (6秒前) · MC3 · 118ms",
                blockNumber: 26513816,
                latencyMs: 118
            )
            settingsVM.probeResults[demoPoolEndpoints[2].id] = RPCEndpointProbeResult(
                endpointID: demoPoolEndpoints[2].id,
                success: true,
                message: "Chain 1 · #26513815 (18秒前) · MC3 · 164ms",
                blockNumber: 26513815,
                latencyMs: 164
            )
        }
        let appearanceView = MainWindowView(
            controller: controller,
            vm: settingsVM,
            onQuit: {}
        )
        let appearanceRep = captureSwiftUIView(
            appearanceView,
            fixedWidth: 880,
            fixedHeight: 720,
            appearance: lightAppearance,
            includeWindowToolbarChrome: true,
            scrollOffsetY: 165
        )
        let framedAppearance = frameDesktopWindow(windowRep: appearanceRep, title: "ChainBar — 外观配置")
        writePNG(framedAppearance, to: outDir.appendingPathComponent("appearance.png"))

        // 4. Main Window — Settings Screenshot (Multi-RPC Pool & Monotonic Block Strategy)
        let rpcPoolView = MainWindowView(
            controller: controller,
            vm: settingsVM,
            onQuit: {}
        )
        let rpcPoolRep = captureSwiftUIView(
            rpcPoolView,
            fixedWidth: 880,
            fixedHeight: 720,
            appearance: lightAppearance,
            includeWindowToolbarChrome: true,
            scrollOffsetY: 960
        )
        let framedRPCPool = frameDesktopWindow(windowRep: rpcPoolRep, title: "ChainBar — 多 RPC 节点池")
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
        var aeroDisplay = StatusBarDisplayOptions.presetStackedCompact()
        aeroDisplay.tokenDecimals = 4
        aeroDisplay.usdDecimals = 2
        aeroDisplay.showDollarSign = true
        aeroDisplay.showAddressInPopover = false
        aeroDisplay.showPositionID = false

        let aeroMonitor = MonitorItemConfig(
            id: aeroID,
            name: "Aero 收益 (Ethereum)",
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
            aeroOptions: AeroTemplateOptions(),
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
        let pos = AeroPositionDetail(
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
            earnedReward: 22.591,
            deferredReward: 0
        )

        let snap = MonitorSnapshot(
            monitorID: aeroID,
            fetchedAt: now.addingTimeInterval(-2),
            blockNumber: 26513816,
            blockTimestamp: now.timeIntervalSince1970 - 6,
            chainID: 1,
            usedMulticall3: true,
            usedRPCURL: ep1.url,
            usedRPCLabel: ep1.displayLabel,
            latencyMs: 5,
            rawPrimaryAmount: 22.591,
            rawPrimarySymbol: "AERO",
            rawUSDValue: 8.26,
            rawDailyAmount: 6.13,
            statusBarText: "22.59 AERO · $8.26",
            statusBarBadgeWarning: false,
            heroTitle: "待领 AERO 奖励",
            heroPrimaryValue: "22.591 AERO",
            heroSecondaryValue: "≈ $8.26",
            dailyRateText: "+6.13 AERO/天 · ~$2.24/天",
            estimatedAPRPercent: 21.4,
            priceSourceSummary: "Uniswap V4 · xAERO / USDC (0x0928…58a0)",
            metrics: [
                KeyMetric(label: "质押流动性", value: "$3,825", secondary: "1 个仓位"),
                KeyMetric(label: "AERO 链上价", value: "$0.3656 (USDC)", secondary: "Uniswap V4 · xAERO / USDC"),
                KeyMetric(label: "实时估算 APR", value: "21.4%", secondary: "近 10 分钟链上产出")
            ],
            aeroPositions: [pos],
            note: nil
        )

        controller.state = MonitorLoadState.loaded(snap)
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

            // Compact 2-row stacked ChainBar status item pill centered above popover
            let pillW: CGFloat = 68
            let pillH: CGFloat = 24
            let pillX = (w - pillW) / 2.0
            let pillY = h - menuBarH + (menuBarH - pillH) / 2.0
            let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(pillPath)
            ctx.setFillColor(CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.11))
            ctx.fillPath()

            let stackedFont = NSFont.monospacedDigitSystemFont(ofSize: 9.2, weight: .medium)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: stackedFont,
                .foregroundColor: NSColor(calibratedWhite: 0.10, alpha: 1.0),
                .kern: -0.2
            ]
            let topAttr = NSAttributedString(string: topLine, attributes: attrs)
            let botAttr = NSAttributedString(string: bottomLine, attributes: attrs)
            let topSz = topAttr.size()
            let botSz = botAttr.size()
            let rightEdge = pillRect.maxX - 9
            topAttr.draw(at: NSPoint(x: rightEdge - topSz.width, y: pillY + 11.4))
            botAttr.draw(at: NSPoint(x: rightEdge - botSz.width, y: pillY + 1.4))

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
