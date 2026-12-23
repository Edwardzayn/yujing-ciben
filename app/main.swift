// 语境词本 —— macOS 原生外壳：用 WKWebView 加载 index.html。
// · localStorage → ~/Library/Application Support/语境词本/data.json
// · window.native(cmd) → AI 请求（本机 Ollama 或 Claude API）、全局快捷键、剪贴板、导出、同步到「单词本」
import Cocoa
import Carbon
@preconcurrency import WebKit
import PDFKit
import AVFoundation
import Network
import CoreImage
import SystemConfiguration

// MARK: 钥匙串（Claude API Key）
enum Keychain {
    /// 每个 API 地址（按主机名）各存一个 Key；旧版只存了 Anthropic 的 Key（没有 account），读 Anthropic 时兜底
    static let service = "local.yjcb.app.anthropic-api-key"
    static func query(_ account: String?) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }
    static func read(_ account: String?) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var r: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess, let d = r as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    /// 只查有没有存过（读属性，不读内容，不会弹出钥匙串授权框）
    static func has(_ host: String) -> Bool {
        for acct in [host, host == "api.anthropic.com" ? nil : "\u{0}"] where acct != "\u{0}" {
            var q = query(acct)
            q[kSecReturnAttributes as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var r: AnyObject?
            if SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess { return true }
        }
        return false
    }
    static func get(_ host: String) -> String? {
        if let v = read(host), !v.isEmpty { return v }
        return host == "api.anthropic.com" ? read(nil) : nil
    }
    static func set(_ v: String, host: String) {
        SecItemDelete(query(host) as CFDictionary)
        guard !v.isEmpty else { return }
        var a = query(host)
        a[kSecValueData as String] = Data(v.utf8)
        SecItemAdd(a as CFDictionary, nil)
    }
}

