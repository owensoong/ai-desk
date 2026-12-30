import AppKit
import ApplicationServices

/// Only user-selected TextEdit documents are supported. This adapter never
/// activates an app or sends input events, menu commands or AXPress.
@MainActor
final class ExternalDesk: NSObject {
    let name: String
    let view: NSView
    var onUserFocus: (() -> Void)?
    private let display: NSTextView
    private let app: NSRunningApplication
    private let axApp: AXUIElement
    private let window: AXUIElement
    private let fixture: Bool
    private var ticket: (ref:String, target:AXUIElement, text:String)?

    private static func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e,key as CFString,&value) == .success else { return nil }
        return value
    }
    private static func children(_ e: AXUIElement, key: String = kAXChildrenAttribute) -> [AXUIElement] {
        attr(e,key) as? [AXUIElement] ?? []
    }
    private static func title(_ e: AXUIElement) -> String { (attr(e,kAXTitleAttribute) as? String ?? "").deskTitle }
    private static func appElement(_ app: NSRunningApplication) -> AXUIElement {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.25)
        return root
    }

    private init(app: NSRunningApplication, axApp: AXUIElement, window: AXUIElement, fixture: Bool) {
        self.app = app
        self.axApp = axApp
        self.window = window
        self.fixture = fixture
        let title = Self.title(window)
        name = title.isEmpty ? "文本编辑" : title
        let text = NSTextView(frame:NSRect(x:0,y:0,width:700,height:460))
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.textContainerInset = NSSize(width:32,height:28)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = .width
        text.textContainer?.widthTracksTextView = true
        text.font = .systemFont(ofSize:16)
        text.string = "已选择「\(name)」。\n\n授权后，AI 读取或修改文稿时会在这里留下最新的纯文本预览。\n你切回「文本编辑」时会自动收回授权。"
        let scroll = NSScrollView(frame:text.frame)
        scroll.hasVerticalScroller = true
        scroll.documentView = text
        display = text
        view = scroll
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self,selector:#selector(active(_:)),name:NSWorkspace.didActivateApplicationNotification,object:nil)
    }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }

    @objc private func active(_ note: Notification) {
        guard let other = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              other.processIdentifier == app.processIdentifier else { return }
        revoke()
        onUserFocus?()
    }

    static func choose(_ callback:@escaping (Result<ExternalDesk?,Error>) -> Void) {
        guard !Settings.testing else { callback(.success(nil)); return }
        guard AXIsProcessTrusted() else {
            let alert = NSAlert()
            alert.messageText = "选择外部窗口需要辅助功能权限"
            alert.informativeText = "仅此功能需要授权。你可在系统设置中手动允许 AI Desk，然后重新选择「文本编辑」窗口。内置的网页和文稿无需这项权限。"
            alert.addButton(withTitle:"暂不使用")
            alert.addButton(withTitle:"打开系统设置")
            if alert.runModal() == .alertSecondButtonReturn,
               let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            callback(.success(nil))
            return
        }
        var options: [(NSRunningApplication,AXUIElement,AXUIElement)] = []
        for app in NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.TextEdit") where !app.isTerminated {
            guard app.bundleURL?.resolvingSymlinksInPath().path == "/System/Applications/TextEdit.app" else { continue }
            let root = appElement(app)
            for w in children(root,key:kAXWindowsAttribute).prefix(32) {
                guard (attr(w,kAXSubroleAttribute) as? String) == kAXStandardWindowSubrole else { continue }
                options.append((app,root,w))
            }
        }
        guard !options.isEmpty else {
            callback(.failure(DeskError("请先在 Mac 的「文本编辑」中打开一份纯文本文稿，再回到这里选择。")))
            return
        }
        let picker = NSPopUpButton(frame:NSRect(x:0,y:0,width:335,height:30),pullsDown:false)
        for (i,v) in options.enumerated() {
            let label = title(v.2)
            picker.addItem(withTitle:"\(i+1) · \(label.isEmpty ? "未命名" : label)")
        }
        let alert = NSAlert()
        alert.messageText = "选择「文本编辑」的窗口"
        alert.informativeText = "请只选择有备份的纯文本。授权后 AI 可读取和改写原文，系统可能自动保存。不会保留富文本格式。若同名窗口无法辨认，请先重命名。"
        alert.accessoryView = picker
        alert.addButton(withTitle:"选择窗口")
        alert.addButton(withTitle:"取消")
        guard alert.runModal() == .alertFirstButtonReturn, options.indices.contains(picker.indexOfSelectedItem) else {
            callback(.success(nil))
            return
        }
        let (app,root,w) = options[picker.indexOfSelectedItem]
        let result = ExternalDesk(app:app,axApp:root,window:w,fixture:false)
        do { try result.check(); callback(.success(result)) } catch { callback(.failure(error)) }
    }

    // Used only by an isolated self-test against its own hidden child.
    static func testChild(_ child: Process) throws -> ExternalDesk {
        guard Settings.testing, Settings.args.contains("--self-test"), child.isRunning,
              child.executableURL?.resolvingSymlinksInPath() == Bundle.main.executableURL?.resolvingSymlinksInPath(),
              let app = NSRunningApplication(processIdentifier:child.processIdentifier) else { throw DeskError("测试窗口不可用") }
        let ax = appElement(app)
        guard let w = children(ax,key:kAXWindowsAttribute).first else { throw DeskError("没有测试 AX 窗口") }
        return ExternalDesk(app:app,axApp:ax,window:w,fixture:true)
    }

    func matches(_ other:ExternalDesk) -> Bool {
        app.processIdentifier == other.app.processIdentifier && CFEqual(window,other.window)
    }
    func revoke() { ticket = nil }

    private var confirmedInBackground: Bool {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier > 0 else { return false }
        return !app.isTerminated && !app.isActive && front.processIdentifier != app.processIdentifier
    }

    func check() throws {
        guard AXIsProcessTrusted(), confirmedInBackground,
              Self.children(axApp,key:kAXWindowsAttribute).contains(where:{ CFEqual($0,window) }),
              let children = Self.attr(window,kAXChildrenAttribute) as? [AXUIElement],
              !children.isEmpty,
              !children.contains(where: { Self.attr($0,kAXRoleAttribute) as? String == kAXSheetRole }),
              confirmedInBackground else {
            revoke()
            throw DeskError("目标已离开后台、原窗口已变化或权限失效。请重新选择窗口。")
        }
    }

    private func field() throws -> (AXUIElement,String) {
        try check()
        var queue = [(window,0)]
        var fields: [AXUIElement] = []
        var count = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while !queue.isEmpty && count < 120 && ProcessInfo.processInfo.systemUptime < deadline {
            let (e,depth) = queue.removeFirst()
            let role = Self.attr(e,kAXRoleAttribute) as? String
            count += 1
            if role == kAXTextAreaRole || (fixture && role == kAXTextFieldRole) {
                guard Self.attr(e,kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else { continue }
                fields.append(e)
            } else if depth < 9 && [kAXWindowRole,kAXGroupRole,kAXScrollAreaRole,kAXSplitGroupRole].contains(role ?? "") {
                queue += Self.children(e).prefix(80).map { ($0,depth+1) }
            }
        }
        guard queue.isEmpty, fields.count == 1, let e = fields.first,
              let text = Self.attr(e,kAXValueAttribute) as? String,
              text.utf8.count <= DeskNote.byteLimit else { throw DeskError("无法准确定位唯一的正文，或原文超过 180 KB。") }
        try check()
        return (e,text)
    }
    func perform(_ op:String, args:JSON) throws -> JSON {
        guard op == "read" || op == "fill" else { throw DeskError("外部文稿只允许 read 和带有最新 ref 的 fill。") }
        let (e,text) = try field()
        if op == "read" {
            let key = UUID().uuidString
            ticket = (key,e,text)
            display.string = text
            return ["text":text,"controls":[["ref":key,"type":"textarea","label":"文本编辑正文"]]]
        }
        defer { revoke() }
        guard let previous = ticket, previous.ref == args.str("ref"),
              CFEqual(previous.target,e), previous.text.utf8.elementsEqual(text.utf8),
              let value = args["value"] as? String, value.utf8.count <= DeskNote.byteLimit else {
            throw DeskError("用户内容或授权已变化，请重新读取。")
        }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(e,kAXValueAttribute as CFString,&settable) == .success, settable.boolValue else {
            throw DeskError("目标编辑器不支持后台写入。")
        }
        try check()
        guard let latest = Self.attr(e,kAXValueAttribute) as? String,
              latest.utf8.elementsEqual(previous.text.utf8), confirmedInBackground else {
            throw DeskError("文稿或前台状态在操作前发生变化，已停止。")
        }
        guard AXUIElementSetAttributeValue(e,kAXValueAttribute as CFString,value as CFString) == .success else {
            throw DeskError("后台写入未能确认，请交还用户检查，切勿重试。")
        }
        let (current,actual) = try field()
        guard CFEqual(current,e), value.utf8.elementsEqual(actual.utf8) else {
            throw DeskError("未能核对写入结果，请交还用户检查，切勿重试。")
        }
        display.string = actual
        return ["applied":true,"length":actual.count]
    }
}
