import AppKit
import WebKit
import ApplicationServices
import Darwin

/// This private fixture never orders its panel on screen. The parent must use
/// the same public Accessibility operations as the production adapter.
@MainActor
private final class FixturePanel: NSPanel {
    let editor = NSTextView(frame: NSRect(x:0,y:0,width:250,height:80))
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { NSAccessibility.unignoredChildren(from:[editor]) }
    static func make() -> FixturePanel {
        let w = FixturePanel(contentRect:NSRect(x:-45000,y:-45000,width:280,height:100),
                             styleMask:[.titled,.nonactivatingPanel], backing:.buffered,defer:false)
        w.title = "AI Desk fixture"
        w.isReleasedWhenClosed = false
        w.alphaValue = 0
        w.ignoresMouseEvents = true
        w.hasShadow = false
        w.setAccessibilityIdentifier(UUID().uuidString)
        w.editor.isRichText = false
        w.editor.string = "未保存的草稿"
        w.contentView?.addSubview(w.editor)
        return w
    }
}
@MainActor
private final class FixtureApp: NSApplication {
    var pane: FixturePanel?
    override func accessibilityWindows() -> [Any]? { pane.map{[$0]} ?? [] }
    override func accessibilityChildren() -> [Any]? { accessibilityWindows() }
}

