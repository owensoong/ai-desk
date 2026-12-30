import AppKit
import WebKit

/// Owns one web view. Website data can be shared by the caller; target references never are.
@MainActor
final class WebDesk: NSObject, WKNavigationDelegate, WKUIDelegate {
    let view: WKWebView
    var changed: (() -> Void)?
    var onPoint: ((CGPoint) -> Void)?
    /// nil for manual work or an independent profile. An invalid grant never widens access.
    var permittedOrigin: String? {
        didSet {
            if let value = permittedOrigin { permittedOrigin = Self.origin(value) ?? "" }
            batch = nil
            refusal = nil
        }
    }

    private let world = WKContentWorld.world(name: "Desk." + UUID().uuidString)
    private var observations: [NSKeyValueObservation] = []
    private var batch: String?
    private var loadingHome = false
    private var busy = false
    private var failure: String?
    private var refusal: String?
    private var pending = false
    private var guardedNavigation = false
    private var previousSite: String?
    private static let outside = "目标不在已授权的站点内。请交还用户重新选择页面。"
    private static let denied = "已阻止该网页请求。请重新读取，确认当前页面。"

    init(store: WKWebsiteDataStore) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.preferences.inactiveSchedulingPolicy = .none
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isElementFullscreenEnabled = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsAirPlayForMediaPlayback = false
        config.allowsInlinePredictions = false
        config.userContentController.addUserScript(WKUserScript(
            source: Self.privacy, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 720), configuration: config)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        observations = [
            view.observe(\.title) { [weak self] _, _ in self?.notify() },
            view.observe(\.url) { [weak self] _, _ in self?.notify() },
            view.observe(\.isLoading) { [weak self] _, _ in self?.notify() }
        ]
    }

    private nonisolated func notify() {
        Task { @MainActor [weak self] in self?.changed?() }
    }

    /// Called when the person pauses, takes control or changes the browser grant.
    func invalidateReferences() { batch = nil }

    /// A late redirect cannot inherit a person's unrestricted navigation.
    /// Keep the last origin until an explicit navigation from the app, and
    /// cancel any provisional load before changing control of this web view.
    @discardableResult
    func suspendControl(releasing: Bool) -> Bool {
        invalidateReferences()
        let moving = busy || pending || view.isLoading
        if moving {
            guardedNavigation = true
            view.stopLoading()
            pending = false
            loadingHome = false
        }
        if releasing {
            previousSite = permittedOrigin ?? previousSite
            permittedOrigin = nil
        }
        return moving
    }

    func continueControl() {
        guard !busy else { return }
        guardedNavigation = false
        previousSite = nil
        refusal = nil
    }

    // Use the URL Standard's hexadecimal representation, even for IPv4-mapped addresses.
    // Darwin's inet_ntop uses dotted-decimal there, which does not match location.origin.
    private static func ipv6Host(_ host: String) -> String? {
        var ip = in6_addr()
        guard !host.contains("%"), inet_pton(AF_INET6, host, &ip) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: ip) { Array($0) }
        var words = [Int]()
        for i in stride(from: 0, to: 16, by: 2) {
            words.append(Int(bytes[i]) * 256 + Int(bytes[i + 1]))
        }
        // Compress the first longest run containing at least two zero words.
        var start = 0, longest = 0..<0
        for end in 0...8 {
            if end < 8 && words[end] == 0 { continue }
            if end - start > max(1, longest.count) { longest = start..<end }
            start = end + 1
        }
        let hex = words.map { String($0, radix: 16) }
        if longest.isEmpty { return hex.joined(separator: ":") }
        let first = hex[..<longest.lowerBound].joined(separator: ":")
        let last = hex[longest.upperBound...].joined(separator: ":")
        return first + "::" + last
    }

    static func origin(_ raw: String) -> String? {
        if raw == "about:blank" || raw == "desk:home" { return "desk:home" }
        guard !raw.contains("\\"), raw.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.user == nil, url.password == nil,
              var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.contains(":") {
            guard let begin = raw.firstIndex(of: "["), let end = raw[begin...].firstIndex(of: "]"),
                  !raw[begin...end].contains("%"), let canonical = ipv6Host(host) else { return nil }
            host = "[" + canonical + "]"
        } else if !host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0)
            || $0 == 45 || $0 == 46 || $0 == 95 }) {
            return nil
        }
        let standard = scheme == "https" ? 443 : 80
        let port = url.port ?? standard
        guard (1...65535).contains(port) else { return nil }
        return scheme + "://" + host + (port == standard ? "" : ":" + String(port))
    }

    private static func isWeb(_ url: URL?) -> Bool {
        guard let url, let site = origin(url.absoluteString) else { return false }
        return site != "desk:home"
    }

    private func inScope(_ url: URL?) -> Bool {
        guard !guardedNavigation else { return false }
        guard let expected = permittedOrigin ?? previousSite else { return true }
        guard let url else { return false }
        return Self.origin(url.absoluteString) == expected
    }

    private func checkPage() throws {
        if let refusal {
            self.refusal = nil
            throw DeskError(refusal)
        }
        guard inScope(view.url) else { throw DeskError(Self.outside) }
    }

    private func reject(_ reason: String, stop: Bool = false) {
        batch = nil
        refusal = reason
        pending = false
        loadingHome = false
        if stop { view.stopLoading() }
    }

    private var displayURL: String {
        guard let url = view.url, Self.isWeb(url), var parts = URLComponents(
            url: url, resolvingAgainstBaseURL: false) else { return "desk:home" }
        parts.query = nil
        parts.fragment = nil
        return String((parts.string ?? "").prefix(2048))
    }

    func load(_ url: String) throws {
        let input = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let expected = permittedOrigin, Self.origin(input) != expected {
            throw DeskError(Self.outside)
        }
        if input == "desk:home" {
            guard let path = Bundle.main.url(forResource: "Home", withExtension: "html"),
                  let html = try? String(contentsOf: path, encoding: .utf8) else {
                throw DeskError("缺少本地任务页 Home.html。")
            }
            loadingHome = true
            try begin(view.loadHTMLString(html, baseURL: nil))
        } else {
            guard Self.origin(input) != nil, let address = URL(string: input), Self.isWeb(address) else {
                throw DeskError("请使用完整的 http 或 https 网址，不要在网址中包含账号密码。")
            }
            loadingHome = false
            try begin(view.load(URLRequest(url: address, timeoutInterval: 20)))
        }
    }

    private func begin(_ navigation: WKNavigation?) throws {
        batch = nil
        failure = nil
        refusal = nil
        pending = navigation != nil
        if !pending { throw DeskError("未能打开页面。") }
    }

    private func check(_ allowed: () -> Bool) throws {
        guard !Task.isCancelled, allowed() else {
            throw DeskError("操作已停止。请由用户交还控制权，再重新读取页面。")
        }
    }

    private func ready(_ allowed: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while pending || view.isLoading {
            try check(allowed)
            if refusal != nil { try checkPage() }
            guard ContinuousClock.now < deadline else {
                pending = false
                batch = nil
                throw DeskError("页面仍在加载，请稍后重新读取。")
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        try check(allowed)
        try checkPage()
        if let failure { throw DeskError(failure) }
    }

    func perform(_ action: String, args: JSON, allowed: @escaping () -> Bool) async throws -> JSON {
        try check(allowed)
        guard !busy else { throw DeskError("上一次浏览器操作尚未完成。") }
        busy = true
        defer { busy = false }
        if permittedOrigin != nil && ["back", "forward", "reload", "navigate"].contains(action) {
            try checkPage()
        }
        switch action {
        case "navigate":
            guard let url = args["url"] as? String else { throw DeskError("需要网址参数 url。") }
            try load(url)
        case "back":
            guard view.canGoBack else { throw DeskError("没有上一页。") }
            guard inScope(view.backForwardList.backItem?.url) else { throw DeskError(Self.outside) }
            try begin(view.goBack())
        case "forward":
            guard view.canGoForward else { throw DeskError("没有下一页。") }
            guard inScope(view.backForwardList.forwardItem?.url) else { throw DeskError(Self.outside) }
            try begin(view.goForward())
        case "reload":
            if displayURL == "desk:home" { try load("desk:home") }
            else { try begin(view.reload()) }
        case "read", "click", "fill", "select", "scroll":
            try await ready(allowed)
            try check(allowed)
            return try await interact(action, args: args, allowed: allowed)
        default:
            throw DeskError("不支持该网页操作。")
        }
        try await ready(allowed)
        try check(allowed)
        return ["url": displayURL, "title": String((view.title ?? "").prefix(500)), "loaded": true]
    }

    private func interact(_ action: String, args: JSON, allowed: () -> Bool) async throws -> JSON {
        let ref = args["ref"] as? String ?? ""
        let value = args["value"] as? String ?? ""
        let dy = (args["dy"] as? NSNumber)?.doubleValue ?? 420
        guard dy.isFinite, abs(dy) <= 10000, value.utf8.count <= 32000 else {
            throw DeskError("内容太长或滚动距离超出范围。")
        }
        if action == "read" { batch = UUID().uuidString }
        if !["read", "scroll"].contains(action) {
            guard let batch, ref.hasPrefix(batch + ".") else {
                throw DeskError("控件引用已过期，请重新读取页面。")
            }
            if action != "click", !(args["value"] is String) { throw DeskError("需要字符串参数 value。") }
        }
        let current = batch
        let scope = permittedOrigin
        let input: JSON = ["op": action, "key": batch ?? "", "ref": ref, "value": value, "dy": dy,
                           "boundOrigin": scope ?? ""]
        try check(allowed)
        try checkPage()
        // A change consumes the snapshot, even if the web process exits before replying.
        if action != "read" { batch = nil }
        let raw: Any?
        do {
            raw = try await view.callAsyncJavaScript(Self.dom, arguments: input, in: nil, contentWorld: world)
        } catch {
            try check(allowed)
            try checkPage()
            throw DeskError("网页已变化或脚本未能完成。请重新读取页面，确认结果后再继续。")
        }
        try check(allowed)
        if action == "click" {
            // Give the navigation delegate a turn to report a blocked form or scripted redirect.
            try await Task.sleep(for: .milliseconds(45))
            try await ready(allowed)
        }
        try check(allowed)
        guard scope == permittedOrigin else { throw DeskError(Self.outside) }
        try checkPage()
        guard var result = raw as? JSON else { throw DeskError("没有收到有效的页面结果。") }
        if let error = result["error"] as? String { throw DeskError(error) }
        if action == "read" {
            guard current == batch, !pending else { throw DeskError("网页已变化，请重新读取。") }
            result["url"] = displayURL
            result["title"] = String((view.title ?? "").prefix(500))
        }
        if let coordinates = result.removeValue(forKey: "point") as? [NSNumber], coordinates.count == 4 {
            let p = coordinates.map { CGFloat($0.doubleValue) }
            if p.allSatisfy({ $0.isFinite }), p[2] > 0, p[3] > 0 {
                onPoint?(CGPoint(x: min(1, max(0, p[0] / p[2])), y: min(1, max(0, p[1] / p[3]))))
            }
        }
        return result
    }

    // Navigation policy also applies to form submissions, redirects and page-initiated links.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        let main = action.targetFrame?.isMainFrame ?? true
        guard inScope(url) else {
            if main { reject(Self.outside) }
            decisionHandler(.cancel)
            return
        }
        let local = url?.absoluteString == "about:blank" &&
            (loadingHome || action.navigationType == .backForward || action.navigationType == .reload)
        guard (Self.isWeb(url) || local), !action.shouldPerformDownload else {
            if main { reject(Self.denied) }
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            if action.sourceFrame.isMainFrame, action.navigationType == .linkActivated,
               action.request.httpMethod == "GET", Self.isWeb(url) {
                webView.load(action.request)
            } else { reject(Self.denied) }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        let url = response.response.url
        let safe = Self.isWeb(url) || url?.absoluteString == "about:blank"
        guard inScope(url), safe, response.canShowMIMEType, !disposition.contains("attachment") else {
            if response.isForMainFrame { reject(inScope(url) ? Self.denied : Self.outside) }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if !inScope(webView.url) { reject(Self.outside, stop: true) }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        batch = nil
        pending = true
        failure = nil
        changed?()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard inScope(webView.url) else { return reject(Self.outside, stop: true) }
        batch = nil
        loadingHome = false
        changed?()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard inScope(webView.url) else { return reject(Self.outside, stop: true) }
        pending = false
        failure = nil
        changed?()
    }

    private func failed(_ error: Error) {
        let issue = error as NSError
        if refusal == nil && issue.code != NSURLErrorCancelled && !(issue.domain == "WebKitErrorDomain" && issue.code == 102) {
            failure = "网页加载失败，请重新打开页面。"
        }
        pending = false
        batch = nil
        changed?()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failure = "网页进程已退出，请重新加载。"
        pending = false
        batch = nil
        changed?()
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        reject(inScope(navigationAction.request.url) ? Self.denied : Self.outside)
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        completionHandler(false)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        completionHandler(nil)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        reject(Self.denied)
        completionHandler(nil)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    // Defense in depth for sites using APIs without a public permission delegate on older macOS.
    // This page-world script has no native bridge and receives no data from the agent.
    private static let privacy = #"""
    (() => {
      const fix = (object, name, value) => {
        try { Object.defineProperty(object, name, { value, configurable: false, writable: false }); }
        catch (_) {}
      };
      const unavailable = () => Promise.reject(new DOMException('Unavailable', 'NotAllowedError'));
      for (const name of ['geolocation','clipboard','usb','serial','bluetooth','hid','contacts','share']) {
        fix(Navigator.prototype, name, undefined);
      }
      if (window.MediaDevices) {
        for (const name of ['getUserMedia','getDisplayMedia']) fix(MediaDevices.prototype, name, unavailable);
      }
      if (window.Notification) fix(Notification, 'requestPermission', () => Promise.resolve('denied'));
      if (window.Screen && window.Screen.prototype) fix(Screen.prototype,'getScreenDetails',unavailable);
      for (const name of ['getScreenDetails','showOpenFilePicker','showSaveFilePicker','showDirectoryPicker']) {
        fix(window, name, unavailable);
      }
      const exec = Document.prototype.execCommand;
      fix(Document.prototype, 'execCommand', function(command, ...rest) {
        if (['cut','copy','paste'].includes(String(command).toLowerCase().trim())) return false;
        return exec.call(this, command, ...rest);
      });
      fix(window, 'print', () => {});
      fix(window, 'focus', () => {});
      if (window.HTMLMediaElement) fix(HTMLMediaElement.prototype, 'play', unavailable);
    })();
    """#

    // Fixed program in a per-WebDesk isolated world. Only primitive, explicitly named inputs cross over.
    // A snapshot holds exact elements; neither CSS selectors nor code come from the caller.
    private static let dom = #"""
    const bad = error => ({error});
    const outside = () => bad('目标不在已授权的站点内。请交还用户重新选择页面。');
    const site = location.href === 'about:blank' ? 'desk:home' : location.origin;
    if (window !== window.top || (boundOrigin && site !== boundOrigin)) return outside();
    function canOpen(raw) {
      try {
        if (site === 'desk:home' && raw === 'about:blank') return true;
        const dest = new URL(raw, document.baseURI);
        return ['http:', 'https:'].includes(dest.protocol) && !dest.username && !dest.password &&
          (!boundOrigin || dest.origin === boundOrigin);
      } catch (_) { return false; }
    }
    const trim = (s, max=160) => String(s || '').replace(/\s+/g,' ').trim().slice(0,max);
    const blocked = /pass(word|code|phrase|key)|secret|(?:api|private|access)[-_ ]?key|token|cookie|cc-|card[-_ ]?(number|no)|one[-_ ]?time|otp|cvv|cvc|(?:auth|security|verification)[-_ ]?code|\b(?:pwd|pin|ssn|iban)\b|密[码钥]|身份证|私钥|验证码|口令|银行卡|信用卡|安全码|助记词/i;
    const restricted = 'input[type=password],input[type=file],input[type=hidden],[data-private],[aria-hidden=true],[hidden],[inert]';
    const textSkip = 'script,style,noscript,template,textarea,input,select,option,[role=textbox],[contenteditable]:not([contenteditable=false])';
    function sensitive(e) {
      return e.closest(restricted) || blocked.test(['autocomplete','name','id','aria-label','placeholder']
        .map(k => e.getAttribute(k) || '').join(' '));
    }
    function shown(e) {
      if (!e || !e.isConnected || !e.getClientRects().length || e.closest(restricted)) return false;
      if (e.checkVisibility) return e.checkVisibility({ checkOpacity:true, checkVisibilityCSS:true,
                                                       opacityProperty:true, visibilityProperty:true });
      const style = getComputedStyle(e);
      return style.visibility === 'visible' && style.opacity !== '0';
    }
    function usable(e) {
      return e instanceof HTMLElement && shown(e) && !sensitive(e) &&
        !e.matches(':disabled,[aria-disabled=true]') && !e.closest('[aria-disabled=true]') &&
        !e.closest('a[download]') && !e.closest('label')?.control?.matches('input[type=file],input[type=password]');
    }
    function text(root, cap) {
      if (!root) return '';
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
      let s = '', n = 0, item;
      while (s.length < cap && n++ < 6000 && (item = walker.nextNode())) {
        const p = item.parentElement;
        if (!p || p.closest(textSkip) || !shown(p)) continue;
        const t = trim(item.nodeValue, cap);
        if (blocked.test(t) || /(?:bearer\s+|^eyJ[a-zA-Z0-9_-]{16,}\.)/i.test(t)) continue;
        if (t) s += (s ? ' ' : '') + t;
      }
      return s.slice(0, cap);
    }
    function name(e) {
      const by = (e.getAttribute('aria-labelledby') || '').split(/\s+/).slice(0,4);
      return trim(e.getAttribute('aria-label') || by.map(k => text(document.getElementById(k),90)).join(' ').trim()
        || text(e.labels?.[0],120) || text(e,120) || e.getAttribute('placeholder')
        || e.getAttribute('title') || e.getAttribute('alt') || e.getAttribute('name') || e.id || e.tagName);
    }
    function fingerprint(e) {
      return JSON.stringify([e.tagName, e.id, e.type, e.name, e.role, name(e), e.href, e.target,
        e.form?.action, e.formAction, e.formMethod, e.checked, e.disabled, e.readOnly,
        e.value, e.isContentEditable ? e.textContent : null, e.getAttribute('aria-checked'),
        e instanceof HTMLSelectElement ? Array.from(e.options).slice(0,80).map(o=>[o.label,o.value,o.disabled]) : null]);
    }
    if (op === 'read') {
      const nodes = new Map(), controls = [];
      let budget = 40000, truncated = false;
      const candidates = document.querySelectorAll(
        'a[href],button,input,textarea,select,[role=button],[role=checkbox],[role=link],[contenteditable=true],[contenteditable=""]'
      );
      for (let i=0; i<candidates.length && i<3000 && controls.length<160; i++) {
        const e = candidates[i];
        if (!usable(e)) continue;
        const label = name(e);
        if (blocked.test(label)) continue;
        const tag = trim(e.localName,60), type = trim(e.type || tag,40);
        const id = key + '.' + (controls.length + 1);
        const c = {ref:id,id:trim(e.id,100),tag,type,label,
          role:trim(e.getAttribute('role') || ({a:'link',textarea:'textbox',select:'combobox'})[tag] ||
            (tag === 'input' && ['text','email','url','tel','search'].includes(type) ? 'textbox' : type),50)};
        if (['checkbox','radio'].includes(type)) c.checked = !!e.checked;
        if (tag === 'select') c.options = Array.from(e.options).slice(0,80)
          .filter(o => !o.matches(':disabled') && !o.hidden && !blocked.test(o.label))
          .map(o => {
            const label = trim(o.label,100);
            // Omit opaque identifiers. Choice by the visible label remains available.
            return /^[a-zA-Z0-9_-]{1,22}$/.test(o.value) && !blocked.test(o.value)
              ? {label, value:o.value} : {label};
          });
        budget -= JSON.stringify(c).length;
        if (budget < 0) { truncated = true; break; }
        controls.push(c);
        nodes.set(id, {element:e, fingerprint:fingerprint(e)});
      }
      globalThis.__deskTargets = {document, body:document.body, href:location.href, key, nodes};
      return {text:text(document.body,12000), controls, controlsTruncated:truncated || controls.length>=160 || candidates.length>3000,
        scrollY:Math.round(scrollY),
        pageHeight:document.documentElement.scrollHeight, viewportHeight:innerHeight};
    }
    if (op === 'scroll') {
      window.scrollBy({ top:dy, behavior:'instant' });
      return {scrollY:Math.round(scrollY), point:[innerWidth*.8,innerHeight*.55,innerWidth,innerHeight]};
    }
    const state = globalThis.__deskTargets;
    if (!state || state.key !== key || state.document !== document || state.body !== document.body ||
        state.href !== location.href) return bad('网页已变化，请重新读取页面。');
    const entry = state.nodes.get(ref);
    const e = entry?.element;
    state.nodes.clear();
    if (!e || !usable(e) || entry.fingerprint !== fingerprint(e) || blocked.test(name(e))) {
      return bad('控件已变化，请重新读取页面。');
    }
    if (op === 'click') {
      const link = e.closest('a[href]');
      if (link && !canOpen(link.href)) return outside();
      if (e.form && ['submit','image'].includes(e.type)) {
        const url = e.hasAttribute('formaction') ? e.formAction : e.form.action;
        if (!canOpen(url)) return outside();
      }
    }
    e.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
    const r = e.getBoundingClientRect();
    const x = (Math.max(0,r.left) + Math.min(innerWidth,r.right))/2;
    const y = (Math.max(0,r.top) + Math.min(innerHeight,r.bottom))/2;
    const hit = document.elementFromPoint(x,y);
    if (!hit || !(hit === e || e.contains(hit))) return bad('目标被遮挡，请调整页面后重新读取。');
    const point = [x,y,innerWidth,innerHeight];
    if (op === 'click') {
      if (e.matches('select,textarea,input:not([type=button]):not([type=checkbox]):not([type=radio]):not([type=submit]):not([type=reset])'))
        return bad('此控件请使用填写或选择操作。');
      e.click();
      const result = {point, clicked:true};
      if (['checkbox','radio'].includes(e.type)) result.checked = !!e.checked;
      return result;
    }
    if (e.readOnly || e.getAttribute('aria-readonly') === 'true') return bad('这是只读控件。');
    if (op === 'fill') {
      if (e instanceof HTMLTextAreaElement ||
          (e instanceof HTMLInputElement && ['text','search','email','tel','url','number'].includes(e.type))) {
        if (e.maxLength >= 0 && value.length > e.maxLength) return bad('文字超过控件长度限制。');
        const proto = e instanceof HTMLInputElement ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
        Object.getOwnPropertyDescriptor(proto, 'value').set.call(e,value);
        if (e.value !== value) return bad('该控件未接受所给内容，请检查输入格式。');
      } else if (e.isContentEditable && !e.querySelector('input,textarea,select,[contenteditable=false]')) {
        e.textContent = value;
      } else return bad('不能填写此控件。');
      e.dispatchEvent(new InputEvent('input', {inputType:'insertText',data:value,bubbles:true,composed:true}));
    } else if (op === 'select' && e instanceof HTMLSelectElement) {
      const matches = Array.from(e.options).filter(o => !o.matches(':disabled') && !o.hidden &&
        (o.value === value || trim(o.label,100) === value));
      if (matches.length !== 1) return bad('选项不存在或不唯一，请重新读取下拉选项。');
      e.selectedIndex = matches[0].index;
      e.dispatchEvent(new Event('input',{bubbles:true,composed:true}));
    } else return bad('控件与操作不匹配。');
    e.dispatchEvent(new Event('change',{bubbles:true}));
    return {point, changed:true};
    """#
}