final class AppDelegate: NSObject, AVSpeechSynthesizerDelegate, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate,
                         WKScriptMessageHandler, WKScriptMessageHandlerWithReply, NSMenuDelegate {
    var window: NSWindow!
    var web: WKWebView!
    var statusItem: NSStatusItem?
    var hotKeyRef: EventHotKeyRef?
    var captureRef: EventHotKeyRef?
    var pageLoaded = false
    var pendingSummon: Bool?   // 页面还没载入时收到的唤起请求（参数：是否来自网页划词按钮）
    let defaults = UserDefaults.standard
    let env = ProcessInfo.processInfo.environment

    lazy var dataURL: URL = {
        if let p = env["YJCB_DATA"] { return URL(fileURLWithPath: p) }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("语境词本", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("data.json")
    }()

    /// 「单词本」背单词程序读取的词表文件
    lazy var wordbookDir: URL = {
        if let p = env["YJCB_WORDBOOK_DIR"] { return URL(fileURLWithPath: p, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("单词本", isDirectory: true)
    }()
    var cloudDir: URL? {
        if env["YJCB_WORDBOOK_DIR"] != nil { return nil }
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        return FileManager.default.fileExists(atPath: root.path) ? root.appendingPathComponent("单词本", isDirectory: true) : nil
    }

    // MARK: 启动
    func applicationDidFinishLaunching(_ note: Notification) {
        // 直接在安装映像或「下载」的隔离副本里打开：授权和快捷键之后会失效，先提醒装进「应用程序」
        let here = Bundle.main.bundlePath
        if here.hasPrefix("/Volumes/") || here.contains("/AppTranslocation/") {
            let a = NSAlert()
            a.messageText = "请先把语境词本装进「应用程序」"
            a.informativeText = "把「语境词本」拖进「应用程序」文件夹，再从那里打开。直接在这里运行，取词授权之后会失效。"
            a.addButton(withTitle: "退出"); a.addButton(withTitle: "仍要继续")
            if a.runModal() == .alertFirstButtonReturn { NSApp.terminate(nil); return }
        }
        buildMenu()
        setupStatusItem()
        installHotKeyHandler()

        let ucc = WKUserContentController()
        ucc.add(self, name: "store")
        ucc.addScriptMessageHandler(self, contentWorld: .page, name: "native")
        ucc.addUserScript(WKUserScript(source: storageShim(), injectionTime: .atDocumentStart, forMainFrameOnly: true))

        let cfg = WKWebViewConfiguration()
        cfg.userContentController = ucc
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "语境词本"
        window.minSize = NSSize(width: 420, height: 520)
        window.contentView = web
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("MainWindow")
        window.makeKeyAndOrderFront(nil)

        if let index = Bundle.main.url(forResource: "index", withExtension: "html") {
            web.loadFileURL(index, allowingReadAccessTo: index.deletingLastPathComponent())
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    // 关窗口不退出：快捷键和菜单栏图标继续可用
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow(); return true
    }

    // 网页划词按钮：yjcb://open
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let u = urls.first(where: { $0.scheme == "yjcb" }) else { return }
        if u.host == "capture" {  // 调试用：open -g "yjcb://capture?app=<bundle id>"
            let b = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "app" }?.value
            capture(target: b.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }); return
        }
        summon(fromBookmark: true)
    }

    func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func summon(fromBookmark: Bool = false) {
        showWindow()
        guard pageLoaded else { pendingSummon = fromBookmark; return }
        web.evaluateJavaScript("window.yjSummon && window.yjSummon(\(fromBookmark))", completionHandler: nil)
    }

    // MARK: 菜单栏图标
    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Aa"
        item.button?.font = NSFont(name: "Georgia-Bold", size: 14) ?? .boldSystemFont(ofSize: 14)
        item.button?.toolTip = "语境词本"
        let m = NSMenu()
        m.addItem(withTitle: "打开语境词本", action: #selector(menuOpen), keyEquivalent: "")
        m.addItem(.separator())
        let aiItem = NSMenuItem(title: "取词 AI", action: nil, keyEquivalent: "")
        let aiMenu = NSMenu(); aiMenu.delegate = self
        for (id, name) in AppDelegate.providers {
            let it = NSMenuItem(title: name, action: #selector(menuProvider(_:)), keyEquivalent: "")
            it.representedObject = id; aiMenu.addItem(it)
        }
        aiItem.submenu = aiMenu; m.addItem(aiItem)
        m.addItem(.separator())
        m.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        item.menu = m
        statusItem = item
    }
    @objc func menuOpen() { summon() }
    static let providers = [("claudeai", "claude.ai 账号"), ("codex", "Codex（ChatGPT 账号）"), ("ollama", "本机模型（Ollama）"), ("api", "API（自己配置）")]
    func menuNeedsUpdate(_ menu: NSMenu) {
        for it in menu.items { it.state = (it.representedObject as? String) == provider ? .on : .off }
    }
    @objc func menuProvider(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        defaults.set(id, forKey: "provider")
        if pageLoaded { web.evaluateJavaScript("window.yjAIChanged && window.yjAIChanged()", completionHandler: nil) }
    }

    // MARK: 全局快捷键（Carbon，无需辅助功能权限）
    static let keyCodes: [String: UInt32] = ["V": UInt32(kVK_ANSI_V), "Y": UInt32(kVK_ANSI_Y), "K": UInt32(kVK_ANSI_K),
                                             "C": UInt32(kVK_ANSI_C), "X": UInt32(kVK_ANSI_X), "J": UInt32(kVK_ANSI_J),
                                             "E": UInt32(kVK_ANSI_E), "D": UInt32(kVK_ANSI_D)]

    func installHotKeyHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async {
                guard let d = NSApp.delegate as? AppDelegate else { return }
                d.clog("hotkey id=\(id)")
                if id == 2 { d.capture() } else { d.summon() }
            }
            return noErr
        }, 1, &spec, nil, nil)
    }

    func registerHotKey(_ spec: String) -> Bool { registerKey(spec, id: 1, ref: &hotKeyRef) }

    func registerKey(_ spec: String, id hid: UInt32, ref: inout EventHotKeyRef?) -> Bool {
        if let r = ref { UnregisterEventHotKey(r); ref = nil }
        if spec.isEmpty { return true }
        var mods: UInt32 = 0
        var code: UInt32?
        for p in spec.split(separator: "+").map(String.init) {
            switch p {
            case "Alt": mods |= UInt32(optionKey)
            case "Shift": mods |= UInt32(shiftKey)
            case "CmdOrCtrl", "Cmd": mods |= UInt32(cmdKey)
            case "Ctrl": mods |= UInt32(controlKey)
            default: code = Self.keyCodes[p]
            }
        }
        guard let c = code else { return false }
        let id = EventHotKeyID(signature: OSType(0x594A_4342), id: hid) // 'YJCB'
        return RegisterEventHotKey(c, mods, id, GetApplicationEventTarget(), 0, &ref) == noErr
    }

    // MARK: 取词快捷键：在 PDF、电子书等任何软件里选中一个词，按下即带上整句记录（需要「辅助功能」权限）
    func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }
    func axParam(_ el: AXUIElement, _ name: String, _ p: AnyObject) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, p, &v) == .success ? v : nil
    }
    func axElement(_ v: AnyObject?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// 普通文本控件（文本框、PDF 页面等）：选区是字符范围
    func rangeContext(_ el: AXUIElement) -> (String, String, String)? {
        guard let rv = axAttr(el, kAXSelectedTextRangeAttribute), CFGetTypeID(rv) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        guard AXValueGetValue(rv as! AXValue, .cfRange, &r), r.length > 0 else { return nil }
        let end = r.location + r.length
        if let full = axAttr(el, kAXValueAttribute) as? String, (full as NSString).length >= end {
            if let r2 = pdfLayoutContext(full, r) { return r2 }
            let ns = full as NSString
            let b0 = max(0, r.location - 800), a1 = min(ns.length, end + 800)
            return (ns.substring(with: NSRange(location: b0, length: r.location - b0)),
                    ns.substring(with: NSRange(location: r.location, length: r.length)),
                    ns.substring(with: NSRange(location: end, length: a1 - end)))
        }
        func str(_ loc: Int, _ len: Int) -> String? {
            guard len > 0 else { return "" }
            var cr = CFRange(location: loc, length: len)
            guard let p = AXValueCreate(.cfRange, &cr) else { return nil }
            return axParam(el, kAXStringForRangeParameterizedAttribute, p) as? String
        }
        let n = axAttr(el, kAXNumberOfCharactersAttribute) as? Int ?? (end + 800)
        guard let word = str(r.location, r.length) ?? (axAttr(el, kAXSelectedTextAttribute) as? String) else { return nil }
        let b0 = max(0, r.location - 800)
        var after: String? = nil
        for len in [min(800, n - end), 200, 50] where after == nil { after = str(end, max(0, len)) }
        return (str(b0, r.location - b0) ?? "", word, after ?? "")
    }

    /// 网页类内容（Apple 图书、浏览器、Electron 阅读器）：选区是 text marker，取所在段落作上下文
    func markerContext(_ el: AXUIElement) -> (String, String, String)? {
        guard let sel = axAttr(el, "AXSelectedTextMarkerRange"),
              let word = axParam(el, "AXStringForTextMarkerRange", sel) as? String,
              !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        func text(_ a: AnyObject?, _ b: AnyObject?) -> String {
            guard let a, let b, let r = axParam(el, "AXTextMarkerRangeForUnorderedTextMarkers", [a, b] as CFArray) else { return "" }
            return axParam(el, "AXStringForTextMarkerRange", r) as? String ?? ""
        }
        let start = axParam(el, "AXStartTextMarkerForTextMarkerRange", sel)
        let end = axParam(el, "AXEndTextMarkerForTextMarkerRange", sel)
        if let start, let end, let r = lineContext(el, start: start, end: end) { return (r.0, word, r.1) }
        let pStart = start.flatMap { axParam(el, "AXParagraphTextMarkerRangeForTextMarker", $0) }
            .flatMap { axParam(el, "AXStartTextMarkerForTextMarkerRange", $0) }
        let pEnd = end.flatMap { axParam(el, "AXParagraphTextMarkerRangeForTextMarker", $0) }
            .flatMap { axParam(el, "AXEndTextMarkerForTextMarkerRange", $0) }
        return (text(pStart, start), word, text(end, pEnd))
    }

    /// 预览等 PDFKit 阅读器：页面文字里各区块之间只有空格。打开 PDF 文件，按每个字在页面上的位置补上换行和分段
    var captureDoc: URL?
    var pdfCache: (URL, PDFDocument)?
    func pdfLayoutContext(_ full: String, _ r: CFRange) -> (String, String, String)? {
        guard let url = captureDoc, url.isFileURL, url.pathExtension.lowercased() == "pdf" else { return nil }
        let pdf: PDFDocument
        if let c = pdfCache, c.0 == url { pdf = c.1 } else { guard let d = PDFDocument(url: url) else { return nil }; pdf = d; pdfCache = (url, d) }
        guard pdf.pageCount < 3000 else { return nil }
        // 阅读器给的文字和 PDFKit 的页面文字不一定逐字相同：用选区附近的一段去各页里找，换算出位置
        let fns = full as NSString
        let s0 = max(0, r.location - 40), s1 = min(fns.length, r.location + r.length + 40)
        let probe = fns.substring(with: NSRange(location: s0, length: s1 - s0))
        var page: PDFPage?, shift = 0
        for i in 0..<pdf.pageCount {
            guard let p = pdf.page(at: i), let t = p.string else { continue }
            let f = (t as NSString).range(of: probe)
            if f.location != NSNotFound { page = p; shift = f.location - s0; break }
        }
        guard let page, let pstr = page.string else { clog("  pdf: page not matched"); return nil }
        let r = CFRange(location: r.location + shift, length: r.length)
        let ns = pstr as NSString
        let lo = max(0, r.location - 1500), hi = min(ns.length, r.location + r.length + 1500)
        // PDFKit 的逐行切分：每行的字符范围和位置
        var lines: [(NSRange, CGRect)] = []
        for l in page.selection(for: NSRange(location: lo, length: hi - lo))?.selectionsByLine() ?? [] {
            guard l.numberOfTextRanges(on: page) > 0 else { continue }
            let rg = l.range(at: 0, on: page)
            if rg.location + rg.length < lo || rg.location > hi { continue }
            lines.append((rg, l.bounds(for: page)))
        }
        lines.sort { $0.0.location < $1.0.location }
        guard lines.count > 1 else { return nil }
        var sepAt: [Int: String] = [:]
        for k in 1..<lines.count {
            let (pr, a) = lines[k - 1], (nr, b) = lines[k]
            let h = max(1, min(a.height, b.height))
            if abs(b.midY - a.midY) < h * 0.5 { continue }  // 同一行被切成了两段
            let between = ns.substring(with: NSRange(location: pr.location + pr.length, length: max(0, nr.location - pr.location - pr.length)))
            let sizeChange = abs(a.height - b.height) > max(a.height, b.height) * 0.12  // 字号明显变了：标题、作者、正文的分界
            let jump = sizeChange || b.minY > a.maxY - h * 0.2 || a.minY - b.maxY > h * 0.6  // PDF 坐标 y 向上：往上跳是换栏，间距大是分段或标题
            if jump { sepAt[nr.location] = "\n\n" }
            else {  // 行尾本来没有空白（行的范围常常已含 \n）才补换行
                let prevEnd = pr.length > 0 ? ns.substring(with: NSRange(location: pr.location + pr.length - 1, length: 1)) : ""
                let nextCh = nr.length > 0 ? ns.substring(with: NSRange(location: nr.location, length: 1)) : ""
                let joinedWord = between.isEmpty && prevEnd.first?.isLetter == true && nextCh.first?.isLowercase == true  // 行尾断词已被拼好
                if !joinedWord && !(prevEnd + between).contains(where: { $0.isWhitespace }) { sepAt[nr.location] = "\n" }
            }
        }
        func build(_ from: Int, _ to: Int) -> String {
            var out = ""
            for i in from..<max(from, to) {
                if let sp = sepAt[i] { out += sp }
                out += ns.substring(with: NSRange(location: i, length: 1))
            }
            return out
        }
        let before = build(lo, r.location) + (sepAt[r.location] ?? "")
        let word = ns.substring(with: NSRange(location: r.location, length: r.length))
        let after = build(r.location + r.length, hi)
        clog("  pdf layout used, \(lines.count) lines")
        return (before, word.trimmingCharacters(in: .whitespacesAndNewlines), after)
    }

    func axFrame(_ e: AXUIElement) -> CGRect? {
        guard let pv = axAttr(e, kAXPositionAttribute), let sv = axAttr(e, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, z = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &z) else { return nil }
        return CGRect(origin: p, size: z)
    }

    /// PDF.js（Zotero、浏览器里的 PDF）：每一行是一个单独的文字元素，彼此之间没有空格或换行。
    /// 逐行读出来，按页面上的位置拼接：同一行直接接上（有间隔才补空格），换行用 \n，行距明显变大（标题、分段）用 \n\n
    func lineContext(_ el: AXUIElement, start: AnyObject, end: AnyObject) -> (String, String)? {
        guard let sEl = axElement(axParam(el, "AXUIElementForTextMarker", start)),
              let eEl = axElement(axParam(el, "AXUIElementForTextMarker", end)) else { clog("  lines: no element for marker"); return nil }
        let sRole = axAttr(sEl, kAXRoleAttribute) as? String ?? "?"
        // 每行外面可能各包着一层：往上找，直到某个上级里有多行文字
        func leaves(_ root: AXUIElement) -> [AXUIElement] {
            var out: [AXUIElement] = [], stack = [root], n = 0
            while let e = stack.popLast(), n < 4000 {
                n += 1
                if axAttr(e, kAXRoleAttribute) as? String == "AXStaticText" { out.append(e); continue }
                if let k = axAttr(e, kAXChildrenAttribute) as? [AnyObject] { stack += k.compactMap { axElement($0) }.reversed() }
            }
            return out
        }
        var kids: [AXUIElement] = [], up = sEl, level = 0
        while level < 5, let p = axElement(axAttr(up, kAXParentAttribute)) {
            up = p; level += 1
            let l = leaves(p)
            if l.count > 3 { kids = l; break }
        }
        guard let si = kids.firstIndex(where: { CFEqual($0, sEl) }) else { clog("  lines: role=\(sRole) no sibling lines"); return nil }
        clog("  lines: role=\(sRole) level=\(level) lines=\(kids.count) si=\(si)")
        let ei = kids.firstIndex(where: { CFEqual($0, eEl) }) ?? si
        guard kids.count > 1 else { return nil }  // 不是逐行排版的文字，交给段落方式
        func str(_ e: AXUIElement) -> String { axAttr(e, kAXValueAttribute) as? String ?? axAttr(e, kAXTitleAttribute) as? String ?? "" }
        func part(_ a: AnyObject?, _ b: AnyObject?) -> String {
            guard let a, let b, let r = axParam(el, "AXTextMarkerRangeForUnorderedTextMarkers", [a, b] as CFArray) else { return "" }
            return axParam(el, "AXStringForTextMarkerRange", r) as? String ?? ""
        }
        func bounds(_ e: AXUIElement) -> (AnyObject?, AnyObject?) {
            guard let r = axParam(el, "AXTextMarkerRangeForUIElement", e) else { return (nil, nil) }
            return (axParam(el, "AXStartTextMarkerForTextMarkerRange", r), axParam(el, "AXEndTextMarkerForTextMarkerRange", r))
        }
        func sep(_ a: AXUIElement, _ b: AXUIElement, _ at: String, _ bt: String) -> String {
            guard let fa = axFrame(a), let fb = axFrame(b), fa.height > 0 else { return " " }
            let h = max(fa.height, fb.height)
            if abs(fb.midY - fa.midY) < h * 0.5 {  // 同一行
                if at.hasSuffix(" ") || bt.hasPrefix(" ") { return "" }
                return fb.minX - fa.maxX > h * 0.15 ? " " : ""
            }
            return fb.minY - fa.maxY > h * 0.6 || fb.minY < fa.minY ? "\n\n" : "\n"
        }
        let lo = max(0, si - 30), hi = min(kids.count - 1, ei + 30)
        var before = part(bounds(sEl).0, start)
        var i = si
        while i > lo {
            let prev = kids[i - 1], t = str(prev)
            if t.isEmpty { i -= 1; continue }
            before = t + sep(prev, kids[i], t, before) + before
            if before.count > 1500 { break }
            i -= 1
        }
        var after = part(end, bounds(eEl).1)
        var j = ei
        while j < hi {
            let next = kids[j + 1], t = str(next)
            if t.isEmpty { j += 1; continue }
            after += sep(kids[j], next, after, t) + t
            if after.count > 1500 { break }
            j += 1
        }
        clog("  lines \(i)…\(j) of \(kids.count)")
        return (before, after)
    }

    /// 读不到选区时的兜底：替用户按一次 ⌘C，读完再把剪贴板恢复原样
    func copySelection(_ done: @escaping (String?) -> Void) {
        let pb = NSPasteboard.general
        let saved = (pb.pasteboardItems ?? []).map { it in it.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = it.data(forType: $1) } }
        let cc = pb.changeCount
        func press() {
            let src = CGEventSource(stateID: .hidSystemState)
            for (key, down) in [(kVK_Command, true), (kVK_ANSI_C, true), (kVK_ANSI_C, false), (kVK_Command, false)] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(key), keyDown: down)
                e?.flags = (down || key == kVK_ANSI_C) ? .maskCommand : []
                e?.post(tap: .cghidEventTap)
            }
        }
        // 等用户松开快捷键的 ⌥⇧（最多 0.8 秒），否则目标软件收到的是 ⌥⇧⌘C
        var wait = 0
        func waitKeys() {
            let f = CGEventSource.flagsState(.combinedSessionState)
            if f.intersection([.maskAlternate, .maskShift, .maskControl]).isEmpty || wait > 16 { press(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll); return }
            wait += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: waitKeys)
        }
        var tries = 0
        func poll() {
            if pb.changeCount != cc || tries > 16 {
                let s = pb.changeCount != cc ? pb.string(forType: .string) : nil
                if pb.changeCount != cc {
                    pb.clearContents()
                    pb.writeObjects(saved.map { d in let it = NSPasteboardItem(); for (t, v) in d { it.setData(v, forType: t) }; return it })
                }
                done(s); return
            }
            tries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
        }
        waitKeys()
    }

    /// 取词记录：~/Library/Application Support/语境词本/capture.log（只记录长度和来源，不记录文字内容）
    func clog(_ line: String) {
        let u = dataURL.deletingLastPathComponent().appendingPathComponent("capture.log")
        var old = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        if old.count > 20000 { old = String(old.suffix(10000)) }
        let f = ISO8601DateFormatter(); f.timeZone = .current
        try? (old + f.string(from: Date()) + " " + line + "\n").write(to: u, atomically: true, encoding: .utf8)
    }

    func capture(target: NSRunningApplication? = nil) {
        let mouse = Self.axMouse()
        clog("capture trusted=\(AXIsProcessTrusted()) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
        guard AXIsProcessTrusted() else {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            showWindow(); sendCapture(["error": "noax"]); return
        }
        guard let app = target ?? NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { summon(); return }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 1.5)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)  // Chrome、Electron 默认不开放
        var title = axElement(axAttr(axApp, kAXFocusedWindowAttribute)).flatMap { axAttr($0, kAXTitleAttribute) as? String } ?? ""
        title = title.replacingOccurrences(of: #"\.(pdf|epub|mobi|azw3|txt|docx?)\b.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        let src = title.isEmpty ? (app.localizedName ?? "") : title
        captureDoc = axElement(axAttr(axApp, kAXFocusedWindowAttribute)).flatMap { axAttr($0, kAXDocumentAttribute) as? String }.flatMap { URL(string: $0) }
        var el = axElement(axAttr(axApp, kAXFocusedUIElementAttribute))
        var found: (String, String, String)?
        clog("focused=\(el.flatMap { axAttr($0, kAXRoleAttribute) as? String } ?? "nil") title=\(title.count)")
        for _ in 0..<8 {  // 焦点可能落在子元素上，往上找能给出选区的那一层
            guard let e = el else { break }
            clog("  try role=\(axAttr(e, kAXRoleAttribute) as? String ?? "?") range=\(axAttr(e, kAXSelectedTextRangeAttribute) != nil) marker=\(axAttr(e, "AXSelectedTextMarkerRange") != nil) seltext=\((axAttr(e, kAXSelectedTextAttribute) as? String)?.count ?? -1)")
            if let r = rangeContext(e) ?? markerContext(e), !r.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { found = r; break }
            el = axElement(axAttr(e, kAXParentAttribute))
        }
        if found == nil, let win = axElement(axAttr(axApp, kAXFocusedWindowAttribute)) {
            found = deepSearch(win)  // 图书等：选区在窗口里更深的网页区域，不在焦点元素的上层
        }
        clog("found=\(found.map { "\($0.0.count)/\($0.1.count)/\($0.2.count)" } ?? "nil")")
        if let (b, w, a) = found {
            // Apple 图书：读到的选区位置有时整体偏移（换成了附近别的字，长度一样），所以再复制一次核对真正选中的词，
            // 不一致就在读到的上下文里找到真正的词重新切分；找不到就只交出复制到的词，不用错的句子
            if app.bundleIdentifier == "com.apple.iBooksX" {
                let win = axElement(axAttr(axApp, kAXFocusedWindowAttribute))
                copySelection { s in
                    let real = Self.cleanCopied(s ?? "")
                    let same = real.isEmpty || real.compare(w.trimmingCharacters(in: .whitespacesAndNewlines), options: .caseInsensitive) == .orderedSame
                    let fixed = same ? nil : Self.realign(b, w, a, to: real)
                    self.clog("books verify copied=\(real.count) same=\(same) realigned=\(fixed != nil)")
                    self.showWindow()
                    if same { let (b2, w2, a2) = self.bookWiden(title, (b, w, a)); self.sendCapture(["before": b2, "word": w2, "after": a2, "src": src, "app": app.localizedName ?? ""]) }
                    else if let r = fixed ?? win.flatMap({ self.pointContext($0, word: real, mouse: mouse) }) {
                        let (b2, w2, a2) = self.bookWiden(title, r)
                        self.sendCapture(["before": b2, "word": w2, "after": a2, "src": src, "app": app.localizedName ?? ""]) }
                    else { self.sendCapture(["word": real, "src": src, "app": app.localizedName ?? "", "copied": true]) }
                }
                return
            }
            showWindow(); sendCapture(["before": b, "word": w, "after": a, "src": src, "app": app.localizedName ?? ""]); return
        }
        let books = app.bundleIdentifier == "com.apple.iBooksX"
        let win = axElement(axAttr(axApp, kAXFocusedWindowAttribute))
        copySelection { s in
            self.clog("copied=\(s?.count ?? -1)")
            // 图书翻页后选中页首的词等情况：读不到选区位置，按鼠标位置找到选中的是页面上哪一处，取它所在的段落
            if books, let s, let win, case let real = Self.cleanCopied(s), !real.isEmpty,
               let r = self.pointContext(win, word: real, mouse: mouse) {
                let (b, w, a) = self.bookWiden(title, r)
                self.showWindow()
                self.sendCapture(["before": b, "word": w, "after": a, "src": src, "app": app.localizedName ?? ""]); return
            }
            self.showWindow()
            self.sendCapture(["word": s ?? "", "src": src, "app": app.localizedName ?? "", "copied": true])
        }
    }

    /// 图书只给出当前这一页的文字：书是自己导入、没加密的 EPUB 时，用原文补全前后文（跨页的句子）
    func bookWiden(_ title: String, _ r: (String, String, String)) -> (String, String, String) {
        guard !title.isEmpty, let x = BookText.expand(title: title, r.0, r.1, r.2) else { clog("  epub: not used"); return r }
        clog("  epub: widened \(r.0.count)/\(r.2.count) → \(x.0.count)/\(x.2.count)")
        return x
    }

    /// 鼠标位置（辅助功能坐标：左上角为原点）
    static func axMouse() -> CGPoint {
        let m = NSEvent.mouseLocation, h = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: m.x, y: h - m.y)
    }

    /// 读不到选区位置时的兜底：在窗口的文字元素里找复制到的词，取离鼠标（刚刚双击选词的地方）最近的那一处，
    /// 再把同一段落里前后的文字拼起来作上下文。段落之间用空行隔开，句子不会跨段
    func pointContext(_ win: AXUIElement, word: String, mouse: CGPoint) -> (String, String, String)? {
        guard word.count <= 60 else { return nil }
        var leaves: [AXUIElement] = [], stack = [win], n = 0
        while let e = stack.popLast(), n < 6000 {
            n += 1
            if axAttr(e, kAXRoleAttribute) as? String == "AXStaticText" { leaves.append(e); continue }
            if let k = axAttr(e, kAXChildrenAttribute) as? [AnyObject] { stack += k.compactMap { axElement($0) }.reversed() }
        }
        func val(_ e: AXUIElement) -> String { axAttr(e, kAXValueAttribute) as? String ?? "" }
        let esc = NSRegularExpression.escapedPattern(for: word)
        guard let re = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + esc + "(?![\\p{L}\\p{N}])", options: .caseInsensitive) else { return nil }
        func dist(_ r: CGRect) -> CGFloat {
            let dx = max(r.minX - mouse.x, 0, mouse.x - r.maxX), dy = max(r.minY - mouse.y, 0, mouse.y - r.maxY)
            return (dx * dx + dy * dy).squareRoot()
        }
        var best: (Int, NSRange, CGFloat)?
        for (i, e) in leaves.enumerated() {
            let t = val(e) as NSString
            guard t.length > 0 else { continue }
            let hits = re.matches(in: t as String, range: NSRange(location: 0, length: t.length)).map { $0.range }
            guard !hits.isEmpty else { continue }
            let frame = axFrame(e)
            for h in hits {
                var d: CGFloat = .greatestFiniteMagnitude
                var cr = CFRange(location: h.location, length: h.length)
                if let p = AXValueCreate(.cfRange, &cr), let bv = axParam(e, kAXBoundsForRangeParameterizedAttribute, p),
                   CFGetTypeID(bv) == AXValueGetTypeID() {
                    var r = CGRect.zero
                    if AXValueGetValue(bv as! AXValue, .cgRect, &r), r.width > 0 { d = dist(r) }
                }
                if d == .greatestFiniteMagnitude, let f = frame, f.height > 0 {  // 取不到这个词的位置：按它在元素里的大致高度估计
                    let y = f.minY + f.height * CGFloat(h.location) / CGFloat(max(1, t.length))
                    d = dist(CGRect(x: f.minX, y: y, width: f.width, height: 1)) + 40
                }
                if best == nil || d < best!.2 { best = (i, h, d) }
            }
        }
        guard let (i, rg, d) = best, d < 250 else { clog("  point: miss leaves=\(leaves.count)"); return nil }
        func parent(_ e: AXUIElement) -> AXUIElement? { axElement(axAttr(e, kAXParentAttribute)) }
        func join(_ a: String, _ b: String) -> String {  // 同一段落里相邻的两段文字（斜体等分成了几段）
            guard let x = a.last, let y = b.first, !x.isWhitespace, !y.isWhitespace else { return "" }
            return (x.isLetter || x.isNumber || ",.;:!?”’)…".contains(x)) && (y.isLetter || y.isNumber || "“‘(".contains(y)) ? " " : ""
        }
        func sameParagraph(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
            guard let pa = parent(a), let pb = parent(b) else { return false }
            return CFEqual(pa, pb)
        }
        let t = val(leaves[i]) as NSString
        var before = t.substring(to: rg.location), after = t.substring(from: rg.location + rg.length)
        var j = i
        while j > 0, before.count < 1500 {
            let prev = leaves[j - 1], pt = val(prev)
            if !sameParagraph(prev, leaves[j]) { before = pt + "\n\n" + before; break }
            before = pt + join(pt, before) + before; j -= 1
        }
        var k = i
        while k + 1 < leaves.count, after.count < 1500 {
            let next = leaves[k + 1], nt = val(next)
            if !sameParagraph(leaves[k], next) { after += "\n\n" + nt; break }
            after += join(after, nt) + nt; k += 1
        }
        clog("  point: hit leaf \(i)/\(leaves.count) d=\(Int(d)) \(before.count)/\(rg.length)/\(after.count)")
        return (before, t.substring(with: rg), after)
    }

    /// Apple 图书复制出来的文字带引号和「摘录来自 / Excerpt From」出处：只留选中的部分
    static func cleanCopied(_ s: String) -> String {
        var t = s
        if let r = t.range(of: #"\n+\s*(摘录来自|Excerpt From)"#, options: .regularExpression) { t = String(t[..<r.lowerBound]) }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count >= 2, let f = t.first, let l = t.last, "“\"".contains(f), "”\"".contains(l) { t = String(t.dropFirst().dropLast()) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 在读到的上下文（before + word + after）里找真正选中的词：取离原位置最近的整词出现处，重新切成三段
    static func realign(_ b: String, _ w: String, _ a: String, to real: String) -> (String, String, String)? {
        guard !real.isEmpty, real.count <= 200 else { return nil }
        let full = (b + w + a) as NSString, center = (b as NSString).length
        let esc = NSRegularExpression.escapedPattern(for: real)
        guard let re = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + esc + "(?![\\p{L}\\p{N}])", options: .caseInsensitive) else { return nil }
        let hits = re.matches(in: full as String, range: NSRange(location: 0, length: full.length)).map { $0.range }
        guard let best = hits.min(by: { abs($0.location - center) < abs($1.location - center) }) else { return nil }
        return (full.substring(to: best.location), full.substring(with: best), full.substring(from: best.location + best.length))
    }

    /// 在窗口里逐层往下找带选区的元素（优先网页区域），最多看 4000 个节点
    func deepSearch(_ root: AXUIElement) -> (String, String, String)? {
        var queue = [root], seen = 0, roles: [String: Int] = [:]
        while !queue.isEmpty && seen < 4000 {
            let e = queue.removeFirst(); seen += 1
            let role = axAttr(e, kAXRoleAttribute) as? String ?? "?"
            roles[role, default: 0] += 1
            if role == "AXWebArea" || role == "AXTextArea" || role == "AXTextField" || role == "AXStaticText" {
                if let r = markerContext(e) ?? rangeContext(e), !r.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    clog("  deep hit role=\(role) after \(seen) nodes"); return r
                }
            }
            if let kids = axAttr(e, kAXChildrenAttribute) as? [AnyObject] { queue += kids.compactMap { axElement($0) } }
        }
        clog("  deep miss nodes=\(seen) roles=\(roles.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key):\($0.value)" }.joined(separator: ","))")
        return nil
    }

    lazy var lan = LanServer(app: self)
    let speech = AVSpeechSynthesizer()
    /// 正在读的那段文字读完后要回复页面的回调（只在主线程用）
    var speechDone: [ObjectIdentifier: () -> Void] = [:]
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { speechEnded(u) }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { speechEnded(u) }
    private func speechEnded(_ u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.speechDone.removeValue(forKey: ObjectIdentifier(u))?() }
    }

    /// iPhone 改了词表：告诉 Mac 窗口里的页面换上新数据
    func remoteStored(_ key: String, _ value: String) {
        guard pageLoaded else { return }
        web.callAsyncJavaScript("window.yjReload && window.yjReload(k, v)", arguments: ["k": key, "v": value], in: nil, in: .page, completionHandler: nil)
    }

    var pendingCapture: [String: Any]?
    func sendCapture(_ o: [String: Any]) {
        guard pageLoaded else { pendingCapture = o; return }
        web.callAsyncJavaScript("window.yjCapture && window.yjCapture(c)", arguments: ["c": o], in: nil, in: .page, completionHandler: nil)
    }

    // MARK: 页面 ↔ 原生
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "store", let s = message.body as? String, let d = s.data(using: .utf8) else { return }
        try? d.write(to: dataURL, options: .atomic)
        lan.rev += 1
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let o = message.body as? [String: Any] else { replyHandler(nil, "bad request"); return }
        command(o, remote: false, replyHandler)
    }

    /// iPhone/iPad 通过局域网能用的命令；其余（快捷键、剪贴板、文件、钥匙串里的 Key）只在 Mac 上可用
    static let remoteCommands: Set<String> = ["ai", "getSettings", "setSettings", "apiModels"]

    func command(_ o: [String: Any], remote: Bool, _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let cmd = o["cmd"] as? String else { replyHandler(nil, "bad request"); return }
        var o = o
        if remote {
            guard Self.remoteCommands.contains(cmd) else { replyHandler(nil, "这个功能只能在 Mac 上使用。"); return }
            if cmd == "setSettings" {  // 手机上只能换服务和模型；接口地址、Key 只能在 Mac 上改
                o = o.filter { ["cmd", "provider", "ollamaModel", "claudeaiModel", "codexModel", "apiModel"].contains($0.key) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.web.evaluateJavaScript("window.yjAIChanged && yjAIChanged()", completionHandler: nil) }
            }
            o.removeValue(forKey: "apiKey"); o.removeValue(forKey: "key")
        }
        switch cmd {
        case "lanInfo":
            replyHandler(lan.info(), nil)
        case "lanSet":
            if let on = o["on"] as? Bool { defaults.set(on, forKey: "lanOn"); on ? lan.start() : lan.stop() }
            if o["newToken"] as? Bool == true { lan.resetToken() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { replyHandler(self.lan.info(), nil) }
        case "ai":
            ai(o["prompt"] as? String ?? "") { text, err in replyHandler(text, err) }
        case "apiModels":
            apiModels(base: o["base"] as? String ?? apiBase, format: o["format"] as? String ?? apiFormat,
                      key: o["key"] as? String) { replyHandler($0, $1) }
        case "getSettings":
            getSettings { replyHandler($0, nil) }
        case "setSettings":
            if let v = o["provider"] as? String { defaults.set(v, forKey: "provider") }
            if let v = o["ollamaModel"] as? String, !v.isEmpty { defaults.set(v, forKey: "ollamaModel") }
            if let v = o["apiFormat"] as? String { defaults.set(v, forKey: "apiFormat") }
            if let v = o["apiBase"] as? String, !v.isEmpty { defaults.set(v.trimmingCharacters(in: .whitespaces), forKey: "apiBase") }
            if let v = o["apiModel"] as? String { defaults.set(v.trimmingCharacters(in: .whitespaces), forKey: "apiModel") }
            if let v = o["apiPreset"] as? String { defaults.set(v, forKey: "apiPreset") }
            if let v = o["claudeaiModel"] as? String, !v.isEmpty { defaults.set(v, forKey: "claudeaiModel") }
            if let v = o["codexModel"] as? String { defaults.set(v.trimmingCharacters(in: .whitespaces), forKey: "codexModel") }
            if let v = o["apiKey"] as? String { Keychain.set(v, host: apiHost) }
            replyHandler("ok", nil)
        case "hotkey":
            replyHandler(registerHotKey(o["key"] as? String ?? ""), nil)
        case "captureKey":
            replyHandler(registerKey(o["key"] as? String ?? "", id: 2, ref: &captureRef), nil)
        case "axStatus":
            if o["prompt"] as? Bool == true {
                AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            replyHandler(AXIsProcessTrusted(), nil)
        case "speak":   // 朗读单词或句子；读完或被打断时才回复。空文字 = 停止
            speech.stopSpeaking(at: .immediate)
            let text = o["text"] as? String ?? ""
            guard !text.isEmpty else { replyHandler(true, nil); return }
            let u = AVSpeechUtterance(string: text)
            u.voice = AVSpeechSynthesisVoice(language: "en-GB"); u.rate = 0.45
            speech.delegate = self
            speechDone[ObjectIdentifier(u)] = { replyHandler(true, nil) }
            speech.speak(u)
        case "terminal":   // 设置向导：打开「终端」，命令由用户自己粘贴运行
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"))
            replyHandler(true, nil)
        case "clip":
            replyHandler(NSPasteboard.general.string(forType: .string) ?? "", nil)
        case "show":
            showWindow(); replyHandler(true, nil)
        case "tray":
            statusItem?.button?.toolTip = o["tip"] as? String; replyHandler(true, nil)
        case "save":
            saveFile(name: o["filename"] as? String ?? "语境词本.txt", data: o["data"] as? String ?? "") { replyHandler($0, nil) }
        case "sync":
            replyHandler(sync(o["body"] as? String ?? ""), nil)
        case "legacy":
            let u = wordbookDir.appendingPathComponent("语境词本.json")
            replyHandler(try? String(contentsOf: u, encoding: .utf8), nil)
        default:
            replyHandler(nil, "unknown command \(cmd)")
        }
    }

    // MARK: 同步到「单词本」
    func sync(_ body: String) -> String {
        guard !body.isEmpty else { return "empty" }
        var dirs = [wordbookDir]
        if let c = cloudDir { dirs.append(c) }
        for dir in dirs {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let u = dir.appendingPathComponent("语境词本.json")
            if (try? String(contentsOf: u, encoding: .utf8)) == body { continue }
            var err: NSError?
            NSFileCoordinator().coordinate(writingItemAt: u, options: .forReplacing, error: &err) { fu in
                try? Data(body.utf8).write(to: fu, options: .atomic)
            }
        }
        return "ok"
    }

    // MARK: AI 设置
    var provider: String {
        let p = env["YJCB_PROVIDER"] ?? defaults.string(forKey: "provider") ?? "ollama"
        return p == "claude" ? "api" : p  // 旧版的「Claude API」并入通用 API
    }
    // 通用 API：OpenAI 兼容格式（OpenAI、DeepSeek、Kimi、通义千问、智谱、OpenRouter、LM Studio…）或 Anthropic 格式
    var apiFormat: String { env["YJCB_API_FORMAT"] ?? defaults.string(forKey: "apiFormat") ?? (defaults.string(forKey: "apiBase") == nil ? "anthropic" : "openai") }
    var apiBase: String { env["YJCB_API_BASE"] ?? defaults.string(forKey: "apiBase") ?? "https://api.anthropic.com" }
    var apiModel: String {
        if let m = env["YJCB_API_MODEL"] { return m }
        if let m = defaults.string(forKey: "apiModel"), !m.isEmpty { return m }
        return defaults.string(forKey: "apiBase") == nil ? (defaults.string(forKey: "claudeModel") ?? "claude-opus-5-5") : ""
    }
    var apiPreset: String { defaults.string(forKey: "apiPreset") ?? (defaults.string(forKey: "apiBase") == nil ? "anthropic" : "custom") }
    var apiHost: String { URL(string: apiBase)?.host ?? apiBase }
    func apiKey(_ base: String? = nil) -> String? {
        if let k = env["YJCB_API_KEY"] { return k }
        let host = base.flatMap { URL(string: $0)?.host } ?? apiHost
        return Keychain.get(host)
    }
    /// 地址可以填到 /v1 为止，也可以填完整的接口地址
    func endpoint(_ base: String, _ format: String, _ path: String) -> String {
        var b = base.trimmingCharacters(in: .whitespaces)
        while b.hasSuffix("/") { b.removeLast() }
        for tail in ["/chat/completions", "/messages", "/models"] where b.hasSuffix(tail) { b.removeLast(tail.count) }
        if format == "anthropic", !b.hasSuffix("/v1") { b += "/v1" }
        return b + path
    }
    var claudeaiModel: String { defaults.string(forKey: "claudeaiModel") ?? "sonnet" }
    var ollamaBase: String { env["YJCB_OLLAMA"] ?? "http://127.0.0.1:11434" }

    func ollamaModels(_ done: @escaping ([String]?) -> Void) {
        var req = URLRequest(url: URL(string: ollamaBase + "/api/tags")!)
        req.timeoutInterval = 3
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let names = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["models"]
                .flatMap { $0 as? [[String: Any]] }?.compactMap { $0["name"] as? String }
            DispatchQueue.main.async { done(names) }
        }.resume()
    }

    /// 没选过模型时，优先 qwen，其次任何非 embedding 模型
    func pickOllamaModel(_ models: [String]) -> String? {
        if let m = defaults.string(forKey: "ollamaModel"), models.isEmpty || models.contains(m) { return m }
        let usable = models.filter { !$0.contains("embed") }
        return usable.first { $0.hasPrefix("qwen") } ?? usable.first
    }

    func getSettings(_ done: @escaping ([String: Any]) -> Void) {
        ollamaModels { models in
            let ms = models ?? []
            done(["provider": self.provider, "apiFormat": self.apiFormat, "apiBase": self.apiBase,
                  "apiModel": self.apiModel, "apiPreset": self.apiPreset,
                  "ollamaModel": self.pickOllamaModel(ms) ?? "", "ollamaModels": ms,
                  "ollamaUp": models != nil, "hasKey": self.env["YJCB_API_KEY"] != nil || Keychain.has(self.apiHost),
                  "claudeaiModel": self.claudeaiModel, "hasCli": self.claudeCLI() != nil,
                  "codexModel": self.defaults.string(forKey: "codexModel") ?? "", "hasCodex": self.codexCLI() != nil])
        }
    }

    // MARK: AI 请求
    func ai(_ prompt: String, _ done: @escaping (String?, String?) -> Void) {
        if provider == "api" { api(prompt, done) } else if provider == "claudeai" { claudeAI(prompt, done) } else if provider == "codex" { codexAI(prompt, done) } else {
            ollamaModels { models in
                guard let models else {
                    done(nil, "连不上本机 Ollama：请先打开 Ollama 应用；或在上方「取词 AI」改用其他服务。"); return
                }
                guard let m = self.pickOllamaModel(models) else {
                    done(nil, "Ollama 里还没有模型：在终端运行 ollama pull qwen3.5:9b，或在上方「取词 AI」改用其他服务。"); return
                }
                self.ollama(prompt, model: m, think: false, done)
            }
        }
    }

    func post(_ url: String, headers: [String: String], body: [String: Any], timeout: TimeInterval,
              _ done: @escaping (Int, [String: Any]?, Error?) -> Void) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            DispatchQueue.main.async { done(code, json, err) }
        }.resume()
    }

    func ollama(_ prompt: String, model: String, think: Bool?, _ done: @escaping (String?, String?) -> Void) {
        var body: [String: Any] = ["model": model, "stream": false, "format": "json",
                                   "options": ["temperature": 0.2],
                                   "messages": [["role": "user", "content": prompt]]]
        if let think { body["think"] = think }
        post(ollamaBase + "/api/chat", headers: [:], body: body, timeout: 300) { code, json, err in
            if let err { done(nil, "Ollama 请求失败：\(err.localizedDescription)"); return }
            if let e = json?["error"] as? String {
                // 不支持 think 参数的模型：去掉参数重试一次
                if think != nil, e.lowercased().contains("think") { self.ollama(prompt, model: model, think: nil, done); return }
                done(nil, "Ollama：\(e)"); return
            }
            guard let msg = json?["message"] as? [String: Any], let text = msg["content"] as? String else {
                done(nil, "Ollama 返回了无法识别的结果（HTTP \(code)）"); return
            }
            done(text, nil)
        }
    }

    /// claude.ai 账号：调用本机已登录 claude.ai 的 Claude Code 命令行（claude -p），按订阅额度计，不需要 API Key
    var cliPathCache: String?
    func claudeCLI() -> String? {
        if let c = cliPathCache, FileManager.default.isExecutableFile(atPath: c) { return c }
        let home = NSHomeDirectory()
        var found = [home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        if found == nil {  // 用登录 shell 的 PATH 再找一次（npm 全局安装等）
            let p = Process(); let out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-lc", "command -v claude"]
            p.standardOutput = out; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
            let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if s.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: s) { found = s }
        }
        cliPathCache = found
        return found
    }

    /// Codex：调用本机已登录 ChatGPT 账号的 Codex 命令行（codex exec），只读沙盒、不留会话记录
    var codexPathCache: String?
    func codexCLI() -> String? {
        if let c = codexPathCache, FileManager.default.isExecutableFile(atPath: c) { return c }
        let home = NSHomeDirectory()
        var found = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", home + "/.local/bin/codex", home + "/.npm-global/bin/codex"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        if found == nil {
            let p = Process(); let out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-lc", "command -v codex"]
            p.standardOutput = out; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
            let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if s.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: s) { found = s }
        }
        codexPathCache = found
        return found
    }

    func codexAI(_ prompt: String, _ done: @escaping (String?, String?) -> Void) {
        let model = defaults.string(forKey: "codexModel") ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
            let finish: (String?, String?) -> Void = { t, e in DispatchQueue.main.async { done(t, e) } }
            guard let cli = self.codexCLI() else {
                finish(nil, "没有找到 Codex 命令行：在终端安装 Codex 并运行 codex login 登录，或在上方「取词 AI」换一个。"); return
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yjcb-codex")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            func run(ignoreConfig: Bool) -> (Int32, String, String) {
                let outFile = dir.appendingPathComponent("answer-\(UUID().uuidString).txt")
                defer { try? FileManager.default.removeItem(at: outFile) }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: cli)
                p.currentDirectoryURL = dir
                var args = ["exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only", "-C", dir.path,
                            "-o", outFile.path, "--color", "never", "-c", "model_reasoning_effort=\"low\""]
                if ignoreConfig { args.append("--ignore-user-config") }
                if !model.isEmpty { args += ["-m", model] }
                p.arguments = args + ["-"]
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = (cli as NSString).deletingLastPathComponent + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
                p.environment = env
                let inp = Pipe(), log = Pipe()
                p.standardInput = inp; p.standardOutput = log; p.standardError = log
                do { try p.run() } catch { return (-1, "", error.localizedDescription) }
                inp.fileHandleForWriting.write(Data(("Answer only with the JSON requested. Do not run any commands or read any files.\n\n" + prompt).utf8))
                try? inp.fileHandleForWriting.close()
                let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timer)
                let logText = String(data: log.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit(); timer.cancel()
                return (p.terminationStatus, (try? String(contentsOf: outFile, encoding: .utf8)) ?? "", logText)
            }
            var (code, answer, log) = run(ignoreConfig: false)
            // 用户的 ~/.codex/config.toml 和当前版本不兼容时，忽略它再试一次（登录信息不在配置文件里，不受影响）
            // 配置里走的是 Ollama 云模型、但 Ollama 要求登录或额度不足时，也改用 ChatGPT 账号
            let ollamaBlocked = log.contains("ollama.com/plans") || log.contains("Ollama account") || log.contains("usage credits")
            if code != 0, answer.isEmpty, log.contains("config") || log.contains("model_catalog") || ollamaBlocked {
                (code, answer, log) = run(ignoreConfig: true)
            }
            if !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { finish(answer, nil); return }
            let low = log.lowercased()
            if low.contains("login") || low.contains("401") || low.contains("unauthorized") || low.contains("not logged") {
                finish(nil, "Codex 没有登录或登录已过期：打开「终端」运行 codex login 后再试。")
            } else if low.contains("429") || low.contains("rate limit") || low.contains("usage limit") {
                finish(nil, "Codex 用量已达上限，请稍后再试，或在上方「取词 AI」换一个。")
            } else {
                let lastErr = log.split(separator: "\n").last { $0.lowercased().contains("error") }.map(String.init) ?? "退出码 \(code)"
                finish(nil, "Codex 出错：\(lastErr.prefix(200))")
            }
        }
    }

    func claudeAI(_ prompt: String, _ done: @escaping (String?, String?) -> Void) {
        let model = claudeaiModel
        DispatchQueue.global(qos: .userInitiated).async {
            let finish: (String?, String?) -> Void = { t, e in DispatchQueue.main.async { done(t, e) } }
            guard let cli = self.claudeCLI() else {
                finish(nil, "没有找到 Claude Code 命令行：在终端安装后运行 claude 登录 claude.ai 账号，或在「AI 设置」改用其他服务。"); return
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yjcb-claude")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.currentDirectoryURL = dir
            p.arguments = ["-p", "--output-format", "json", "--model", model, "--tools", "",
                           "--no-session-persistence", "--setting-sources", "",
                           "--system-prompt", "You are a precise English dictionary assistant for a Chinese learner. Answer only with the JSON the user asks for."]
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "ANTHROPIC_API_KEY")  // 一定走 claude.ai 账号，而不是 API Key
            env["PATH"] = (cli as NSString).deletingLastPathComponent + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            p.environment = env
            let inp = Pipe(), out = Pipe()
            p.standardInput = inp; p.standardOutput = out; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { finish(nil, "无法启动 Claude Code：\(error.localizedDescription)"); return }
            inp.fileHandleForWriting.write(Data(prompt.utf8)); try? inp.fileHandleForWriting.close()
            let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit(); timer.cancel()
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                finish(nil, p.terminationReason == .uncaughtSignal ? "claude.ai 超过 3 分钟没有回答，请再试一次。"
                                                                  : "Claude Code 返回了无法识别的结果。"); return
            }
            let result = json["result"] as? String ?? ""
            if json["is_error"] as? Bool == true {
                let status = json["api_error_status"] as? Int ?? 0
                let low = result.lowercased()
                if status == 401 || low.contains("authenticate") || low.contains("login") || low.contains("oauth") {
                    finish(nil, "claude.ai 登录已过期：打开「终端」运行 claude，输入 /login 重新登录后再试。")
                } else if status == 429 || low.contains("limit") {
                    finish(nil, "claude.ai 用量已达上限，请稍后再试，或在「AI 设置」切换到其他服务。")
                } else {
                    finish(nil, "claude.ai 出错：\(result.isEmpty ? "未知错误" : result)")
                }
                return
            }
            finish(result, nil)
        }
    }

    func api(_ prompt: String, _ done: @escaping (String?, String?) -> Void) {
        let base = apiBase, format = apiFormat, model = apiModel
        guard URL(string: base)?.host != nil else { done(nil, "API 地址不对：在「AI 设置」里填写，例如 https://api.deepseek.com/v1"); return }
        guard !model.isEmpty else { done(nil, "还没有填写 API 模型名：在「AI 设置」里填写。"); return }
        let key = apiKey() ?? ""
        let local = ["127.0.0.1", "localhost"].contains(URL(string: base)?.host ?? "")
        if key.isEmpty && !local { done(nil, "还没有填写 API Key：点「AI 设置」填写。"); return }
        let fail: (Int, [String: Any]?, Error?) -> String = { code, json, err in
            if let err { return "连不上 API（\(URL(string: base)?.host ?? base)）：\(err.localizedDescription)" }
            let e = json?["error"]
            let m = (e as? [String: Any])?["message"] as? String ?? (e as? String) ?? (json?["message"] as? String) ?? ""
            switch code {
            case 401, 403: return "API Key 无效或没有权限，请在「AI 设置」里检查。\(m.isEmpty ? "" : "（\(m)）")"
            case 404: return "API 地址或模型名不对（HTTP 404）\(m.isEmpty ? "" : "：" + m)"
            case 429: return "请求太频繁或额度用完了，请稍后再试。\(m.isEmpty ? "" : "（\(m)）")"
            case 500...599: return "API 服务暂时出错（HTTP \(code)），请稍后再试。"
            default: return "API 出错（HTTP \(code)）\(m.isEmpty ? "" : "：" + m)"
            }
        }
        if format == "anthropic" {
            var body: [String: Any] = ["model": model, "max_tokens": 16000,
                                       "messages": [["role": "user", "content": prompt]]]
            if URL(string: base)?.host == "api.anthropic.com" { body["output_config"] = ["effort": "low"] }
            post(endpoint(base, format, "/messages"),
                 headers: anthropicHeaders(base, key),
                 body: body, timeout: 180) { code, json, err in
                guard err == nil, code == 200, let json else { done(nil, fail(code, json, err)); return }
                if json["stop_reason"] as? String == "refusal" { done(nil, "模型拒绝回答这个请求。"); return }
                let text = (json["content"] as? [[String: Any]] ?? [])
                    .filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
                done(text, nil)
            }
        } else {
            let body: [String: Any] = ["model": model, "temperature": 0.2, "stream": false,
                                       "messages": [["role": "user", "content": prompt]]]
            post(endpoint(base, format, "/chat/completions"),
                 headers: key.isEmpty ? [:] : ["authorization": "Bearer " + key], body: body, timeout: 180) { code, json, err in
                guard err == nil, code == 200, let json else { done(nil, fail(code, json, err)); return }
                guard let ch = (json["choices"] as? [[String: Any]])?.first,
                      let msg = ch["message"] as? [String: Any] else {
                    done(nil, "API 返回了无法识别的结果。"); return
                }
                var text = msg["content"] as? String ?? ""
                if let parts = msg["content"] as? [[String: Any]] { text = parts.compactMap { $0["text"] as? String }.joined() }
                done(text, nil)
            }
        }
    }

    /// Anthropic 官方只认 x-api-key；其他 Anthropic 格式的转发服务有的认 Bearer，两个都带
    func anthropicHeaders(_ base: String, _ key: String) -> [String: String] {
        var h = ["x-api-key": key, "anthropic-version": "2026-10-21"]
        if URL(string: base)?.host != "api.anthropic.com" { h["authorization"] = "Bearer " + key }
        return h
    }

    /// 读取接口的模型列表（GET /models），给设置面板的「模型」下拉提示用
    func apiModels(base: String, format: String, key: String?, _ done: @escaping ([String]?, String?) -> Void) {
        guard URL(string: base)?.host != nil else { done(nil, "地址不对"); return }
        let k = (key?.isEmpty == false ? key : apiKey(base)) ?? ""
        var req = URLRequest(url: URL(string: endpoint(base, format, "/models"))!)
        req.timeoutInterval = 15
        let h = format == "anthropic" ? anthropicHeaders(base, k) : (k.isEmpty ? [:] : ["authorization": "Bearer " + k])
        for (n, v) in h { req.setValue(v, forHTTPHeaderField: n) }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let ids = (json?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
            DispatchQueue.main.async {
                if let ids, !ids.isEmpty { done(ids.sorted(), nil) }
                else { done(nil, err?.localizedDescription ?? "HTTP \(code)") }
            }
        }.resume()
    }

    // MARK: 持久存储
    func storageShim() -> String {
        var json = "{}"
        if let d = try? Data(contentsOf: dataURL),
           (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] != nil,
           let s = String(data: d, encoding: .utf8) {
            json = s
        }
        return """
        (function(){
          var data = \(json);
          function flush(){ window.webkit.messageHandlers.store.postMessage(JSON.stringify(data)); }
          var store = {
            getItem: function(k){ return Object.prototype.hasOwnProperty.call(data, k) ? data[k] : null; },
            setItem: function(k, v){ v = String(v); if (data[k] === v) return; data[k] = v; flush(); },
            removeItem: function(k){ delete data[k]; flush(); },
            __put: function(k, v){ data[k] = v; },
            clear: function(){ data = {}; flush(); },
            key: function(i){ return Object.keys(data)[i] || null; },
            get length(){ return Object.keys(data).length; }
          };
          Object.defineProperty(window, "localStorage", { value: store, configurable: true });
        })();
        """
    }

    // MARK: 导出
    func saveFile(name: String, data: String, _ done: @escaping (String) -> Void) {
        let p = NSSavePanel()
        p.nameFieldStringValue = name
        p.beginSheetModal(for: window) { r in
            guard r == .OK, let url = p.url else { done("declined"); return }
            do { try Data(data.utf8).write(to: url, options: .atomic); done("ok") } catch { done("failed") }
        }
    }

    // MARK: 页面载入 / 自检（YJCB_SELFTEST=1 打印状态；=ai 再跑一次语境义判断）
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        if let b = pendingSummon { pendingSummon = nil; summon(fromBookmark: b) }
        if let c = pendingCapture { pendingCapture = nil; sendCapture(c) }
        if defaults.bool(forKey: "lanOn") { lan.start() }
        guard let mode = env["YJCB_SELFTEST"] else { return }
        let js: String
        if mode == "capture" {
            js = """
            await new Promise(r => setTimeout(r, 800));
            window.yjCapture({before: "The committee met twice. In the end, Mr. Smith argued that the infor-\\nmation was ", word: "inconclusive",
                              after: " and the vote\\nwas postponed. Nobody objected.", src: "Annual Report", app: "预览"});
            const box = document.querySelector('#sent').value;
            for (let i = 0; i < 50 && window.__yj.count() === 0; i++) await new Promise(r => setTimeout(r, 100));
            const b2 = [...document.querySelectorAll('#toks .t')].find(x => x.textContent === 'postponed'); if (b2) b2.click();
            for (let i = 0; i < 50 && window.__yj.count() < 2; i++) await new Promise(r => setTimeout(r, 100));
            const card = [...document.querySelectorAll('#list .card')].find(c => c.querySelector('.hw').textContent.includes('postponed'));
            const eb = card.querySelector('[data-a="edit"]'); eb.click();
            const si = card.querySelector('.srcEd'); const hadList = si && si.getAttribute('list');
            si.value = 'The Hobbit'; eb.click();
            await new Promise(r => setTimeout(r, 600));
            window.yjCapture({word: "serendipity", app: "Books", copied: true});
            return JSON.stringify({box, count: window.__yj.count(), words: window.__yj.words().map(w => w.word + ':' + JSON.stringify(w.senses[0].ex)),
                                   wordField: document.querySelector('#word').value, status: document.querySelector('#status').textContent,
                                   cp: document.querySelector('#cpMsg').textContent, hadList, srcOptions: document.querySelectorAll('#srcList option').length});
            """
        } else if mode == "ai" {
            js = """
            await new Promise(r => setTimeout(r, 800));
            const t0 = Date.now();
            const r = await window.__yj.record("The company decided to run a new campaign next spring.", "run");
            const models = await window.webkit.messageHandlers.native.postMessage({cmd: "apiModels"}).then(m => m.length, e => String(e));
            return JSON.stringify({word: r.word, zh: r.sense.zh, isNew: r.isNew, count: window.__yj.count(), ms: Date.now() - t0,
                                   status: document.querySelector('#status').textContent, models});
            """
        } else {
            js = """
            await new Promise(r => setTimeout(r, 1200));
            return JSON.stringify({count: window.__yj.count(), status: document.querySelector('#status').textContent,
                                   stored: localStorage.getItem('yj-words') !== null,
                                   cards: [...document.querySelectorAll('#list .card .hw')].map(h => h.textContent),
                                   hotkey: document.querySelector("#dkMsg").textContent, quick: document.querySelector("#aiQuick").value});
            """
        }
        webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in
            switch result {
            case .success(let v): print("SELFTEST", v)
            case .failure(let e): print("SELFTEST ERROR", e)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        }
    }

    // MARK: 弹窗、文件选择
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert(); a.messageText = message; a.addButton(withTitle: "好")
        a.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = NSAlert(); a.messageText = message
        a.addButton(withTitle: "确定"); a.addButton(withTitle: "取消")
        a.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = parameters.allowsMultipleSelection
        p.canChooseDirectories = false
        p.beginSheetModal(for: window) { completionHandler($0 == .OK ? p.urls : nil) }
    }

    // 页面里的外部链接用默认浏览器打开
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = action.request.url, ["http", "https"].contains(u.scheme ?? "") {
            NSWorkspace.shared.open(u); decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    // MARK: 菜单
    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 语境词本", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "在访达中显示数据文件", action: #selector(revealData), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 语境词本", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 语境词本", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: "显示")
        view.addItem(withTitle: "重新载入", action: #selector(reload), keyEquivalent: "r")
        view.addItem(withTitle: "进入全屏幕", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = view

        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "窗口")
        win.addItem(withTitle: "最小化", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = win
        NSApp.windowsMenu = win

        NSApp.mainMenu = main
    }

    @objc func reload() { web.reload() }
    @objc func revealData() {
        if !FileManager.default.fileExists(atPath: dataURL.path) { try? "{}".write(to: dataURL, atomically: true, encoding: .utf8) }
        NSWorkspace.shared.activateFileViewerSelecting([dataURL])
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()


// MARK: - 局域网访问：同一个 Wi-Fi 下的 iPhone/iPad 用浏览器打开 Mac 上的词本
final class LanServer {
    unowned let app: AppDelegate
    var listener: NWListener?
    var port: UInt16 = 0
    var rev = 1
    var inbox: (text: String, at: Date)?   // 快捷指令发来的文字，等手机上的页面来取
    var lastError = ""
    let q = DispatchQueue(label: "yjcb.lan")
    init(app: AppDelegate) { self.app = app }

    var token: String {
        if let t = app.defaults.string(forKey: "lanToken"), t.count >= 16 { return t }
        return resetToken()
    }
    @discardableResult func resetToken() -> String {
        let chars = Array("abcdefghjkmnpqrstuvwxyz23456789")
        let t = String((0..<20).map { _ in chars.randomElement()! })
        app.defaults.set(t, forKey: "lanToken")
        return t
    }
    var hostName: String {
        (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" } ?? ProcessInfo.processInfo.hostName
    }
    /// 本机在局域网里的 IPv4 地址（.local 名字解析不了时用）
    var ipAddress: String? {
        var addr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addr) == 0, let first = addr else { return nil }
        defer { freeifaddrs(addr) }
        var best: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard ifa.ifa_addr.pointee.sa_family == UInt8(AF_INET), let name = String(validatingUTF8: ifa.ifa_name), name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(ifa.ifa_addr, socklen_t(ifa.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254") { best = best ?? ip; if name == "en0" { best = ip } }
        }
        return best
    }
    /// Tailscale 给这台 Mac 的地址（100.64.0.0/10，在 utun 网卡上）：换到任何网络、手机用蜂窝数据都能连
    var tailscaleAddress: String? {
        var addr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addr) == 0, let first = addr else { return nil }
        defer { freeifaddrs(addr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  ifa.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let v4 = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard v4 >> 24 == 100, (v4 >> 16) & 0xC0 == 0x40 else { continue }  // 100.64.x.x – 100.127.x.x
            return "\(v4 >> 24).\((v4 >> 16) & 255).\((v4 >> 8) & 255).\(v4 & 255)"
        }
        return nil
    }
    func url(_ host: String) -> String { "http://\(host):\(port)/?t=\(token)" }

    func info() -> [String: Any] {
        let on = listener != nil && port != 0
        var o: [String: Any] = ["on": on, "enabled": app.defaults.bool(forKey: "lanOn"), "error": lastError]
        if on {
            o["url"] = url(hostName)
            if let ip = ipAddress { o["ipUrl"] = url(ip) }
            o["qr"] = qr(o["ipUrl"] as? String ?? url(hostName)) ?? ""
            if let ts = tailscaleAddress { o["tsUrl"] = url(ts); o["tsQr"] = qr(url(ts)) ?? "" }
        }
        return o
    }

    func qr(_ text: String) -> String? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage"); f.setValue("M", forKey: "inputCorrectionLevel")
        guard let img = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSBitmapImageRep(ciImage: img)
        return rep.representation(using: .png, properties: [:]).map { "data:image/png;base64," + $0.base64EncodedString() }
    }

    func start(_ ports: ArraySlice<UInt16> = [8765, 8766, 8767, 8768]) {
        guard listener == nil else { return }
        lastError = ""
        guard let p = ports.first, let l = try? NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: p)!) else {
            lastError = "没有可用的端口"; return }
        l.service = NWListener.Service(name: "语境词本", type: "_http._tcp")
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard case .failed(let e) = st else { return }
            DispatchQueue.main.async {
                guard let self, self.listener === l else { return }
                self.stop()
                if ports.count > 1 { self.start(ports.dropFirst()) } else { self.lastError = e.localizedDescription }  // 端口被占用：换下一个
            }
        }
        l.start(queue: q)
        listener = l; port = p
        app.clog("lan on port \(p)")
    }
    func stop() { listener?.cancel(); listener = nil; port = 0 }

    // 极简 HTTP/1.1：读完头和 Content-Length 指定的正文，回一个响应后关闭连接
    func serve(_ c: NWConnection) {
        c.start(queue: q)
        var buf = Data()
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, done, err in
                guard let self else { c.cancel(); return }
                if let d { buf.append(d) }
                if buf.count > 8 << 20 { c.cancel(); return }
                if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                    let len = head.split(separator: "\r\n").compactMap { l -> Int? in
                        let p = l.split(separator: ":", maxSplits: 1); return p.count == 2 && p[0].lowercased() == "content-length" ? Int(p[1].trimmingCharacters(in: .whitespaces)) : nil
                    }.first ?? 0
                    let body = buf[r.upperBound...]
                    if body.count >= len { self.handle(head, Data(body.prefix(len)), c); return }
                }
                if done || err != nil { c.cancel(); return }
                read()
            }
        }
        read()
    }

    func respond(_ c: NWConnection, _ code: Int, _ type: String, _ body: Data, _ extra: [String] = []) {
        let status = [200: "OK", 302: "Found", 400: "Bad Request", 403: "Forbidden", 404: "Not Found"][code] ?? "OK"
        var h = ["HTTP/1.1 \(code) \(status)", "Content-Type: \(type)", "Content-Length: \(body.count)",
                 "Cache-Control: no-store", "Connection: close", "X-Content-Type-Options: nosniff"]
        h += extra
        var out = Data((h.joined(separator: "\r\n") + "\r\n\r\n").utf8); out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
    func json(_ c: NWConnection, _ o: Any) {
        respond(c, 200, "application/json; charset=utf-8", (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8))
    }

    func handle(_ head: String, _ body: Data, _ c: NWConnection) {
        let lines = head.split(separator: "\r\n").map(String.init)
        let parts = (lines.first ?? "").split(separator: " ").map(String.init)
        guard parts.count >= 2 else { respond(c, 400, "text/plain", Data()); return }
        let method = parts[0], comps = URLComponents(string: parts[1])
        let path = comps?.path ?? "/"
        let cookie = lines.first { $0.lowercased().hasPrefix("cookie:") } ?? ""
        let qt = comps?.queryItems?.first { $0.name == "t" }?.value
        let authed = qt == token || cookie.contains("yjt=\(token)")
        guard authed else {
            respond(c, 403, "text/html; charset=utf-8", Data("<meta name=viewport content='width=device-width'><p style='font:17px -apple-system;padding:24px'>请用 Mac 上「语境词本 → 手机访问」里的链接或二维码打开。</p><p style='font:15px -apple-system;padding:0 24px;color:#666'>从别的设备同步过来的旧书签不带配对码：在这台设备上重新扫一次 Mac 上的二维码，再重新收藏或添加到主屏幕。</p>".utf8)); return
        }
        let setCookie = "Set-Cookie: yjt=\(token); Path=/; Max-Age=31536000; SameSite=Lax; HttpOnly"
        switch (method, path) {
        case ("GET", "/"):
            DispatchQueue.main.async {
                let html = self.page()
                self.q.async { self.respond(c, 200, "text/html; charset=utf-8", Data(html.utf8), [setCookie]) }
            }
        case ("GET", "/icon.png"):
            DispatchQueue.main.async {
                let d = NSImage(named: "AppIcon").flatMap { img -> Data? in
                    let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 180, pixelsHigh: 180, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
                    img.draw(in: NSRect(x: 0, y: 0, width: 180, height: 180)); NSGraphicsContext.restoreGraphicsState()
                    return r.representation(using: .png, properties: [:])
                } ?? Data()
                self.q.async { self.respond(c, 200, "image/png", d) }
            }
        case ("GET", "/api/rev"):
            json(c, ["rev": rev])
        case ("GET", "/api/data"):
            DispatchQueue.main.async { let d = self.shared(); self.q.async { self.json(c, ["rev": self.rev, "data": d]) } }
        case ("POST", "/api/store"):
            guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let k = o["k"] as? String,
                  ["yj-words", "yj-queue"].contains(k), let v = o["v"] as? String else { respond(c, 400, "text/plain", Data()); return }
            DispatchQueue.main.async {
                var all = ((try? Data(contentsOf: self.app.dataURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
                all[k] = v
                if let d = try? JSONSerialization.data(withJSONObject: all) { try? d.write(to: self.app.dataURL, options: .atomic) }
                self.rev += 1
                let r = self.rev
                self.app.remoteStored(k, v)
                self.q.async { self.json(c, ["rev": r]) }
            }
        case ("POST", "/api/inbox"):
            var text = String(decoding: body, as: UTF8.self)
            if text.hasPrefix("{\\rtf"), let a = try? NSAttributedString(data: body, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil) { text = a.string }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            inbox = text.isEmpty ? nil : (text, Date())
            DispatchQueue.main.async { self.app.clog("inbox POST body=\(body.count) text=\(text.count)") }
            json(c, ["ok": !text.isEmpty, "length": text.count])
        case ("GET", "/api/inbox"):
            let t = inbox.flatMap { Date().timeIntervalSince($0.at) < 600 ? $0.text : nil }
            inbox = nil
            DispatchQueue.main.async { self.app.clog("inbox GET text=\(t?.count ?? -1)") }
            json(c, ["text": (t as Any?) ?? NSNull()])
        case ("POST", "/api/native"):
            guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { respond(c, 400, "text/plain", Data()); return }
            DispatchQueue.main.async {
                self.app.command(o, remote: true) { v, e in
                    self.q.async { self.json(c, e.map { ["error": $0] } ?? ["value": v ?? NSNull()]) }
                }
            }
        default:
            respond(c, 404, "text/plain", Data("not found".utf8))
        }
    }

    /// 两端共用的数据：只有词表和待补队列；界面设置（快捷键、草稿等）各端自己存
    func shared() -> [String: String] {
        let all = ((try? Data(contentsOf: app.dataURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        var o: [String: String] = [:]
        for k in ["yj-words", "yj-queue"] { if let v = all[k] as? String { o[k] = v } }
        return o
    }

    /// 给浏览器的页面：index.html 前面插一段桥接脚本（数据和 AI 都走这台 Mac）
    func page() -> String {
        guard let u = Bundle.main.url(forResource: "index", withExtension: "html"),
              var html = try? String(contentsOf: u, encoding: .utf8) else { return "missing" }
        let data = (try? JSONSerialization.data(withJSONObject: shared())).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let safe = data.replacingOccurrences(of: "</", with: "<\\/")
        let bridge = """
        <meta name="apple-mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-title" content="语境词本">
        <link rel="apple-touch-icon" href="/icon.png">
        <script>
        (function(){
          window.YJ_REMOTE = true; window.YJ_TOKEN = "\(token)";
          // 配对码留在地址里：收藏、添加到主屏幕、iCloud 同步到别的设备的书签都带着它（Cookie 不会跟着同步）
          var shared = \(safe), rev = \(rev), real = window.localStorage, SH = {"yj-words":1, "yj-queue":1};
          function put(k, v){ return fetch('/api/store', {method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({k:k, v:v})})
            .then(function(r){ return r.json(); }).then(function(j){ if (j.rev) rev = j.rev; }); }
          var store = {
            getItem: function(k){ if (SH[k]) return Object.prototype.hasOwnProperty.call(shared, k) ? shared[k] : null; try { return real.getItem(k); } catch(e){ return null; } },
            setItem: function(k, v){ v = String(v); if (SH[k]) { if (shared[k] === v) return; shared[k] = v; put(k, v); return; } try { real.setItem(k, v); } catch(e){} },
            removeItem: function(k){ if (!SH[k]) try { real.removeItem(k); } catch(e){} },
            __put: function(k, v){ shared[k] = v; },
            key: function(i){ return null; }, get length(){ return 0; }
          };
          Object.defineProperty(window, "localStorage", { value: store, configurable: true });
          window.webkit = { messageHandlers: { native: { postMessage: function(o){
            return fetch('/api/native', {method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(o)})
              .then(function(r){ if (!r.ok) throw new Error('连不上 Mac 上的语境词本（' + r.status + '）'); return r.json(); },
                    function(){ throw new Error('连不上 Mac 上的语境词本：确认 Mac 开着、和这台设备在同一个 Wi-Fi。'); })
              .then(function(j){ if (j.error) throw new Error(j.error); return j.value; });
          } } } };
          // Mac 那边改了词表：换上新数据
          function poll(){
            if (document.hidden) return;
            fetch('/api/rev').then(function(r){ return r.json(); }).then(function(j){
              if (j.rev === rev) return;
              return fetch('/api/data').then(function(r){ return r.json(); }).then(function(d){
                rev = d.rev; for (var k in d.data) { if (shared[k] !== d.data[k]) { shared[k] = d.data[k]; window.yjReload && window.yjReload(k, d.data[k]); } }
              });
            }).catch(function(){});
          }
          setInterval(poll, 3000); document.addEventListener('visibilitychange', poll);
        })();
        </script>
        """
        if let r = html.range(of: "<head>") { html.insert(contentsOf: "\n" + bridge, at: r.upperBound) }
        return html
    }
}