@MainActor
enum DeskTests {
    static func runFixture() -> Never {
        guard Settings.testing, let app = FixtureApp.shared as? FixtureApp else { exit(2) }
        if app.activationPolicy() != .accessory { _ = app.setActivationPolicy(.accessory) }
        guard app.activationPolicy() == .accessory else { exit(2) }
        alarm(25)
        let parent = getppid()
        app.pane = .make()
        let source = DispatchSource.makeReadSource(fileDescriptor:STDIN_FILENO,queue:.main)
        source.setEventHandler {
            var c: UInt8 = 0
            guard read(STDIN_FILENO,&c,1) == 1, c != 113 else { exit(0) }
            if c == 114 { app.pane?.close(); app.pane = .make() }
            if c == 101 { app.pane?.editor.string = "已由用户改写" }
            guard let w = app.pane, !w.isVisible, !app.isActive, app.keyWindow == nil else { exit(4) }
            Settings.emit(["text":w.editor.string,"visible":w.isVisible])
        }
        source.resume()
        let timer = Timer.scheduledTimer(withTimeInterval:0.25,repeats:true) { _ in
            if getppid() != parent { exit(0) }
        }
        withExtendedLifetime((timer,source)) { app.run() }
        exit(0)
    }
    static func expect(_ valid: Bool, _ reason: String) throws {
        guard valid else { throw DeskError("自检未通过 · " + reason) }
    }
    static func ref(_ result:JSON,_ id:String? = nil) throws -> String {
        let fields = result["controls"] as? [JSON] ?? []
        guard let r = fields.first(where:{id == nil || $0.str("id") == id})?.str("ref"), !r.isEmpty else {
            throw DeskError("找不到测试控件 \(id ?? "AX") \(result.str("error"))")
        }
        return r
    }
    static func external(_ app:AppDelegate) async throws -> JSON {
        guard AXIsProcessTrusted() else { return ["tested":false,"reason":"no_accessibility_permission"] }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--native-fixture","--test-root",app.root.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        func state(_ symbol:String) throws -> String {
            let h = output.fileHandleForReading
            try input.fileHandleForWriting.write(contentsOf:Data(symbol.utf8))
            var event = pollfd(fd:h.fileDescriptor,events:Int16(POLLIN),revents:0)
            guard poll(&event,1,4000) > 0,
                  let object = try JSONSerialization.jsonObject(with:h.availableData) as? JSON,
                  object["visible"] as? Bool == false else { throw DeskError("测试子进程未就绪") }
            return object.str("text")
        }
        try expect(try state("?") == "未保存的草稿","初始原生文稿")
        let target = try ExternalDesk.testChild(process)
        let model = app.model
        let it = DeskItem(kind:"native",mode:"resume",title:target.name,external:target)
        model.items.append(it)
        defer { model.discard(it) }
        model.cloneNote(it)
        guard let copy = model.selected, copy.note?.value == "未保存的草稿" else { throw DeskError("外部文稿副本未建立") }
        _ = try copy.note?.perform("append",text:"写在副本中")
        try expect(try state("?") == "未保存的草稿","外部原文稿被误写")
        model.discard(copy)
        model.grant(it,shared:false)
        let s = UUID().uuidString
        let open = await model.handle(["action":"open","mode":"resume","code":it.code,"session":s])
        try expect(open.str("id") == it.id,"窗口授权 · " + open.str("error"))
        let before = await model.handle(["action":"read","id":it.id,"session":s])
        let key = try ref(before)
        let edit = await model.handle(["action":"act","op":"fill","value":"测试中文 · AX","ref":key,"session":s,"id":it.id])
        try expect(edit["applied"] as? Bool == true && (try state("?")) == "测试中文 · AX","AX 跨进程写入 · " + edit.str("error"))
        let old = try ref(await model.handle(["action":"read","id":it.id,"session":s]))
        _ = try state("e")
        let stale = await model.handle(["action":"act","op":"fill","value":"不应生效","ref":old,"session":s,"id":it.id])
        try expect(stale["ok"] as? Bool == false && (try state("?")) == "已由用户改写","人工编辑后拒绝覆盖")
        try expect(it.state == "manual" && it.session == nil,"原文变化后须撤销整个连接")
        let lost = await model.handle(["action":"read","id":it.id,"session":s])
        try expect(lost["ok"] as? Bool == false,"失去授权的会话不能重读")
        model.grant(it,shared:false)
        let fresh = await model.handle(["action":"open","mode":"resume","code":it.code,"session":s])
        try expect(fresh["ok"] as? Bool == true,"主动交还后可继续")
        _ = try state("r")
        let swapped = await model.handle(["action":"read","id":it.id,"session":s])
        try expect(swapped["ok"] as? Bool == false && it.session == nil,"拒绝同名替换的窗口并收回会话")
        model.grant(it,shared:false)
        try expect(it.code.isEmpty,"不可为已关闭的原生窗口重新发码")
        return ["tested":true,"cross_process":true,"clone_left_original":true,"changed_text_denied":true,"replaced_window_denied":true,"session_revoked":true,"pid":process.processIdentifier]
    }

    static func capture(_ name:String, window:NSWindow, root:URL) async throws {
        guard Settings.args.contains("--render") else { return }
        try await Task.sleep(for:.milliseconds(220))
        guard let view = window.contentView, !window.isVisible else { throw DeskError("不可在前台截图") }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds) else { throw DeskError("离屏缓存不可用") }
        view.cacheDisplay(in:view.bounds,to:bitmap)
        guard let data = bitmap.representation(using:.png,properties:[:]) else { throw DeskError("图片不可用") }
        try data.write(to:root.appendingPathComponent(name+".png"),options:.atomic)
    }

    static func run(_ app:AppDelegate) async throws -> JSON {
        guard Settings.testing else { throw DeskError("自检仅允许在沙箱执行") }
        let model = app.model
        let window = app.buildPanel()
        try expect(!window.isVisible && window.collectionBehavior.contains(.fullScreenPrimary),"未显示窗口及全屏空间属性")
        try await capture("start",window:window,root:app.root)
        let a = UUID().uuidString, b = UUID().uuidString
        var count = 0, denied = 0
        @discardableResult
        func send(_ payload:JSON, _ s:String, deny:Bool = false) async throws -> JSON {
            var args = payload
            args["session"] = s
            args["client"] = s == a ? "Codex" : "Claude"
            let r = await model.handle(args)
            count += 1
            if deny { denied += 1 }
            try expect((r["ok"] as? Bool) == !deny, "请求 #\(count) " + args.str("action") + " " + r.str("error"))
            return r
        }
        @discardableResult
        func operation(_ it:DeskItem,_ op:String,_ key:String,_ value:String,_ s:String,deny:Bool = false) async throws -> JSON {
            try await send(["action":"act","op":op,"id":it.id,"ref":key,"value":value],s,deny:deny)
        }
        func snapshot(_ it:DeskItem,_ s:String) async throws -> JSON { try await send(["action":"read","id":it.id],s) }
        func pageValue(_ it: DeskItem, _ script:String) async throws -> String {
            guard let w = it.web else { throw DeskError("测试网页不存在") }
            _ = try await w.perform("read",args:[:],allowed:{true})
            let value = try await w.view.evaluateJavaScript(script)
            return value as? String ?? ""
        }
        let open = try await send(["action":"open","mode":"isolated","kind":"browser","title":"旅行计划"],a)
        guard let isolated = model.item(open.str("id")), let isolatedStore = isolated.store else { throw DeskError("独立窗口未建立") }
        try expect(model.selectedID == nil,"新任务不得替换已打开的创建页草稿")
        model.select(isolated)
        let first = try await snapshot(isolated,a)
        let ref1 = try ref(first,"topic")
        try await operation(isolated,"fill",ref1,"杭州 · 西湖漫步",a)
        try await operation(isolated,"select",try ref(try await snapshot(isolated,a),"duration"),"day",a)
        try await operation(isolated,"click",try ref(try await snapshot(isolated,a),"submit"),"",a)
        try expect(try await snapshot(isolated,a).str("text").contains("杭州 · 西湖漫步"),"网页填表")
        try expect(isolated.point != nil && isolatedStore.isPersistent == false,"独立临时环境与专用指针")
        try await capture("browser",window:window,root:app.root)
        model.togglePause(isolated)
        try await send(["action":"read","id":isolated.id],a,deny:true)
        model.togglePause(isolated)
        try await operation(isolated,"fill",ref1,"过期",a,deny:true)
        model.newWindow(kind:"browser",shared:true,url:"desk:home")
        guard let owner = model.selected, let store = owner.store, owner !== isolated else { throw DeskError("新建登录窗口失败") }
        let mark = UUID().uuidString
        guard let cookie = HTTPCookie(properties:[.domain:"aidesk.invalid",.path:"/",.name:"synthetic",.value:mark]) else { throw DeskError("测试标记失败") }
        await store.httpCookieStore.setCookie(cookie)
        let draft = try await pageValue(owner,"document.getElementById('topic').value = '原有草稿'")
        try expect(draft == "原有草稿","用户模拟草稿")
        model.grant(owner,shared:true)
        let key = owner.code
        try expect(!key.isEmpty,"申请另开窗口")
        try await send(["action":"open","mode":"resume","code":key],a,deny:true)
        let other = try await send(["action":"open","mode":"shared","kind":"browser","code":key],b)
        guard let shared = model.item(other.str("id")), let sharedStore = shared.store else { throw DeskError("共享窗口未建立") }
        try expect(shared !== owner && model.selected === owner && owner.state == "manual","沿用登录保留原窗口")
        let original = await sharedStore.httpCookieStore.allCookies()
        let independent = await isolatedStore.httpCookieStore.allCookies()
        try expect(original.contains(where:{$0.value == mark}) && independent.allSatisfy({$0.value != mark}),"会话登录隔离")
        try await send(["action":"open","mode":"shared","code":key],a,deny:true)
        try await operation(shared,"fill",try ref(try await snapshot(shared,b),"topic"),"分身草稿",b)
        try expect(try await pageValue(owner,"document.getElementById('topic').value") == "原有草稿","共用登录未覆盖原草稿")
        try await send(["action":"close","id":shared.id],b,deny:true)
        model.grant(owner,shared:false)
        owner.expires = Date.distantPast
        try await send(["action":"open","mode":"resume","code":owner.code],a,deny:true)
        model.grant(owner,shared:false)
        let restored = try await send(["action":"open","mode":"resume","code":owner.code],a)
        try expect(restored.str("id") == owner.id,"按窗口续接")
        try await operation(owner,"click",try ref(try await snapshot(owner,a),"submit"),"",a)
        try expect(try await snapshot(owner,a).str("text").contains("原有草稿"),"接续未提交的原始表单")
        let abandoned = try ref(try await snapshot(owner,a),"topic")
        model.claim(owner)
        try await send(["action":"read","id":owner.id],a,deny:true)
        model.grant(owner,shared:false)
        try await send(["action":"open","mode":"resume","code":owner.code],b)
        try await operation(owner,"fill",abandoned,"不能串用引用",b,deny:true)
        model.togglePauseAll()
        try await send(["action":"open","mode":"isolated","kind":"note"],a,deny:true)
        try await send(["action":"read","id":shared.id],b,deny:true)
        model.togglePauseAll()
        try await send(["action":"disconnect"],b)
        try expect(owner.state == "manual" && shared.state == "manual" && isolated.state == "running","断开只交还对应窗口")
        model.newWindow(kind:"note",shared:false,url:"")
        guard let note = model.selected, let document = note.note else { throw DeskError("文稿未建立") }
        _ = try document.perform("write",text:"早上好")
        model.grant(note,shared:false)
        try await send(["action":"open","mode":"resume","code":note.code],a)
        try await operation(note,"append","","，这是一份只在本机编辑的文稿。",a)
        try expect(try await snapshot(note,a).str("text").hasPrefix("早上好，"),"续写原文稿")
        try await send(["action":"close","id":note.id],a,deny:true)
        try await Task.sleep(for:.milliseconds(110))
        guard let editor = document.view.documentView as? NSTextView, editor.window === window else { throw DeskError("编辑器未挂入当前视图") }
        try expect(!window.makeFirstResponder(editor) && window.firstResponder !== editor,"AI 文稿不得获得输入焦点")
        try await capture("note",window:window,root:app.root)
        model.claim(note)
        try await Task.sleep(for:.milliseconds(100))
        try expect(window.makeFirstResponder(editor) && window.firstResponder === editor,"用户接管后可编辑")
        let baseline = editor.string
        let atEnd = NSRange(location:baseline.utf16.count,length:0)
        editor.setSelectedRange(atEnd)
        editor.setMarkedText("zhong",selectedRange:NSRange(location:5,length:0),replacementRange:atEnd)
        try expect(editor.hasMarkedText() && document.isComposing,"AppKit 组词区")
        model.grant(note,shared:false)
        try expect(note.code.isEmpty,"组词时不得交接")
        model.clearMessage()
        let newly = try await send(["action":"open","mode":"isolated","kind":"note","title":"另一个后台任务"],b)
        try await send(["action":"act","id":newly.str("id"),"op":"write","value":"独立后台输入"],b)
        try expect(model.selected === note && window.firstResponder === editor && !editor.string.contains("独立后台输入"),"新任务不能移动手动输入焦点或串写")
        try expect(editor.hasMarkedText() && editor.string == baseline + "zhong","后台操作不得打断组词")
        editor.insertText("中",replacementRange:editor.markedRange())
        try expect(!editor.hasMarkedText() && editor.string == baseline + "中","原编辑区可继续提交中文")
        try await send(["action":"close","id":newly.str("id")],b)
        let copy = app.root.appendingPathComponent("draft.txt")
        try document.save(copy)
        let loaded = DeskNote()
        try loaded.load(copy)
        try expect(loaded.value == document.value && !loaded.dirty,"纯文本导入与保存")
        model.cloneNote(note)
        guard let fork = model.selected, fork !== note, let forkDoc = fork.note else { throw DeskError("没有打开文稿副本") }
        _ = try forkDoc.perform("append",text:"只写在副本里")
        try expect(document.value == loaded.value && forkDoc.value.hasSuffix("只写在副本里"),"文稿副本独立")
        model.acceptDrop(url:copy)
        try expect(model.selected?.note?.value == loaded.value && model.selected?.id != fork.id,"拖入文件只创建副本")
        let prior = model.items.count
        model.acceptDrop(url:app.root.appendingPathComponent("not-supported.app"))
        try expect(model.items.count == prior,"不运行不支持的软件")
        model.clearMessage()
        model.select(isolated)
        model.overview = true
        try await Task.sleep(for:.milliseconds(120))
        try expect(editor.window === window && !window.makeFirstResponder(editor),"总览不可输入")
        try await capture("overview",window:window,root:app.root)
        model.select(isolated)
        try await Task.sleep(for:.milliseconds(90))
        try expect(!model.overview && isolated.web?.view.window === window,"从总览返回原网页")
        try expect(try await snapshot(isolated,a).str("text").contains("杭州 · 西湖漫步"),"切换工作区保留内容")
        try await operation(isolated,"click",try ref(try await snapshot(isolated,a),"submit"),"",a)
        if Settings.args.contains("--render") {
            window.setContentSize(NSSize(width:920,height:610))
            try await capture("compact",window:window,root:app.root)
        }
        model.togglePauseAll()
        try expect(DeskModel().paused,"重启后仍维持全局暂停")
        model.togglePauseAll()
        try expect(!DeskModel().paused,"重启后仍保持解除暂停")
        var online = false
        if let value = Settings.after("--test-port"), let port = UInt16(value), port > 1024 {
            let base = "http://127.0.0.1:\(port)"
            let outside = "http://localhost:\(port)"
            try expect(WebDesk.origin("https://ExAmPle.org:443/test?a=1") == "https://example.org" &&
                       WebDesk.origin("file:///forbidden") == nil &&
                       WebDesk.origin("https://test:test@example.org") == nil &&
                       WebDesk.origin("http://[::1]:1234/a") == "http://[::1]:1234","标准化网站边界")
            model.newWindow(kind:"browser",shared:true,url:base+"/login")
            guard let source = model.selected, source.web != nil else { throw DeskError("本地页面未能打开") }
            try expect(try await pageValue(source,"document.body.innerText").contains("local-login"),"模拟本地登录")
            _ = try await pageValue(source,"document.querySelector('textarea').value='原始文稿'")
            model.grant(source,shared:true)
            let share = source.code
            try await send(["action":"open","mode":"shared","kind":"browser","code":share,"url":outside],a,deny:true)
            let t = try await send(["action":"open","mode":"shared","kind":"browser","code":share],a)
            guard let same = model.item(t.str("id")) else { throw DeskError("同源测试缺失") }
            let sameText = try await snapshot(same,a).str("text")
            try expect(sameText.contains("member-a") && sameText.contains("storage-ok") && !sameText.contains("fake-opaque-value"),"实际网页保留登录与本地存储，隐藏敏感提示")
            let own = try await send(["action":"open","mode":"isolated","kind":"browser","url":base],b)
            guard let different = model.item(own.str("id")) else { throw DeskError("不同源测试缺失") }
            let ownText = try await snapshot(different,b).str("text")
            try expect(ownText.contains("visitor-b") && ownText.contains("no-storage"),"实际网页隔离登录与本地存储")
            try await send(["action":"act","id":same.id,"op":"navigate","url":outside],a,deny:true)
            try await send(["action":"act","id":same.id,"op":"navigate","url":base+"/offsite"],a,deny:true)
            try expect(same.web?.view.url?.host == "127.0.0.1","拒绝跨站跳转")
            try expect(try await pageValue(source,"document.querySelector('textarea').value") == "原始文稿","原始文稿未更改")
            model.grant(source,shared:false)
            try await send(["action":"open","mode":"resume","code":source.code],a)
            try await send(["action":"act","id":source.id,"op":"navigate","url":outside],a,deny:true)
            try await send(["action":"act","id":source.id,"op":"navigate","url":base+"/other"],a)
            try expect(try await snapshot(source,a).str("text").contains("member-a"),"同源翻页")
            let inFlight = Task { @MainActor in
                await model.handle(["action":"act","session":a,"client":"Codex","id":source.id,
                                    "op":"navigate","url":base+"/slow-redirect"])
            }
            try await Task.sleep(for:.milliseconds(85))
            try expect(source.busy && source.web?.view.isLoading == true,"延迟跳转确已开始")
            model.claim(source)
            let stopped = await inFlight.value
            try await Task.sleep(for:.milliseconds(510))
            try expect(stopped["ok"] as? Bool == false && source.session == nil &&
                       source.web?.view.isLoading == false && source.web?.view.url?.host == "127.0.0.1","接管后停止旧导航")
            try await send(["action":"read","id":source.id],a,deny:true)
            model.navigate(source,url:base+"/restored")
            try expect(try await pageValue(source,"document.body.innerText").contains("member-a"),"手动导航可继续")
            try expect(source.web?.permittedOrigin == nil,"用户接管后移除 AI 限制")
            online = true
        }
        var ax = try await external(app)
        var pids = [getpid()]
        if let pid = ax.removeValue(forKey:"pid") as? pid_t { pids.append(pid) }
        try expect(app.activations == 0 && !NSApp.isActive && !window.isVisible && NSApp.keyWindow == nil,"应用全程未激活")
        return ["ok":true,"actions":count,"denials":denied,"isolated":true,"cookie_boundary":true,"resumed_draft":true,
                "native_note":true,"native_fixture":ax,"user_reclaim":true,"pause":true,"disconnect":true,
                "note_clone":true,"overview":true,"drag_import":true,"site_boundary":online,
                "local_focus_guard":true,"typing_target_retained":true,"creator_retained":true,"marked_text_retained":true,
                "pending_redirect_stop":online,
                "space_configured":true,"space_switched":false,"active":app.activations,"_targetPids":pids]
    }
}
