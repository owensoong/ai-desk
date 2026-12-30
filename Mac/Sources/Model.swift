import AppKit
import SwiftUI
import WebKit
import UniformTypeIdentifiers

@MainActor
final class DeskItem: ObservableObject, Identifiable {
    let id = UUID().uuidString
    let kind: String
    let content: NSView
    let store: WKWebsiteDataStore?
    let web: WebDesk?
    let note: DeskNote?
    let external: ExternalDesk?
    @Published var mode: String
    @Published var title: String { didSet { if oldValue != title { onRetitle?() } } }
    @Published var suffix = ""
    var customTitle = ""
    var onRetitle: (() -> Void)?
    @Published var url = ""
    @Published var client = ""
    @Published var state = "manual" {
        didSet { note?.interactive = state == "manual" }
    }
    @Published var loading = false
    @Published var code = ""
    @Published var grantShared = false
    @Published var grantSite: String?
    @Published var point: CGPoint?
    @Published var lastAction = ""
    @Published var history: [String] = []
    var session: String?
    var revision = 0
    var expires = Date.distantPast
    var busy = false
    var agentCreated = false
    var manualEver = false
    var canCloseFromMCP: Bool { agentCreated && mode == "isolated" && !manualEver && external == nil }
    var grantKey: String { code.replacingOccurrences(of: "-", with: "") }
    var summary: JSON {
        ["id":id,"mode":mode,"kind":kind,"state":state,"title":title,
         "url":url.safeURL == "desk:home" && web == nil ? "" : url.safeURL, "loading":loading]
    }

    init(kind: String, mode: String, title: String, store: WKWebsiteDataStore? = nil, external: ExternalDesk? = nil) {
        self.kind = kind
        self.mode = mode
        self.store = store
        self.external = external
        self.title = title.isEmpty ? (kind == "note" ? "未命名文稿" : "新窗口") : title
        customTitle = title
        var wd: WebDesk?
        var nd: DeskNote?
        if let store {
            let w = WebDesk(store: store)
            wd = w
            content = w.view
        } else if let external {
            content = external.view
        } else {
            let n = DeskNote()
            nd = n
            content = n.view
        }
        web = wd
        note = nd
        web?.changed = { [weak self] in
            guard let self, let view = self.web?.view else { return }
            if self.customTitle.isEmpty, let label = view.title?.deskTitle, !label.isEmpty, self.title != label { self.title = label }
            self.loading = view.isLoading
            if let src = view.url?.absoluteString { self.url = src.safeURL }
            if !self.code.isEmpty, let site = self.grantSite,
               view.isLoading || WebDesk.origin(view.url?.absoluteString ?? "") != site {
                self.invalidate()
                self.log("页面发生导航，请重新授权")
            }
        }
        web?.onPoint = { [weak self] p in self?.point = p }
        note?.changed = { [weak self] in self?.objectWillChange.send() }
    }

    func log(_ line: String) {
        lastAction = line
        history.insert(line, at: 0)
        if history.count > 18 { history.removeLast() }
    }

    func invalidate() {
        revision &+= 1
        code = ""
        grantSite = nil
        expires = .distantPast
        point = nil
        web?.invalidateReferences()
        external?.revoke()
    }
}

@MainActor
final class DeskModel: ObservableObject {
    @Published var items: [DeskItem] = []
    @Published var selectedID: String?
    @Published var paused = false
    @Published var overview = false
    @Published var showPointer = true {
        didSet { if !Settings.testing { UserDefaults.standard.set(showPointer,forKey:"pointer") } }
    }
    @Published var message = ""
    @Published var isFullScreen = false
    @Published var clients: [String] = []
    var selected: DeskItem? { items.first(where: { $0.id == selectedID }) }
    var fullscreenAction: (() -> Void)?
    var badgeAction: (() -> Void)?
    var didSelect: (() -> Void)?
    var hasPanel = false
    private var failedAttempts: [Date] = []
    private var persistent: WKWebsiteDataStore?
    private var pauseFile: URL? { try? Settings.workDir().appendingPathComponent("paused") }

    init() {
        if let url = pauseFile { paused = FileManager.default.fileExists(atPath:url.path) }
        if !Settings.testing, let value = UserDefaults.standard.object(forKey:"pointer") as? Bool { showPointer = value }
    }
    private var sharedStore: WKWebsiteDataStore {
        if let persistent { return persistent }
        let new: WKWebsiteDataStore = Settings.testing ? .nonPersistent() : .default()
        persistent = new
        return new
    }

