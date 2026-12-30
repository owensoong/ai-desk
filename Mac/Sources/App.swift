import AppKit
import SwiftUI

@MainActor protocol DeskFocusBoundary: AnyObject {
    var blocksInput: Bool { get }
}

/// Deny key focus synchronously for previews, including keyboard navigation.
/// This hook is only on AI Desk's own window and does not monitor key events.
@MainActor final class DeskPanel: NSWindow {
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if (current as? DeskFocusBoundary)?.blocksInput == true { return false }
            view = current.superview
        }
        return super.makeFirstResponder(responder)
    }
}

@main
struct AIDeskApp {
    @MainActor static func main() {
        do {
            let root = try Settings.workDir()
            let socket = root.appendingPathComponent("agent.sock").path
            if Settings.args.contains("--mcp") {
                guard let client = Settings.after("--mcp") else { throw DeskError("缺少客户端名称。") }
                guard ["Claude","Claude Code","Codex","MCP"].contains(client) else { throw DeskError("未知客户端。") }
                let app = Bundle.main.bundleURL
                let result = MCPBridge.run(socketPath:socket,client:client) {
                    // A new background instance never re-opens a user's existing
                    // display window. A private lock handles simultaneous starts.
                    guard !Settings.testing, app.pathExtension == "app" else { return }
                    let launcher = Process()
                    launcher.executableURL = URL(fileURLWithPath:"/usr/bin/open")
                    launcher.arguments = ["-g", "-n", app.path, "--args", "--background"]
                    launcher.standardInput = FileHandle.nullDevice
                    launcher.standardOutput = FileHandle.nullDevice
                    launcher.standardError = FileHandle.nullDevice
                    try? launcher.run()
                }
                exit(result)
            }
            if Settings.args.contains("--native-fixture") {
                guard Settings.testing else { throw DeskError("测试需要独立目录。") }
                DeskTests.runFixture()
            }
            guard !Settings.args.contains("--self-test") || Settings.testing else { throw DeskError("测试需要独立目录。") }
            if Settings.silent && !Settings.testing && FileManager.default.fileExists(atPath:root.appendingPathComponent("manual-quit").path) {
                throw DeskError("用户已退出 AI Desk，请手动重新打开。")
            }
            let app = NSApplication.shared
            if app.activationPolicy() != .accessory { _ = app.setActivationPolicy(.accessory) }
            guard app.activationPolicy() == .accessory else { throw DeskError("无法以后台模式启动。") }
            let delegate = AppDelegate(root:root, socket:socket)
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        } catch {
            Settings.emit(.rejected(error.localizedDescription),to:.standardError)
            exit(1)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let root: URL
    let model = DeskModel()
    let server: DeskServer
    private var status: NSStatusItem?
    private var panel: NSWindow?
    private var activity: NSObjectProtocol?
    private var launching = true
    private var requestedQuit = false
    private var transitioning = false
    private var pendingDesk = false
    private(set) var activations = 0
    private let stopItem = NSMenuItem(title:"暂停全部任务", action:#selector(pauseAll), keyEquivalent:"")
    private let deskItem = NSMenuItem(title:"新开全屏桌面", action:#selector(goToDesk), keyEquivalent:"")
    private let infoItem = NSMenuItem(title:"正在等待任务", action:nil, keyEquivalent:"")

    init(root: URL, socket: String) {
        self.root = root
        self.server = DeskServer(socketPath:socket)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            model.fullscreenAction = { [weak self] in self?.toggleDesk() }
            model.badgeAction = { [weak self] in self?.updateBadge() }
            model.didSelect = { [weak self] in self?.panel?.makeFirstResponder(nil) }
            if Settings.testing && Settings.args.contains("--self-test") {
                Task { @MainActor in
                    do {
                        let result = try await DeskTests.run(self)
                        Settings.emit(result)
                        exit(0)
                    } catch {
                        Settings.emit(.rejected(error.localizedDescription))
                        exit(1)
                    }
                }
                return
            }
            try server.start { [weak self] request in
                guard let self else { return .rejected("AI Desk 已退出。") }
                return await self.model.handle(request)
            }
            if !Settings.testing {
                if !Settings.silent { try? FileManager.default.removeItem(at:root.appendingPathComponent("manual-quit")) }
                installMenu()
            }
            launching = false
            if !Settings.silent { showPanel() }
        } catch {
            Settings.emit(.rejected(error.localizedDescription),to:.standardError)
            if !Settings.silent {
                let alert = NSAlert()
                alert.messageText = "AI Desk 无法启动"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
            exit(2)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        activations += 1
        if Settings.testing {
            Settings.emit(.rejected("测试进程意外成为前台。"),to:.standardError)
            exit(3)
        }
        enterDeskWhenReady()
    }

    func applicationDidResignActive(_ notification: Notification) { pendingDesk = false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !launching && !Settings.testing { showPanel() }
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func installMenu() {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(infoItem)
        menu.addItem(.separator())
        menu.addItem(withTitle:"打开 AI Desk",action:#selector(showPanel),keyEquivalent:"").target = self
        menu.addItem(withTitle:"连接 Chrome 原页…",action:#selector(openChromeSetup),keyEquivalent:"").target = self
        deskItem.target = self
        menu.addItem(deskItem)
        stopItem.target = self
        menu.addItem(stopItem)
        menu.addItem(.separator())
        menu.addItem(withTitle:"退出 AI Desk",action:#selector(quit),keyEquivalent:"q").target = self
        let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        status = item
        item.button?.setAccessibilityLabel("AI Desk")
        item.menu = menu
        let main = NSMenu()
        let appMenu = NSMenu(title:"AI Desk")
        appMenu.addItem(withTitle:"退出 AI Desk",action:#selector(quit),keyEquivalent:"q").target = self
        main.addItem(withTitle:"AI Desk",action:nil,keyEquivalent:"").submenu = appMenu
        let file = NSMenu(title:"窗口")
        file.addItem(withTitle:"关闭工作区窗口", action:#selector(NSWindow.performClose(_:)), keyEquivalent:"w")
        file.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        let full = file.addItem(withTitle:"切换全屏桌面",action:#selector(toggleDesk),keyEquivalent:"f")
        full.keyEquivalentModifierMask = [.command,.control]
        full.target = self
        main.addItem(withTitle:"窗口",action:nil,keyEquivalent:"").submenu = file
        let edit = NSMenu(title:"编辑")
        edit.addItem(withTitle:"撤销",action:Selector(("undo:")),keyEquivalent:"z")
        edit.addItem(withTitle:"重做",action:Selector(("redo:")),keyEquivalent:"Z")
        edit.addItem(.separator())
        edit.addItem(withTitle:"剪切",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        edit.addItem(withTitle:"拷贝",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        edit.addItem(withTitle:"粘贴",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        edit.addItem(withTitle:"全选",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        main.addItem(withTitle:"编辑",action:nil,keyEquivalent:"").submenu = edit
        NSApp.mainMenu = main
        updateBadge()
    }

    func menuWillOpen(_ menu: NSMenu) { updateBadge() }

    private func updateBadge() {
        let working = model.items.filter { $0.state == "running" }.count
        let busy = !model.paused && working > 0
        let symbol = model.paused ? "pause.circle.fill" : (busy ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
        status?.button?.image = NSImage(systemSymbolName:symbol,accessibilityDescription:"AI Desk")
        status?.button?.title = busy ? " \(working)" : ""
        infoItem.title = model.paused ? "AI Desk · 已全部暂停" : "AI Desk · \(working) 个任务运行中"
        status?.button?.toolTip = infoItem.title
        deskItem.title = model.isFullScreen ? "前往 AI 桌面" : "新开全屏桌面"
        stopItem.title = model.paused ? "解除全局暂停" : "暂停全部任务"
        if busy && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiatedAllowingIdleSystemSleep],reason:"AI Desk 正在执行后台任务")
        } else if !busy, let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
    }

    // Constructing a view is separate from ordering the window. No IPC path
    // ever calls showPanel or any of the Space transitions below.
    func buildPanel() -> NSWindow {
        if let panel { return panel }
        model.hasPanel = true
        let w = DeskPanel(contentRect:NSRect(x:0,y:0,width:1160,height:740),
                        styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],
                        backing:.buffered,defer:false)
        w.title = "AI Desk"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isRestorable = false
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentMinSize = NSSize(width:920,height:610)
        w.appearance = NSAppearance(named:.aqua)
        w.delegate = self
        let host = NSHostingView(rootView:DesktopView(model:model))
        host.sizingOptions = []
        w.contentView = host
        w.center()
        panel = w
        return w
    }

    @objc private func showPanel() {
        guard !Settings.testing else { return }
        let w = buildPanel()
        if w.isMiniaturized { w.deminiaturize(nil) }
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }
    @objc private func openChromeSetup() { ChromeSetup.open() }
    @objc private func pauseAll() { model.togglePauseAll() }
    @objc private func goToDesk() {
        showPanel()
        guard let panel, !transitioning, !model.isFullScreen, !panel.styleMask.contains(.fullScreen) else { return }
        pendingDesk = true
        enterDeskWhenReady()
    }
    func windowDidBecomeKey(_ notification: Notification) { enterDeskWhenReady() }
    private func enterDeskWhenReady() {
        // App activation and key-window delivery can arrive in either order.
        guard pendingDesk else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingDesk, let panel = self.panel,
                  NSApp.isActive, panel.isKeyWindow, panel.isVisible, !panel.isMiniaturized else { return }
            self.pendingDesk = false
            guard !self.model.isFullScreen, !panel.styleMask.contains(.fullScreen) else { return }
            self.toggleDesk()
        }
    }
    @objc private func toggleDesk() {
        pendingDesk = false
        guard let panel, !Settings.testing, !transitioning, NSApp.isActive, panel.isKeyWindow,
              model.isFullScreen == panel.styleMask.contains(.fullScreen) else { return }
        transitioning = true
        panel.toggleFullScreen(nil)
    }
    func windowWillEnterFullScreen(_ notification: Notification) { transitioning = true }
    func windowWillExitFullScreen(_ notification: Notification) { transitioning = true }
    func windowDidEnterFullScreen(_ notification: Notification) { setFull(true) }
    func windowDidExitFullScreen(_ notification: Notification) { setFull(false) }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        setFull(false)
        model.message = "系统未进入全屏。你可以使用窗口左上角的绿色按钮再试。"
    }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { setFull(true) }
    private func setFull(_ flag: Bool) {
        transitioning = false
        model.isFullScreen = flag
        updateBadge()
    }
    func windowWillClose(_ notification: Notification) {
        pendingDesk = false
        if model.isFullScreen || transitioning { setFull(false) }
    }
    @objc private func quit() {
        requestedQuit = true
        NSApp.terminate(nil)
        requestedQuit = false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let dirty = model.items.filter { $0.note?.dirty == true }.count
        guard !Settings.testing, dirty > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "有 \(dirty) 份未保存的文稿"
        alert.informativeText = "退出将关闭所有任务并丢弃未保存的文稿。可以先接管，再逐份保存。"
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"放弃文稿并退出").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        if requestedQuit && !Settings.testing { try? Data().write(to:root.appendingPathComponent("manual-quit"),options:.atomic) }
        server.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }
}
