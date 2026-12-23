import Foundation

/// 从 Apple 图书资料库里的 EPUB 原文补全取词的上下文。
/// 图书只把当前这一页的文字交给辅助功能，句子从上一页开始时会缺前半句；
/// 自己导入、没有加密的 EPUB 在资料库里是解开的文件夹，直接读原文就能补全。
enum BookText {
    static var libraries: [URL] {
        let h = FileManager.default.homeDirectoryForCurrentUser
        return [h.appendingPathComponent("Library/Mobile Documents/iCloud~com~apple~iBooks/Documents"),
                h.appendingPathComponent("Library/Containers/com.apple.BKAgentService/Data/Documents/iBooks/Books")]
    }

    /// 只比较字母和数字：书名里的撇号、冒号在文件夹名里常被去掉
    static func key(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static var cache: (URL, String)?
    static var miss: [String: Date] = [:]

    /// 按书名找到 EPUB 文件夹（加密的商店书跳过）
    static func find(title: String) -> URL? {
        let k = key(title)
        guard k.count >= 3 else { return nil }
        if let t = miss[k], Date().timeIntervalSince(t) < 300 { return nil }
        let fm = FileManager.default
        var hit: URL?
        // 只看文件夹名，不读任何文件（书名里的标点已在比较时忽略）：只在 iCloud 里的书一读就会触发下载、卡住取词
        outer: for lib in libraries {
            guard let items = try? fm.contentsOfDirectory(at: lib, includingPropertiesForKeys: nil) else { continue }
            for u in items where u.pathExtension.lowercased() == "epub" && key(u.deletingPathExtension().lastPathComponent) == k {
                var dir: ObjCBool = false
                guard fm.fileExists(atPath: u.path, isDirectory: &dir), dir.boolValue else { continue }
                if fm.fileExists(atPath: u.appendingPathComponent("META-INF/sinf.xml").path) { continue }  // 商店书：加密
                hit = u; break outer
            }
        }
        if hit == nil { miss[k] = Date() }
        return hit
    }

    /// 文件内容已经在本机（只在 iCloud 里的文件是 dataless 占位：读它会触发下载）。用 lstat 的标志判断，不经过 iCloud
    static func isLocal(_ u: URL) -> Bool {
        var st = stat()
        guard lstat(u.path, &st) == 0 else { return false }
        return st.st_flags & 0x40000000 == 0  // SF_DATALESS
    }

    static func attr(_ tag: String, _ name: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\\b" + name + "\\s*=\\s*[\"']([^\"']*)[\"']", options: .caseInsensitive),
              let m = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)), let r = Range(m.range(at: 1), in: tag) else { return nil }
        return String(tag[r])
    }
    static func tags(_ s: String, _ name: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "<(?:[a-z]+:)?" + name + "\\b[^>]*>", options: .caseInsensitive) else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range, in: s).map { String(s[$0]) } }
    }

    /// 整本书的纯文本，按阅读顺序；段落之间是空行
    static func text(of book: URL) -> String? {
        if let c = cache, c.0 == book { return c.1 }
        guard isLocal(book.appendingPathComponent("META-INF/container.xml")),
              let container = try? String(contentsOf: book.appendingPathComponent("META-INF/container.xml"), encoding: .utf8),
              let opfPath = tags(container, "rootfile").compactMap({ attr($0, "full-path") }).first,
              let opf = try? String(contentsOf: book.appendingPathComponent(opfPath), encoding: .utf8) else { return nil }
        let base = book.appendingPathComponent(opfPath).deletingLastPathComponent()
        var href: [String: String] = [:]
        for t in tags(opf, "item") { if let id = attr(t, "id"), let h = attr(t, "href") { href[id] = h } }
        var out: [String] = []
        for t in tags(opf, "itemref") {
            guard let id = attr(t, "idref"), let h = href[id]?.removingPercentEncoding,
                  isLocal(base.appendingPathComponent(h)),
                  let html = try? String(contentsOf: base.appendingPathComponent(h), encoding: .utf8) else { continue }
            out.append(plain(html))
        }
        let s = out.joined(separator: "\n\n")
        guard s.count > 200 else { return nil }
        cache = (book, s)
        return s
    }

    static func plain(_ html: String) -> String {
        var s = html
        func sub(_ p: String, _ r: String) { s = s.replacingOccurrences(of: p, with: r, options: [.regularExpression, .caseInsensitive]) }
        sub("<head[\\s\\S]*?</head>", ""); sub("<(script|style)[\\s\\S]*?</\\1>", "")
        sub("<rt>[\\s\\S]*?</rt>", "")
        sub("\\s+", " ")
        sub("<br\\s*/?>", "\n")
        sub("</?(p|div|h[1-6]|li|blockquote|section|tr|table|ul|ol|figure|figcaption|hr)\\b[^>]*>", "\n\n")
        sub("<[^>]+>", "")
        for (e, r) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"),
                       ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"), ("&rsquo;", "’"), ("&lsquo;", "‘"),
                       ("&rdquo;", "”"), ("&ldquo;", "“")] { s = s.replacingOccurrences(of: e, with: r) }
        if let re = try? NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);") {
            let ns = s as NSString
            var out = "", last = 0
            for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let hex = ns.substring(with: m.range(at: 1)) == "x", num = ns.substring(with: m.range(at: 2))
                if let v = UInt32(num, radix: hex ? 16 : 10), let u = Unicode.Scalar(v) { out += String(Character(u)) }
                last = m.range.location + m.range.length
            }
            s = out + ns.substring(from: last)
        }
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        sub("[ \\t]*\\n[ \\t]*", "\n"); sub("\\n{3,}", "\n\n"); sub(" {2,}", " ")
        return s
    }

    /// 只留字母和数字（小写）的骨架，并记下每个字符在原文里的位置。阅读器给的文字和原文在空格、引号、
    /// 连字符上常有出入（"cansay"），用骨架比对就不受影响
    static func skeleton(_ s: String) -> ([UInt16], [Int]) {
        let ns = s as NSString, low = s.lowercased() as NSString
        let src = low.length == ns.length ? low : ns
        var sk: [UInt16] = [], pos: [Int] = []
        sk.reserveCapacity(ns.length); pos.reserveCapacity(ns.length)
        let alnum = CharacterSet.alphanumerics
        for i in 0..<src.length {
            let c = src.character(at: i)
            if let u = Unicode.Scalar(c), alnum.contains(u) { sk.append(c); pos.append(i) }
        }
        return (sk, pos)
    }

    static var skCache: (URL, [UInt16], [Int])?

    /// 在书里找到取到的这段（选中的词连同前后几十个字），返回原文里更完整的上下文
    static func expand(title: String, _ b: String, _ w: String, _ a: String, span: Int = 1500) -> (String, String, String)? {
        guard let book = find(title: title), let full = text(of: book) else { return nil }
        let sk: [UInt16], pos: [Int]
        if let c = skCache, c.0 == book { sk = c.1; pos = c.2 } else { (sk, pos) = skeleton(full); skCache = (book, sk, pos) }
        let wk = skeleton(w).0
        guard !wk.isEmpty else { return nil }
        let bk = skeleton(b).0, ak = skeleton(a).0
        // 先用较长的一段比对，找不到再逐步缩短（前后文可能只有一边）
        for (nb, na) in [(60, 60), (40, 40), (0, 60), (60, 0), (25, 25), (0, 30), (30, 0)] {
            let pb = Array(bk.suffix(nb)), pa = Array(ak.prefix(na))
            guard pb.count + pa.count >= min(30, nb + na), pb.count + pa.count > 0 || nb + na == 0 else { continue }
            let probe = pb + wk + pa
            let hits = find(probe, in: sk, max: 2)
            guard hits.count == 1, let at = hits.first else { continue }
            let ws = pos[at + pb.count], we = pos[at + pb.count + wk.count - 1] + 1
            let ns = full as NSString
            let lo = max(0, ws - span), hi = min(ns.length, we + span)
            return (ns.substring(with: NSRange(location: lo, length: ws - lo)),
                    ns.substring(with: NSRange(location: ws, length: we - ws)),
                    ns.substring(with: NSRange(location: we, length: hi - we)))
        }
        return nil
    }

    static func find(_ p: [UInt16], in s: [UInt16], max: Int) -> [Int] {
        guard !p.isEmpty, p.count <= s.count else { return [] }
        var out: [Int] = [], i = 0
        let first = p[0], n = p.count, limit = s.count - n
        while i <= limit {
            if s[i] == first {
                var j = 1
                while j < n && s[i + j] == p[j] { j += 1 }
                if j == n { out.append(i); if out.count >= max { break } }
            }
            i += 1
        }
        return out
    }
}