    func item(_ id: String) -> DeskItem? { items.first { $0.id == id } }
    func select(_ item: DeskItem) {
        guard items.contains(where: { $0 === item }) else { return }
        overview = false
        selectedID = item.id
        message = ""
        didSelect?()
    }

    func refresh() {
        objectWillChange.send()
        badgeAction?()
    }
    func clearMessage() { message = "" }
    func toggleFullscreen() { fullscreenAction?() }

    private func refreshNames() {
        for group in Dictionary(grouping:items,by:{ $0.title }).values {
            for (i,it) in group.enumerated() {
                let suffix = group.count > 1 ? "  ·  \(i+1)" : ""
                if it.suffix != suffix { it.suffix = suffix }
            }
        }
    }

    private func add(_ item: DeskItem, userSelected: Bool) throws {
        guard items.count < 24 else { throw DeskError("已打开 24 个窗口，请先关闭不用的窗口。") }
        items.append(item)
        item.onRetitle = { [weak self] in self?.refreshNames() }
        refreshNames()
        if userSelected { select(item) }
        else if selected == nil && !hasPanel { selectedID = item.id }
        refresh()
    }
    private func make(kind: String, mode: String, store: WKWebsiteDataStore?, url: String, title: String) throws -> DeskItem {
        guard ["note","browser"].contains(kind) else { throw DeskError("仅能新建 browser 或 note。") }
        let it = DeskItem(kind:kind,mode:mode,title:title.deskTitle,store:kind == "browser" ? (store ?? .nonPersistent()) : nil)
        if let web = it.web {
            let initial = url.trimmed.isEmpty ? "desk:home" : url.trimmed
            it.url = initial.safeURL
            try web.load(initial)
            it.loading = web.view.isLoading
        }
        return it
    }

    func newWindow(kind: String, shared: Bool, url: String) {
        do {
            let it = try make(kind:kind,mode:shared ? "shared" : "isolated",
                              store:kind=="browser" && shared ? sharedStore : nil,url:url,title:"")
            try add(it, userSelected:true)
            it.log("由你打开")
        } catch { message = error.localizedDescription }
    }

    func chooseNative() {
        ExternalDesk.choose { [weak self] choice in
            guard let self else { return }
            do {
                guard let target = try choice.get() else { return }
                if let existing = self.items.first(where:{ $0.external?.matches(target) == true }) {
                    self.select(existing)
                    return
                }
                let it = DeskItem(kind:"native",mode:"resume",title:target.name,external:target)
                target.onUserFocus = { [weak self, weak it] in
                    guard let self, let it, it.session != nil || !it.code.isEmpty else { return }
                    self.claim(it)
                    it.log("你回到了文本编辑，已自动接管")
                }
                try self.add(it,userSelected:true)
                it.log("已绑定指定窗口，等待你授权")
            } catch { self.message = error.localizedDescription }
        }
    }

    func cloneNote(_ item: DeskItem) {
        guard self.item(item.id) === item, item.state == "manual", item.code.isEmpty else { return }
        do {
            let text: String
            if let document = item.note { text = try document.perform("read",text:"").str("text") }
            else if let original = item.external {
                defer { original.revoke() }
                text = try original.perform("read",args:[:]).str("text")
            } else { return }
            let draft = DeskItem(kind:"note",mode:"isolated",title:String(item.title.prefix(74)) + " · 副本")
            _ = try draft.note?.perform("write",text:text)
            try add(draft,userSelected:true)
            draft.log("已另开副本，原文稿保留")
        } catch { message = error.localizedDescription }
    }

