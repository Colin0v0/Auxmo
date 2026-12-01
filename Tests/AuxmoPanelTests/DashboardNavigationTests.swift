import AppKit
import SwiftUI
import Testing
import AuxmoCore
@testable import Auxmo

/// 验证透明标题栏与 SwiftUI 导航在真实窗口中对齐，切换侧边栏不改变窗口尺寸。
@MainActor
struct DashboardNavigationTests {
    @Test func reopeningDashboardRestartsLevelsWithoutPopover() async throws {
        _ = NSApplication.shared
        let previousActivationPolicy = NSApp.activationPolicy()
        let hardware = RoutingTestHardware()
        let audio = SessionFixture()
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: audio.environment)
        let controller = StatusPanelController(model: model, requestAudioPermission: { true },
                                               onAudioPermissionGranted: {}, onAudioPermissionDenied: {})
        defer {
            _ = model.shutdown()
            NSApp.setActivationPolicy(previousActivationPolicy)
        }

        // 从真实窗口入口打开，整个测试期间弹窗都保持关闭。
        controller.showMainWindowForDock()
        let window = try #require(NSApp.windows.first { window in
            (window.contentViewController as? DashboardHostingController)?.rootView.model === model
        })
        defer { window.close(); window.contentViewController = nil }
        let host = try #require(window.contentViewController as? DashboardHostingController)
        host.rootView.selection.page = .output
        try await Task.sleep(nanoseconds: 200_000_000)
        let firstSession = try #require(audio.sessions.last)
        #expect(firstSession.isActive)
        firstSession.peak = 0.5
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(model.levelSource(for: audio.row.id).level != nil)

        // 关闭后复用同一个宿主，SwiftUI 不会再次触发 onAppear。
        window.close()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(model.sessions.isEmpty)
        #expect(model.levelSource(for: audio.row.id).level == nil)
        controller.showMainWindowForDock()
        try await Task.sleep(nanoseconds: 200_000_000)
        let reopenedSession = try #require(model.sessions[audio.row.id] as? MemoryAudioSession)
        #expect(reopenedSession.isActive)
        reopenedSession.peak = 0.5
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(model.levelSource(for: audio.row.id).level != nil)
    }

    @Test(arguments: [false, true])
    func microphoneLoadsOnDashboardReopenAndAfterRestoringFromMinimize(selectedWhileHidden: Bool) async throws {
        _ = NSApplication.shared
        let previousActivationPolicy = NSApp.activationPolicy()
        let hardware = RoutingTestHardware()
        hardware.outputs = [hardware.outputs[0]]
        let audio = SessionFixture()
        var reads = 0
        let input = SystemInputSnapshot(inputs: [AudioInput(id: 10, uid: "mic", name: "测试麦克风", transport: 0)],
                                        selectedID: 10, controls: [:])
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: true,
                             applicationAudio: audio.environment, readInputSnapshot: {
            reads += 1
            return input
        })
        let controller = StatusPanelController(model: model, requestAudioPermission: { true },
                                               onAudioPermissionGranted: {}, onAudioPermissionDenied: {})
        defer {
            _ = model.shutdown()
            NSApp.setActivationPolicy(previousActivationPolicy)
        }
        controller.showMainWindowForDock()
        let window = try #require(NSApp.windows.first { window in
            (window.contentViewController as? DashboardHostingController)?.rootView.model === model
        })
        defer { window.close(); window.contentViewController = nil }
        let host = try #require(window.contentViewController as? DashboardHostingController)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(reads == 0 && model.inputAudio == nil)
        window.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        if selectedWhileHidden {
            host.rootView.selection.page = .microphone
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(reads == 0)
        }
        controller.showMainWindowForDock()
        host.rootView.selection.page = .microphone
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(reads > 0 && model.inputAudio == input && model.inputError == nil)
        window.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        let readsBeforeReopen = reads
        controller.showMainWindowForDock()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(reads > readsBeforeReopen)
        #expect(model.inputControlsVisibleSurfaces.contains(.controlWindow))

        // 最小化与恢复沿原生委托入口同步状态，恢复后立即读取麦克风。
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        #expect(!model.inputControlsVisibleSurfaces.contains(.controlWindow))
        let readsBeforeRestore = reads
        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        #expect(reads > readsBeforeRestore)
        #expect(model.inputControlsVisibleSurfaces.contains(.controlWindow))
    }

    @Test func microphonePageRegistersAndClearsVisibleInputControls() {
        _ = NSApplication.shared
        let hardware = RoutingTestHardware()
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false)
        defer { _ = model.shutdown() }
        let selection = DashboardSelection()
        selection.page = .output
        let host = NSHostingView(rootView: MainDashboardView(
            model: model, openApplicationAudioEffects: { _, _, _ in }, selection: selection))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        #expect(!model.inputControlsVisibleSurfaces.contains(.controlWindow))

        selection.page = .microphone
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        #expect(model.inputControlsVisibleSurfaces.contains(.controlWindow))

        selection.page = .statistics
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        #expect(!model.inputControlsVisibleSurfaces.contains(.controlWindow))

        selection.page = .microphone
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.contentView = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        #expect(!model.inputControlsVisibleSurfaces.contains(.controlWindow))
    }

    @Test func expandedAndCollapsedNavigationRetainWindowGeometry() throws {
        _ = NSApplication.shared
        let hardware = RoutingTestHardware()
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false)
        defer { _ = model.shutdown() }
        let selection = DashboardSelection()
        selection.page = .settings
        let host = DashboardHostingController(rootView: MainDashboardView(
            model: model, openApplicationAudioEffects: { _, _, _ in }, selection: selection))
        host.sizingOptions = []
        let window = AuxmoDashboardWindow(
            contentRect: NSRect(origin: .zero, size: AuxmoDashboardWindow.initialContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.contentViewController = host
        window.setContentSize(AuxmoDashboardWindow.initialContentSize)
        window.contentMinSize = AuxmoDashboardWindow.minimumContentSize
        defer { window.orderOut(nil); window.contentViewController = nil }

        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        host.view.layoutSubtreeIfNeeded()
        window.layoutWindowControls()
        let button = try #require(window.standardWindowButton(.closeButton))
        let parent = try #require(button.superview)
        let center = host.view.convert(NSPoint(x: button.frame.midX, y: button.frame.midY), from: parent)
        // 标题栏原生按钮必须位于顶部 52pt 导航内，且不覆盖 72pt 之后的侧边栏按钮。
        #expect(center.x > 0 && center.x < 72)
        let expectedY = host.view.isFlipped ? CGFloat(26) : host.view.bounds.height - 26
        #expect(abs(center.y - expectedY) < 1)
        let scroll = try #require(descendants(of: host.view).compactMap { $0 as? NSScrollView }
            .first { $0.verticalScroller is DashboardScroller })
        #expect(scroll.scrollerStyle == .overlay)
        #expect(scroll.borderType == .noBorder)
        #expect(!scroll.drawsBackground)
        try saveView(host.view, to: "/tmp/auxmo-dashboard-expanded.png")

        // 系统首次显示窗口时会避让屏幕边界；以显示后的实际位置验证收纳操作不移动窗口。
        let initialFrame = window.frame
        let expandedUpdatePixels = try updateButtonPixels(in: host.view)
        selection.sidebarVisible = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.view.layoutSubtreeIfNeeded()
        #expect(window.frame == initialFrame)
        #expect(selection.page == .settings)
        // 比较导航右上角的真实渲染，防止收纳时图标或右边距发生位移。
        #expect(try updateButtonPixels(in: host.view) == expandedUpdatePixels)
        try saveView(host.view, to: "/tmp/auxmo-dashboard-collapsed.png")

        selection.sidebarVisible = true
        window.setContentSize(AuxmoDashboardWindow.minimumContentSize)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.view.layoutSubtreeIfNeeded()
        #expect(window.contentLayoutRect.width >= 900)
        try saveView(host.view, to: "/tmp/auxmo-dashboard-minimum.png")
    }

    private func updateButtonPixels(in view: NSView) throws -> Data {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = try #require(bitmap.cgImage)
        let scale = CGFloat(image.width) / view.bounds.width
        // 截取固定的窗口右上角，包含 28pt 图标和两侧空白。
        let crop = try #require(image.cropping(to: CGRect(
            x: CGFloat(image.width) - 70 * scale, y: 0, width: 70 * scale, height: 52 * scale)))
        return try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func saveView(_ view: NSView, to path: String) throws {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path))
    }
}