    /// Finder drops are always human initiated. Never execute the dragged file.
    func acceptDrop(url: URL) {
        if !url.isFileURL {
            guard let scheme = url.scheme?.lowercased(), ["http","https"].contains(scheme) else {
                message = "仅可拖入网页链接、纯文本文稿或「文本编辑」应用。"; return
            }
            newWindow(kind:"browser",shared:false,url:url.absoluteString)
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = url.resolvingSymlinksInPath()
        if file.path == "/System/Applications/TextEdit.app" { chooseNative(); return }
        guard ["txt","md","markdown","log","csv","tsv"].contains(file.pathExtension.lowercased()) else {
            message = "支持拖入网页链接、纯文本文件或「文本编辑」应用。其他软件不会自动启动。"; return
        }
        do {
            let draft = DeskItem(kind:"note",mode:"isolated",title:file.lastPathComponent.deskTitle)
            try draft.note?.load(file)
            try add(draft,userSelected:true)
            draft.log("已打开文件副本，未修改原件")
        } catch { message = error.localizedDescription }
    }

    func noteFile(_ item: DeskItem, save: Bool) {
        guard item.state=="manual", let note = item.note, let window = NSApp.keyWindow else { return }
        cancelGrant(item)
        let panel: NSSavePanel = save ? NSSavePanel() : NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        if save { panel.nameFieldStringValue = "\(item.title).txt" }
        panel.beginSheetModal(for: window) { [weak self, weak item] reply in
            guard let self, let item, self.item(item.id) === item, reply == .OK, let url = panel.url, item.state == "manual" else { return }
            do {
                if save {
                    try note.save(url)
                    item.title = url.lastPathComponent.deskTitle
                    item.log("已保存到文件")
                } else {
                    let dest = (note.dirty || !note.value.isEmpty) ? DeskItem(kind:"note",mode:"isolated",title:"") : item
                    try dest.note?.load(url)
                    dest.title = url.lastPathComponent.deskTitle
                    if dest !== item { try self.add(dest, userSelected:true) }
                    dest.log("已打开副本")
                }
            } catch { self.message = error.localizedDescription }
        }
    }

    func claim(_ item: DeskItem) {
        item.invalidate()
        let interrupted = item.web?.suspendControl(releasing:true) == true
        item.session = nil
        item.client = ""
        item.manualEver = true
        item.state = "manual"
        item.log("你已接管，原授权已失效")
        if interrupted && selected === item {
            message = "已停止正在加载的页面。请确认现有内容，必要时在地址栏重新打开。"
        }
        refresh()
    }

    func grant(_ item: DeskItem, shared: Bool) {
        guard !paused, item.state == "manual", self.item(item.id) === item, !item.busy,
              !shared || item.web != nil else {
            message = "请先解除暂停，待当前操作结束后再授权。"
            return
        }
        let raw = deskCode()
        item.invalidate()
        if item.note?.isComposing == true {
            message = "请完成输入法选词后再交给 AI。"
            return
        }
        if let ext = item.external {
            do { try ext.check() } catch { message = error.localizedDescription; return }
        }
        if let w = item.web {
            guard !w.view.isLoading, let origin = WebDesk.origin(w.view.url?.absoluteString ?? "") else {
                message = "页面尚未就绪，请等待加载完成后再授权。"
                return
            }
            item.grantSite = origin
        }
        item.grantShared = shared
        item.expires = Date().addingTimeInterval(300)
        item.code = raw.prefix(5) + "-" + raw.suffix(5)
        item.log(shared ? "等待在同一环境另开网页" : "等待接手这个窗口")
        let expected = item.code
        DispatchQueue.main.asyncAfter(deadline:.now()+300) { [weak item] in
            if let item, item.code == expected {
                item.invalidate()
                item.log("授权码已过期")
            }
        }
    }
    func cancelGrant(_ item: DeskItem) {
        if !item.code.isEmpty { item.invalidate(); item.log("已撤销授权码") }
    }
    func togglePause(_ item: DeskItem) {
        guard item.session != nil, item.state != "manual" else { return }
        if paused { message = "请先解除全局暂停。"; return }
        if item.state == "paused" && item.busy { message = "上一步还在停止，请稍后继续。"; return }
        item.invalidate()
        if item.state == "running" { item.web?.suspendControl(releasing:false) }
        else { item.web?.continueControl() }
        item.state = item.state == "running" ? "paused" : "running"
        item.log(item.state == "paused" ? "已暂停" : "已允许继续")
        refresh()
    }

    func togglePauseAll() {
        if paused && items.contains(where: { $0.busy }) {
            message = "操作还在停止，请稍后解除暂停。"
            return
        }
        paused.toggle()
        do {
            if let url = pauseFile {
                if paused { try Data().write(to:url,options:.atomic) }
                else if FileManager.default.fileExists(atPath:url.path) { try FileManager.default.removeItem(at:url) }
            }
        } catch { message = "本次开关已生效，但无法记住重启后的暂停状态。" }
        if paused {
            for it in items {
                it.invalidate()
                if it.state == "running" {
                    it.web?.suspendControl(releasing:false)
                    it.log("全部任务已暂停")
                }
            }
        } else {
            for it in items where it.state == "running" {
                it.web?.continueControl()
                it.log("已解除全局暂停")
            }
        }
        refresh()
    }

    func navigate(_ item: DeskItem, url: String) {
        guard let web = item.web, item.state == "manual", !item.busy else { return }
        web.continueControl()
        cancelGrant(item)
        var destination = url.trimmed
        if !destination.isEmpty && destination != "desk:home" && !destination.contains("://") { destination = "https://" + destination }
        do { try web.load(destination.isEmpty ? "desk:home" : destination) } catch { message = error.localizedDescription }
    }
    func history(_ item: DeskItem, op: String) {
        guard let web = item.web, item.state == "manual", !item.busy else { return }
        web.continueControl()
        cancelGrant(item)
        switch op {
        case "back": web.view.goBack()
        case "forward": web.view.goForward()
        case "reload": if item.url == "desk:home" { navigate(item,url:"desk:home") } else { web.view.reload() }
        default: break
        }
    }

    func close(_ item: DeskItem) {
        if item.note?.dirty == true, let window = NSApp.keyWindow {
            claim(item)
            let alert = NSAlert()
            alert.messageText = "关闭未保存的文稿？"
            alert.informativeText = "关闭后无法恢复「\(item.title)」的内容。"
            alert.addButton(withTitle:"取消")
            alert.addButton(withTitle:"放弃并关闭").hasDestructiveAction = true
            alert.beginSheetModal(for:window) { [weak self] answer in
                if answer == .alertSecondButtonReturn { self?.discard(item) }
            }
        } else { discard(item) }
    }

    func discard(_ item: DeskItem) {
        item.invalidate()
        item.web?.view.stopLoading()
        items.removeAll { $0 === item }
        refreshNames()
        if items.count < 2 { overview = false }
        if selectedID == item.id { selectedID = items.last?.id }
        refresh()
    }

    private func redeem(_ q: JSON, shared: Bool) throws -> (DeskItem, String?) {
        let now = Date()
        failedAttempts = failedAttempts.filter { now.timeIntervalSince($0) < 60 }
        guard failedAttempts.count < 10 else { throw DeskError("授权尝试过多，请稍后再试。") }
        let key = q.str("code").trimmed.replacingOccurrences(of:"-",with:"").uppercased()
        guard key.count == 10, let ticket = items.first(where: {
            $0.state == "manual" && $0.grantKey == key && $0.expires > now && $0.grantShared == shared
        }) else {
            failedAttempts.append(now)
            throw DeskError("需要用户在 AI Desk 生成的对应一次性授权码，或授权已失效。")
        }
        guard !ticket.busy else { throw DeskError("目标正忙，请稍后重试。") }
        if !shared, ticket.content.window?.isKeyWindow == true, let focus = ticket.content.window?.firstResponder as? NSView,
           focus === ticket.content || focus.isDescendant(of:ticket.content) {
            throw DeskError("用户仍在这个窗口输入，请等待用户移开焦点。")
        }
        if ticket.note?.isComposing == true {
            ticket.invalidate()
            throw DeskError("用户正在组词，本次授权已撤销。")
        }
        if let ext = ticket.external {
            do { try ext.check() }
            catch { ticket.invalidate(); throw error }
        }
        let site = ticket.grantSite
        if let web = ticket.web {
            guard let site, !web.view.isLoading, WebDesk.origin(web.view.url?.absoluteString ?? "") == site else {
                ticket.invalidate()
                throw DeskError("页面已变化，请重新授权。")
            }
            if shared && !q.str("url").isEmpty && WebDesk.origin(q.str("url")) != site {
                throw DeskError("同一登录只允许另开已授权网站，省略 url 可进入该网站首页。")
            }
        }
        ticket.invalidate()
        return (ticket,site)
    }

    private func attach(_ q: JSON, session: String, client: String) throws -> JSON {
        let mode = q.str("mode","isolated")
        let kind = q.str("kind","browser")
        let it: DeskItem
        let isNew = mode != "resume"
        guard !isNew || items.count < 24 else { throw DeskError("窗口数量达到上限。") }
        switch mode {
        case "isolated":
            it = try make(kind:kind,mode:mode,store:nil,url:q.str("url"),title:q.str("title"))
        case "shared":
            guard kind == "browser" else { throw DeskError("共用登录仅适用于浏览器。") }
            let (owner,origin) = try redeem(q,shared:true)
            guard let store = owner.store, let origin else { throw DeskError("此窗口没有可共享的浏览器环境。") }
            let target = q.str("url").isEmpty ? origin : q.str("url")
            it = DeskItem(kind:"browser",mode:mode,title:q.str("title").deskTitle,store:store)
            it.web?.permittedOrigin = origin
            try it.web?.load(target)
            it.url = target.safeURL
            it.loading = it.web?.view.isLoading ?? false
            owner.log("已授权 \(client) 在同一环境使用新窗口")
        case "resume":
            let (target, origin) = try redeem(q,shared:false)
            it = target
            it.web?.continueControl()
            it.web?.permittedOrigin = origin
            it.mode = "resume"
        default: throw DeskError("未知操作模式。")
        }
        it.session = session
        it.client = client
        it.state = "running"
        if isNew {
            it.agentCreated = true
            try add(it,userSelected:false)
        }
        it.log("\(client) 已接入")
        refresh()
        return it.summary
    }

    func handle(_ q: JSON) async -> JSON {
        let action = q.str("action"), session = q.str("session")
        guard !session.isEmpty, session.count <= 100 else { return .rejected("缺少会话标识。") }
        let client = String(q.str("client","MCP").deskTitle.prefix(32))
        if !clients.contains(client) && clients.count < 8 { clients.append(client) }
        if action == "disconnect" {
            for it in items where it.session == session {
                claim(it)
                it.log("\(client) 会话结束，已交还给你")
            }
            return ["ok":true]
        }
        if action == "status" {
            return ["ok":true, "paused":paused,"windows":items.filter { $0.session == session }.map(\.summary),
                    "grant":"For shared or resume use a one-time code from the user in AI Desk. Never guess codes."]
        }
        guard !paused else { return .rejected("已全局暂停，仅用户可以继续。") }
        do {
            if action == "open" {
                var result = try attach(q,session:session,client:client)
                result["ok"] = true
                return result
            }
            guard let it = item(q.str("id")), it.session == session else {
                throw DeskError("无权操作该窗口，或用户已接管。")
            }
            guard it.state == "running" else { throw DeskError("用户已暂停此窗口。") }
            if action == "pause" { togglePause(it); return ["ok":true, "state":it.state] }
            guard !it.busy else { throw DeskError("有操作未完成，请稍后再试。") }
            if action == "close" {
                guard it.canCloseFromMCP else { throw DeskError("仅能关闭此会话新建且未交还的独立窗口。") }
                discard(it)
                return ["ok":true]
            }
            guard action == "read" || action == "act" else { throw DeskError("未知指令。") }
            let op = action == "read" ? "read" : q.str("op")
            guard q.str("value").utf8.count <= 180_000 else { throw DeskError("输入过长。") }
            if ["write","fill","append","select"].contains(op) && q["value"] as? String == nil { throw DeskError("缺少 value。") }
            it.busy = true
            defer { it.busy = false }
            let version = it.revision
            let allowed: () -> Bool = { [weak self, weak it] in
                guard let self, let it else { return false }
                return !self.paused && it.revision == version && it.session == session && it.state == "running" && self.item(it.id) === it
            }
            var result: JSON
            if let web = it.web {
                result = try await web.perform(op,args:q,allowed:allowed)
            } else if let note = it.note {
                result = try note.perform(op,text:q.str("value"))
            } else if let external = it.external {
                do { result = try external.perform(op,args:q) }
                catch {
                    claim(it)
                    it.log("未能确认外部文稿状态，已收回授权")
                    throw error
                }
            } else { throw DeskError("窗口已不可用。") }
            guard allowed() else { throw DeskError("执行期间授权已改变，结果未知。请勿自动重试。") }
            let names = ["click":"点击控件","read":"查看内容","fill":"填写文本","append":"续写文稿","write":"写入文稿","select":"选择选项","scroll":"滚动","back":"后退","forward":"前进","reload":"重新载入","navigate":"打开网页"]
            it.log("\(client) · \(names[op] ?? "操作")")
            result["ok"] = true
            result["id"] = it.id
            return result
        } catch { return .rejected(error.localizedDescription) }
    }
}
