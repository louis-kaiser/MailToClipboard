import AppKit
import Carbon
import Foundation
import QuartzCore

// MARK: - Logging

func logMessage(_ message: String) {
    NSLog("[MailToClipboard] %@", message)
}

// MARK: - MIME parsing + body extraction (pure, self-tested via --self-test)

enum TextExtract {

    // MARK: HTML

    static func decodeEntities(_ s: String) -> String {
        var out = s

        // Numeric entities: &#123; and &#x1F600;
        if let re = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|\\d+);") {
            let ns = out as NSString
            var built = ""
            var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                built += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let token = ns.substring(with: m.range(at: 1))
                var scalar: UInt32? = nil
                if token.hasPrefix("x") || token.hasPrefix("X") {
                    scalar = UInt32(token.dropFirst(), radix: 16)
                } else {
                    scalar = UInt32(token, radix: 10)
                }
                if let v = scalar, let sc = UnicodeScalar(v) {
                    built.unicodeScalars.append(sc)
                } else {
                    built += ns.substring(with: m.range)
                }
                last = m.range.location + m.range.length
            }
            built += ns.substring(with: NSRange(location: last, length: ns.length - last))
            out = built
        }

        let named: [(String, String)] = [
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&apos;", "'"), ("&#39;", "'"), ("&copy;", "©"), ("&reg;", "®"),
            ("&trade;", "™"), ("&hellip;", "…"), ("&mdash;", "—"), ("&ndash;", "–"),
            ("&lsquo;", "‘"), ("&rsquo;", "’"), ("&ldquo;", "“"), ("&rdquo;", "”"),
            ("&euro;", "€"), ("&pound;", "£"), ("&yen;", "¥"), ("&cent;", "¢"),
            ("&laquo;", "«"), ("&raquo;", "»"), ("&middot;", "·"), ("&bull;", "•"),
            ("&deg;", "°"), ("&plusmn;", "±"),
        ]
        for (entity, value) in named {
            out = out.replacingOccurrences(of: entity, with: value)
        }
        // &amp; last, so "&amp;lt;" decodes to "&lt;" (literal), not "<".
        out = out.replacingOccurrences(of: "&amp;", with: "&")
        return out
    }

    static func regexReplace(_ input: String, _ pattern: String, _ template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return input
        }
        return re.stringByReplacingMatches(in: input, range: NSRange(input.startIndex..., in: input), withTemplate: template)
    }

    // MARK: MIME (fallback for HTML-only mails where Mail gives no plain text)

    /// Last-resort body text: the MIME plain part if present, else the
    /// Markdown rendering of the HTML part.
    static func plainText(fromSource source: String) -> String {
        let parsed = parsePart(source)
        if !parsed.plains.isEmpty {
            return parsed.plains.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return htmlMarkdown(fromSource: source) ?? ""
    }

    /// Markdown rendering of the HTML part(s), or nil if the message has no
    /// (non-empty) HTML part. Preferred over any plain part when present.
    static func htmlMarkdown(fromSource source: String) -> String? {
        let parsed = parsePart(source)
        let parts = parsed.htmls.map { HTMLMarkdown.convert($0) }.filter { !$0.isEmpty }
        if parts.isEmpty { return nil }
        return parts.joined(separator: "\n\n")
    }

    /// Clean semantic HTML fragment of the HTML part(s), or nil if none.
    /// This is the clipboard's HTML representation: WYSIWYG editors parse it
    /// on paste into real formatting marks.
    static func htmlFragment(fromSource source: String) -> String? {
        let parsed = parsePart(source)
        let parts = parsed.htmls.map { HTMLMarkdown.htmlFragment($0) }.filter { !$0.isEmpty }
        if parts.isEmpty { return nil }
        return parts.joined(separator: "\n")
    }

    /// Minimal semantic HTML for a plain-text body (paragraphs split on blank
    /// lines, single newlines become <br>), so rich/WYSIWYG paste still gets
    /// proper block structure instead of literal text lines.
    static func htmlFromPlainText(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let paragraphs = normalized.components(separatedBy: "\n\n")
        let rendered = paragraphs.map { para -> String in
            let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "" }
            let escaped = trimmed
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\n", with: "<br>")
            return "<p>" + escaped + "</p>"
        }.filter { !$0.isEmpty }
        return rendered.joined(separator: "\n")
    }

    private struct ParsedPart {
        var plains: [String] = []
        var htmls: [String] = []
        mutating func merge(_ other: ParsedPart) {
            plains += other.plains
            htmls += other.htmls
        }
    }

    private static func splitHeadBody(_ raw: String) -> (head: String, body: String) {
        if let r = raw.range(of: "\r\n\r\n") {
            return (String(raw[..<r.lowerBound]), String(raw[r.upperBound...]))
        }
        if let r = raw.range(of: "\n\n") {
            return (String(raw[..<r.lowerBound]), String(raw[r.upperBound...]))
        }
        return (raw, "")
    }

    private static func parseHeaders(_ head: String) -> [String: String] {
        // Unfold continuation lines (starting with space/tab).
        var unfolded = head.replacingOccurrences(of: "\r\n", with: "\n")
        unfolded = unfolded.replacingOccurrences(of: "\n\t", with: " ")
        unfolded = unfolded.replacingOccurrences(of: "\n ", with: " ")
        var dict: [String: String] = [:]
        for line in unfolded.components(separatedBy: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { dict[name] = value }
        }
        return dict
    }

    private static func paramValue(_ name: String, in headerValue: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|([^;\\s]+))", options: [.caseInsensitive]) else {
            return nil
        }
        let ns = headerValue as NSString
        guard let m = re.firstMatch(in: headerValue, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 2 else { return nil }
        for i in 1...2 where m.range(at: i).location != NSNotFound {
            return ns.substring(with: m.range(at: i))
        }
        return nil
    }

    private static func parsePart(_ raw: String) -> ParsedPart {
        var result = ParsedPart()
        let (head, body) = splitHeadBody(raw)
        let headers = parseHeaders(head)
        // Parameters (esp. boundary=) are case-sensitive — extract them from
        // the raw value, never from a lowercased copy.
        let contentTypeRaw = headers["content-type"] ?? "text/plain"
        let contentType = contentTypeRaw.lowercased()
        let mainType = contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
        let encoding = (headers["content-transfer-encoding"] ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        let charset = paramValue("charset", in: contentTypeRaw)

        if mainType.hasPrefix("multipart/"),
           let boundary = paramValue("boundary", in: contentTypeRaw), !boundary.isEmpty {
            let segments = body.components(separatedBy: "--" + boundary)
            for (idx, segment) in segments.enumerated() where idx > 0 {
                if segment.hasPrefix("--") { break } // end marker
                var seg = segment
                if seg.hasPrefix("\r\n") { seg = String(seg.dropFirst(2)) }
                else if seg.hasPrefix("\n") { seg = String(seg.dropFirst(1)) }
                if seg.hasSuffix("\r\n") { seg = String(seg.dropLast(2)) }
                else if seg.hasSuffix("\n") { seg = String(seg.dropLast(1)) }
                if seg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                result.merge(parsePart(seg))
            }
            return result
        }

        let decoded = decodeBody(body, encoding: encoding, charset: charset)
        if mainType == "text/html" {
            result.htmls.append(decoded)
        } else if mainType.hasPrefix("text/") {
            result.plains.append(decoded)
        }
        // Non-text parts (attachments etc.) are intentionally ignored.
        return result
    }

    private static func decodeBody(_ body: String, encoding: String, charset: String?) -> String {
        let bytes: [UInt8]
        switch encoding {
        case "base64":
            let cleaned = body.filter { !$0.isWhitespace }
            bytes = [UInt8](Data(base64Encoded: cleaned, options: []) ?? Data())
        case "quoted-printable":
            bytes = decodeQuotedPrintable(body)
        default:
            bytes = [UInt8](body.utf8)
        }
        let data = Data(bytes)
        let encodingsByName: [String: String.Encoding] = [
            "utf-8": .utf8, "utf8": .utf8, "us-ascii": .ascii,
            "iso-8859-1": .isoLatin1, "iso8859-1": .isoLatin1, "latin1": .isoLatin1,
            "windows-1252": .windowsCP1252, "cp1252": .windowsCP1252,
            "shift_jis": .shiftJIS, "shift-jis": .shiftJIS, "sjis": .shiftJIS,
            "iso-8859-15": .isoLatin2, "windows-1250": .windowsCP1250,
        ]
        if let charset, let enc = encodingsByName[charset.lowercased()],
           let s = String(data: data, encoding: enc) {
            return s
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeQuotedPrintable(_ body: String) -> [UInt8] {
        let input = [UInt8](body.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(input.count)
        var i = 0
        func hexVal(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48
            case 65...70: return b - 55   // A-F
            case 97...102: return b - 87  // a-f
            default: return nil
            }
        }
        while i < input.count {
            let b = input[i]
            if b == 61 { // '='
                // Soft line break: =\r\n or =\n
                if i + 2 < input.count, input[i + 1] == 13, input[i + 2] == 10 {
                    i += 3
                    continue
                }
                if i + 1 < input.count, input[i + 1] == 10 {
                    i += 2
                    continue
                }
                if i + 1 < input.count, input[i + 1] == 13 {
                    i += 2
                    continue
                }
                if i + 2 < input.count, let hi = hexVal(input[i + 1]), let lo = hexVal(input[i + 2]) {
                    out.append(hi << 4 | lo)
                    i += 3
                    continue
                }
                out.append(b)
                i += 1
            } else {
                out.append(b)
                i += 1
            }
        }
        return out
    }
}

// MARK: - HTML -> Markdown

enum HTMLMarkdown {

    private final class HNode {
        let name: String
        let attrs: [String: String]
        let text: String?
        var children: [HNode] = []
        init(name: String, attrs: [String: String]) {
            self.name = name
            self.attrs = attrs
            self.text = nil
        }
        init(text: String) {
            self.name = ""
            self.attrs = [:]
            self.text = text
        }
        var isText: Bool { text != nil }
    }

    static func convert(_ html: String) -> String {
        cleanup(renderChildren(parse(html)))
    }

    // MARK: Parsing

    private static let voidElements: Set<String> = [
        "br", "hr", "img", "meta", "link", "input", "col", "wbr", "source", "area", "base",
    ]

    private static func parse(_ html: String) -> [HNode] {
        let chars = Array(html)
        let root = HNode(name: "#root", attrs: [:])
        var stack: [HNode] = [root]
        var i = 0
        var textStart = 0

        func flushText(upto: Int) {
            if upto > textStart {
                let s = String(chars[textStart..<upto])
                if !s.isEmpty {
                    stack[stack.count - 1].children.append(HNode(text: TextExtract.decodeEntities(s)))
                }
            }
        }
        func startsWith(_ prefix: String, at pos: Int) -> Bool {
            let p = Array(prefix)
            guard pos + p.count <= chars.count else { return false }
            for k in 0..<p.count where chars[pos + k] != p[k] { return false }
            return true
        }

        while i < chars.count {
            guard chars[i] == "<" else { i += 1; continue }
            let nextIdx = i + 1
            var valid = false
            if nextIdx < chars.count {
                let n = chars[nextIdx]
                valid = n.isLetter || n == "/" || n == "!" || n == "?"
            }
            guard valid else { i += 1; continue }

            flushText(upto: i)
            var next = chars.count

            if startsWith("<!--", at: i) {
                var j = i + 4
                while j + 2 < chars.count && !(chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">") { j += 1 }
                next = min(j + 3, chars.count)
            } else {
                // Find '>' respecting quoted attribute values.
                var j = i + 1
                var quote: Character? = nil
                while j < chars.count {
                    let c = chars[j]
                    if let q = quote {
                        if c == q { quote = nil }
                    } else if c == "\"" || c == "'" {
                        quote = c
                    } else if c == ">" {
                        break
                    }
                    j += 1
                }
                guard j < chars.count else { break }
                let tagContent = String(chars[(i + 1)..<j])
                next = j + 1

                if startsWith("<!", at: i) || startsWith("<?", at: i) {
                    // doctype / processing instruction: skip
                } else if tagContent.hasPrefix("/") {
                    let rawName = String(tagContent.dropFirst()).trimmingCharacters(in: .whitespaces)
                    let name = String(rawName.prefix(while: { $0.isLetter || $0.isNumber })).lowercased()
                    if let idx = stack.lastIndex(where: { $0.name == name }), idx > 0 {
                        stack = Array(stack[..<idx])
                    }
                } else {
                    var nameEnd = tagContent.startIndex
                    while nameEnd < tagContent.endIndex, tagContent[nameEnd].isLetter || tagContent[nameEnd].isNumber {
                        nameEnd = tagContent.index(after: nameEnd)
                    }
                    let name = String(tagContent[..<nameEnd]).lowercased()
                    let selfClosing = tagContent.trimmingCharacters(in: .whitespaces).hasSuffix("/")
                    let node = HNode(name: name, attrs: parseAttributes(String(tagContent[nameEnd...])))
                    stack[stack.count - 1].children.append(node)

                    if (name == "script" || name == "style") && !selfClosing {
                        next = skipRawElement(name: name, chars: chars, from: j + 1)
                    } else if !selfClosing && !voidElements.contains(name) {
                        stack.append(node)
                    }
                }
            }
            i = next
            textStart = i
        }
        flushText(upto: chars.count)
        return root.children
    }

    private static func skipRawElement(name: String, chars: [Character], from: Int) -> Int {
        let needle = Array("</" + name)
        var k = from
        while k + needle.count <= chars.count {
            var matched = true
            for t in 0..<needle.count {
                if String(chars[k + t]).lowercased() != String(needle[t]) { matched = false; break }
            }
            if matched {
                var j = k
                while j < chars.count && chars[j] != ">" { j += 1 }
                return min(j + 1, chars.count)
            }
            k += 1
        }
        return chars.count
    }

    private static func parseAttributes(_ s: String) -> [String: String] {
        var attrs: [String: String] = [:]
        guard let re = try? NSRegularExpression(
            pattern: "([a-zA-Z_:][\\w:.\\-]*)(?:\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'`=<>]+)))?"
        ) else { return attrs }
        let ns = s as NSString
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            func group(_ idx: Int) -> String {
                guard idx < m.numberOfRanges, m.range(at: idx).location != NSNotFound else { return "" }
                return ns.substring(with: m.range(at: idx))
            }
            let key = group(1).lowercased()
            let value = group(2).isEmpty ? (group(3).isEmpty ? group(4) : group(3)) : group(2)
            if !key.isEmpty { attrs[key] = TextExtract.decodeEntities(value) }
        }
        return attrs
    }

    // MARK: Rendering

    private static func isHidden(_ node: HNode) -> Bool {
        if node.attrs["hidden"] != nil { return true }
        let style = styleDict(node)
        if style["display"] == "none" { return true }
        if style["visibility"] == "hidden" || style["visibility"] == "collapse" { return true }
        return false
    }

    private static func styleDict(_ node: HNode) -> [String: String] {
        var dict: [String: String] = [:]
        guard let raw = node.attrs["style"] else { return dict }
        for part in raw.components(separatedBy: ";") {
            let kv = part.components(separatedBy: ":")
            if kv.count >= 2 {
                let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
                let value = kv.dropFirst().joined(separator: ":")
                    .trimmingCharacters(in: .whitespaces).lowercased()
                dict[key] = value
            }
        }
        return dict
    }

    private static func escapeText(_ s: String) -> String {
        var out = ""
        for ch in s {
            if "\\`*_[]<".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private static func collapseWhitespace(_ s: String) -> String {
        let normalized = s.replacingOccurrences(of: "\u{00A0}", with: " ")
        return TextExtract.regexReplace(normalized, "\\s+", " ")
    }

    private static func wrap(_ inner: String, _ left: String, _ right: String) -> String {
        let lead = String(inner.prefix(while: { $0 == " " }))
        let trail = String(inner.reversed().prefix(while: { $0 == " " }).reversed())
        let core = inner.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        if core.isEmpty { return inner }
        return lead + left + core + right + trail
    }

    private static func rawText(_ node: HNode) -> String {
        if let t = node.text { return t }
        if node.name == "br" { return "\n" }
        return node.children.map(rawText).joined()
    }

    private static func renderChildren(_ nodes: [HNode]) -> String {
        nodes.map(render).joined()
    }

    private static func render(_ node: HNode) -> String {
        if let text = node.text {
            return escapeText(collapseWhitespace(text))
        }
        if isHidden(node) { return "" }

        let name = node.name
        switch name {
        case "script", "style", "head", "title", "meta", "link", "noscript", "input", "button", "select", "textarea":
            return ""
        case "br":
            return "\\\n"
        case "hr":
            return "\n\n---\n\n"
        case "img":
            return renderImage(node)
        case "a":
            return renderLink(node)
        case "strong", "b":
            return wrap(renderChildren(node.children), "**", "**")
        case "em", "i":
            // Underscore emphasis: matches the target editor's own
            // serializer (Turndown emDelimiter '_') and its example corpus.
            return wrap(renderChildren(node.children), "_", "_")
        case "u":
            // Pure Markdown has no underline (the target editor defers it to
            // a future Expert Mode). Keep the text, drop the <u> tags in the
            // Markdown representation; underline survives in the HTML
            // clipboard representations below.
            return renderChildren(node.children)
        case "s", "strike", "del":
            return wrap(renderChildren(node.children), "~~", "~~")
        case "code":
            return renderCodeInlineNode(node)
        case "span", "font":
            return applyStyleWrappers(renderChildren(node.children), styleDict(node))
        case "pre":
            let raw = rawText(node).replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { return "" }
            return "\n\n```\n" + raw + "\n```\n\n"
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(name.dropFirst()) ?? 1
            let content = renderChildren(node.children).trimmingCharacters(in: .whitespacesAndNewlines)
            if content.isEmpty { return "" }
            return "\n\n" + String(repeating: "#", count: level) + " " + content + "\n\n"
        case "blockquote":
            let inner = cleanup(renderChildren(node.children))
            if inner.isEmpty { return "" }
            let quoted = inner.components(separatedBy: "\n")
                .map { $0.isEmpty ? ">" : "> " + $0 }
                .joined(separator: "\n")
            return "\n\n" + quoted + "\n\n"
        case "ul", "ol":
            return renderList(node, indent: "")
        case "table":
            return renderTable(node)
        case "p", "div", "section", "article", "header", "footer", "main", "address",
             "figure", "figcaption", "fieldset", "form", "li", "dt", "dd", "tr", "td", "th",
             "thead", "tbody", "tfoot", "dl", "html", "body", "#root":
            return "\n\n" + renderChildren(node.children) + "\n\n"
        default:
            return applyStyleWrappers(renderChildren(node.children), styleDict(node))
        }
    }

    private static func applyStyleWrappers(_ inner: String, _ style: [String: String]) -> String {
        if style.isEmpty { return inner }
        var result = inner
        var bold = false
        if let w = style["font-weight"] {
            if w == "bold" || w == "bolder" { bold = true }
            else if let n = Int(w), n >= 600 { bold = true }
        }
        let italic = style["font-style"] == "italic" || style["font-style"] == "oblique"
        let decoration = (style["text-decoration"] ?? "") + " " + (style["text-decoration-line"] ?? "")
        let underline = decoration.contains("underline")
        let strike = decoration.contains("line-through")

        if bold && italic { result = wrap(result, "**_", "_**") }
        else if bold { result = wrap(result, "**", "**") }
        else if italic { result = wrap(result, "_", "_") }
        if strike { result = wrap(result, "~~", "~~") }
        // `underline` intentionally unwrapped in Markdown — see case "u".
        _ = underline
        return result
    }

    private static func renderCodeInlineNode(_ node: HNode) -> String {
        // Code content is raw text (no Markdown escaping of its characters,
        // apart from backslash), whitespace-collapsed like inline HTML text.
        let core = collapseWhitespace(rawText(node))
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\\", with: "\\\\")
        if core.isEmpty { return "" }
        if core.contains("`") {
            return "`` " + core + " ``"
        }
        return "`" + core + "`"
    }

    private static func escapedURL(_ url: String) -> String {
        return url.replacingOccurrences(of: " ", with: "%20")
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
    }

    private static func renderImage(_ node: HNode) -> String {
        let alt = node.attrs["alt"] ?? ""
        let src = (node.attrs["src"] ?? "").trimmingCharacters(in: .whitespaces)
        let cleanAlt = escapeText(collapseWhitespace(alt)).trimmingCharacters(in: .whitespaces)
        if src.isEmpty { return cleanAlt }
        let lower = src.lowercased()
        // Inline data / cid images have no usable target after pasting; keep alt text.
        if lower.hasPrefix("data:") || lower.hasPrefix("cid:") { return cleanAlt }
        return "![" + cleanAlt + "](" + escapedURL(src) + ")"
    }

    private static func renderLink(_ node: HNode) -> String {
        let inner = renderChildren(node.children)
        let href = (node.attrs["href"] ?? "").trimmingCharacters(in: .whitespaces)
        let lower = href.lowercased()
        if href.isEmpty || href == "#" || lower.hasPrefix("javascript:") || lower.hasPrefix("data:") {
            return inner
        }
        let plain = collapseWhitespace(rawText(node)).trimmingCharacters(in: .whitespaces)
        if plain.isEmpty {
            return "<" + href + ">"
        }
        if lower.hasPrefix("mailto:") {
            let addr = String(href.dropFirst("mailto:".count))
            if plain.lowercased() == addr.lowercased() { return "<" + addr + ">" }
            return "[" + inner.trimmingCharacters(in: .whitespaces) + "](" + escapedURL(href) + ")"
        }
        if plain == href {
            return "<" + href + ">"
        }
        let text = inner.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return "<" + href + ">" }
        return "[" + text + "](" + escapedURL(href) + ")"
    }

    private static func findCheckbox(_ node: HNode) -> Bool? {
        for child in node.children {
            if child.name == "input", (child.attrs["type"] ?? "").lowercased() == "checkbox" {
                return child.attrs["checked"] != nil
            }
            if child.name == "ul" || child.name == "ol" { continue }
            if let found = findCheckbox(child) { return found }
        }
        return nil
    }

    private static func renderList(_ node: HNode, indent: String) -> String {
        let ordered = node.name == "ol"
        var counter = Int(node.attrs["start"] ?? "1") ?? 1
        var out = ""
        for child in node.children where child.name == "li" {
            let marker = ordered ? "\(counter). " : "- "
            if ordered { counter += 1 }
            let nested = child.children.filter { $0.name == "ul" || $0.name == "ol" }
            let contentNodes = child.children.filter { $0.name != "ul" && $0.name != "ol" }
            var content = cleanup(renderChildren(contentNodes))
            content = content.replacingOccurrences(of: "\n\n", with: " ")
                .replacingOccurrences(of: "\\\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            content = collapseWhitespace(content).trimmingCharacters(in: .whitespaces)
            if let checked = findCheckbox(child) {
                content = (checked ? "[x] " : "[ ] ") + content
            }
            let pad = String(repeating: " ", count: marker.count)
            let lines = content.components(separatedBy: "\n")
            if lines.isEmpty || content.isEmpty {
                out += indent + marker.trimmingCharacters(in: .whitespaces) + "\n"
            } else {
                for (idx, line) in lines.enumerated() {
                    out += (idx == 0 ? indent + marker : indent + pad) + line + "\n"
                }
            }
            for n in nested {
                out += renderList(n, indent: indent + "  ")
            }
        }
        if out.isEmpty { return "" }
        return "\n\n" + out + "\n"
    }

    private static func collectRows(_ node: HNode) -> [[HNode]] {
        var rows: [[HNode]] = []
        func walk(_ n: HNode) {
            for child in n.children {
                if child.name == "tr" {
                    rows.append(child.children.filter { $0.name == "td" || $0.name == "th" })
                } else if child.name != "table" {
                    walk(child)
                }
            }
        }
        walk(node)
        return rows
    }

    private static func renderTable(_ node: HNode) -> String {
        let rows = collectRows(node)
        let cols = rows.map { $0.count }.max() ?? 0
        // Layout tables (single row/column) are transparent: keep their
        // contents as blocks instead of emitting a one-cell pipe table.
        guard rows.count >= 2, cols >= 2 else {
            return "\n\n" + renderChildren(node.children) + "\n\n"
        }
        func cellText(_ cell: HNode) -> String {
            var t = renderChildren([cell])
            t = t.replacingOccurrences(of: "\\\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            t = collapseWhitespace(t).trimmingCharacters(in: .whitespaces)
            return t.replacingOccurrences(of: "|", with: "\\|")
        }
        func rowLine(_ row: [HNode]) -> String {
            var cells = row.map(cellText)
            while cells.count < cols { cells.append("") }
            return "| " + cells.joined(separator: " | ") + " |"
        }
        var lines = [rowLine(rows[0])]
        lines.append("| " + Array(repeating: "---", count: cols).joined(separator: " | ") + " |")
        for row in rows.dropFirst() {
            lines.append(rowLine(row))
        }
        return "\n\n" + lines.joined(separator: "\n") + "\n\n"
    }

    // MARK: HTML fragment emission (for the clipboard's HTML representation)
    //
    // Same parsed DOM, re-emitted as clean semantic HTML: scripts/styles/
    // hidden elements dropped, presentational span styles normalized to
    // <strong>/<em>/<u>/<s>, attributes whitelisted. WYSIWYG editors
    // (TipTap/ProseMirror) parse this on paste into real marks, whereas
    // pasted plain text would insert `[text](url)` / `<u>` literally.

    static func htmlFragment(_ html: String) -> String {
        return emitChildren(parse(html)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func escapeHTMLText(_ s: String) -> String {
        return s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeHTMLAttr(_ s: String) -> String {
        return escapeHTMLText(s).replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func emitChildren(_ nodes: [HNode]) -> String {
        nodes.map(emit).joined()
    }

    private static func wrapStyleHTML(_ inner: String, _ style: [String: String]) -> String {
        if style.isEmpty { return inner }
        var bold = false
        if let w = style["font-weight"] {
            if w == "bold" || w == "bolder" { bold = true }
            else if let n = Int(w), n >= 600 { bold = true }
        }
        let italic = style["font-style"] == "italic" || style["font-style"] == "oblique"
        let decoration = (style["text-decoration"] ?? "") + " " + (style["text-decoration-line"] ?? "")
        var result = inner
        if bold && italic { result = "<strong><em>" + result + "</em></strong>" }
        else if bold { result = "<strong>" + result + "</strong>" }
        else if italic { result = "<em>" + result + "</em>" }
        if decoration.contains("line-through") { result = "<s>" + result + "</s>" }
        if decoration.contains("underline") { result = "<u>" + result + "</u>" }
        return result
    }

    private static func allowedAttrsHTML(_ node: HNode) -> String {
        let allowed: [String: [String]]
        switch node.name {
        case "a": allowed = ["a": ["href", "title"]]
        case "img": allowed = ["img": ["src", "alt", "title"]]
        case "td", "th": allowed = ["x": ["colspan", "rowspan", "align"]]
        case "ol": allowed = ["ol": ["start"]]
        case "pre", "code":
            if let cls = node.attrs["class"], cls.hasPrefix("language-") {
                return " class=\"" + escapeHTMLAttr(cls) + "\""
            }
            return ""
        default: allowed = [:]
        }
        var out = ""
        for key in allowed.values.flatMap({ $0 }) {
            if let value = node.attrs[key] {
                out += " " + key + "=\"" + escapeHTMLAttr(value) + "\""
            }
        }
        return out
    }

    private static func emit(_ node: HNode) -> String {
        if let text = node.text { return escapeHTMLText(text) }
        if isHidden(node) { return "" }

        let name = node.name
        switch name {
        case "script", "style", "head", "title", "meta", "link", "noscript", "input", "button", "select", "textarea":
            return ""
        case "br":
            return "<br>"
        case "hr":
            return "<hr>"
        case "img":
            let alt = node.attrs["alt"] ?? ""
            let src = (node.attrs["src"] ?? "").trimmingCharacters(in: .whitespaces)
            let lower = src.lowercased()
            if src.isEmpty || lower.hasPrefix("data:") || lower.hasPrefix("cid:") {
                return escapeHTMLText(alt)
            }
            return "<img" + allowedAttrsHTML(node) + ">"
        case "a":
            let inner = emitChildren(node.children)
            let href = (node.attrs["href"] ?? "").trimmingCharacters(in: .whitespaces)
            let lower = href.lowercased()
            if href.isEmpty || href == "#" || lower.hasPrefix("javascript:") || lower.hasPrefix("data:") {
                return inner
            }
            return "<a href=\"" + escapeHTMLAttr(href) + "\">" + inner + "</a>"
        case "span", "font":
            return wrapStyleHTML(emitChildren(node.children), styleDict(node))
        case "strong", "b":
            return wrapStyleHTML("<strong>" + emitChildren(node.children) + "</strong>", styleDict(node))
        case "em", "i":
            return wrapStyleHTML("<em>" + emitChildren(node.children) + "</em>", styleDict(node))
        case "u":
            return wrapStyleHTML("<u>" + emitChildren(node.children) + "</u>", styleDict(node))
        case "s", "strike", "del":
            return wrapStyleHTML("<s>" + emitChildren(node.children) + "</s>", styleDict(node))
        case "code", "pre", "p", "div", "section", "article", "header", "footer", "main",
             "address", "figure", "figcaption", "fieldset", "form", "blockquote",
             "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "dt", "dd", "dl",
             "table", "thead", "tbody", "tfoot", "tr", "td", "th", "html", "body", "#root":
            let inner = wrapStyleHTML(emitChildren(node.children), styleDict(node))
            if name == "#root" || name == "html" || name == "body" { return inner }
            return "<" + name + allowedAttrsHTML(node) + ">" + inner + "</" + name + ">"
        default:
            // Unknown elements: keep their styled content, drop the tag.
            return wrapStyleHTML(emitChildren(node.children), styleDict(node))
        }
    }

    private static func cleanup(_ s: String) -> String {
        let normalized = s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var result: [String] = []
        var inFence = false
        var blankRun = 0
        for rawLine in normalized.components(separatedBy: "\n") {
            let isFence = rawLine.hasPrefix("```")
            if isFence && !inFence {
                inFence = true
                blankRun = 0
                result.append(rawLine)
                continue
            }
            if isFence && inFence {
                inFence = false
                blankRun = 0
                result.append(rawLine)
                continue
            }
            if inFence {
                result.append(rawLine)
                continue
            }
            var line = rawLine
            while line.hasSuffix(" ") || line.hasSuffix("\t") { line.removeLast() }
            if line.isEmpty {
                if !result.isEmpty && blankRun == 0 { result.append("") }
                blankRun += 1
                continue
            }
            blankRun = 0
            result.append(line)
        }
        while result.last == "" { result.removeLast() }
        return result.joined(separator: "\n")
    }
}

// MARK: - Plain-text cleanup (light)

enum Cleanup {
    static func normalizeBody(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n")
        t = t.replacingOccurrences(of: "\r", with: "\n")
        while t.hasSuffix("\n") { t.removeLast() }
        return t
    }

    /// Collapse consecutive bodies that are identical apart from surrounding
    /// whitespace. Apple Mail sometimes exposes the same message twice in
    /// `selection` (two internal message ids, identical subject/sender/body —
    /// e.g. grouped duplicate copies), which would otherwise paste the same
    /// mail twice with a separator between the copies.
    static func dedupeConsecutive(_ bodies: [String]) -> [String] {
        var result: [String] = []
        for body in bodies {
            let key = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if let last = result.last,
               last.trimmingCharacters(in: .whitespacesAndNewlines) == key {
                continue
            }
            result.append(body)
        }
        return result
    }
}

// MARK: - Self tests (--self-test): prints PASS/FAIL, exits non-zero on failure

func runSelfTests() -> Int32 {
    var failures = 0
    func check(_ name: String, _ got: String, _ expected: String) {
        if got == expected {
            print("PASS \(name)")
        } else {
            failures += 1
            print("FAIL \(name)\n  expected: \(expected.debugDescription)\n  got:      \(got.debugDescription)")
        }
    }

    check("md mailto dedup + bare url autolink",
          HTMLMarkdown.convert("<p>Mail <a href=\"mailto:a@b.com\">a@b.com</a> or <a href=\"https://x.test\">https://x.test</a></p>"),
          "Mail <a@b.com> or <https://x.test>")

    let mimeQP = """
    Content-Type: multipart/alternative; boundary="B1"
    MIME-Version: 1.0

    --B1
    Content-Type: text/plain; charset="utf-8"
    Content-Transfer-Encoding: quoted-printable

    Caf=C3=A9 =\r\nsoft line
    --B1
    Content-Type: text/html; charset="utf-8"
    Content-Transfer-Encoding: base64

    \(Data("<p>HTML VERSION</p>".utf8).base64EncodedString())
    --B1--
    """
    // Note: the QP soft-break above is intentionally split across a real CRLF.
    let mimeQPReal = mimeQP.replacingOccurrences(of: "=\r\nsoft", with: "=\r\nsoft")
    check("mime prefers plain, QP decode",
          TextExtract.plainText(fromSource: mimeQPReal),
          "Café soft line")

    let mimeHTMLOnly = """
    Content-Type: text/html; charset="utf-8"

    <p>Only <a href="https://example.com">link</a></p>
    """
    check("mime html only (fallback renders Markdown)",
          TextExtract.plainText(fromSource: mimeHTMLOnly),
          "Only [link](https://example.com)")

    check("normalize crlf + trailing",
          Cleanup.normalizeBody("a\r\nb\r\n\r\n"),
          "a\nb")

    check("dedupe consecutive identical bodies",
          Cleanup.dedupeConsecutive(["x", "x ", "y", "x"]).joined(separator: "|"),
          "x|y|x")

    // MARK: HTML -> Markdown

    check("md inline bold/italic/underline-dropped/link",
          HTMLMarkdown.convert("<p>Hello <strong>bold</strong> and <em>italic</em> and <u>under</u> and <a href=\"https://example.com\">Docs</a></p>"),
          "Hello **bold** and _italic_ and under and [Docs](https://example.com)")

    check("md nested + styled span + code with backtick",
          HTMLMarkdown.convert("<p><b>bold <i>both</i></b> <span style=\"font-weight:700; font-style:italic\">styled</span> <code>x`y</code></p>"),
          "**bold _both_** **_styled_** `` x`y ``")

    check("html fragment semantic + style normalization",
          HTMLMarkdown.htmlFragment("<p>Hi <span style=\"font-weight:bold\">B</span> <u>U</u> <a href=\"https://e.test/?a=1&amp;b=2\">L</a><script>evil()</script></p>"),
          "<p>Hi <strong>B</strong> <u>U</u> <a href=\"https://e.test/?a=1&amp;b=2\">L</a></p>")

    check("html from plain text paragraphs",
          TextExtract.htmlFromPlainText("One\nline2\n\nNext & <x>"),
          "<p>One<br>line2</p>\n<p>Next &amp; &lt;x&gt;</p>")

    check("md heading/list/quote",
          HTMLMarkdown.convert("<h2>Title</h2><ul><li>One</li><li>Two <strong>T</strong></li></ul><blockquote><p>Quote</p></blockquote>"),
          "## Title\n\n- One\n- Two **T**\n\n> Quote")

    check("md ordered list start",
          HTMLMarkdown.convert("<ol start=\"3\"><li>Three</li><li>Four</li></ol>"),
          "3. Three\n4. Four")

    check("md data table",
          HTMLMarkdown.convert("<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>x|y</td></tr></table>"),
          "| A | B |\n| --- | --- |\n| 1 | x\\|y |")

    check("md layout table transparent",
          HTMLMarkdown.convert("<table><tr><td><p>Cell para</p></td></tr></table>"),
          "Cell para")

    check("md br/pre/strike/mailto",
          HTMLMarkdown.convert("<p>Line<br>next <s>old</s> <a href=\"mailto:a@b.com\">a@b.com</a></p><pre>code\nline</pre>"),
          "Line\\\nnext ~~old~~ <a@b.com>\n\n```\ncode\nline\n```")

    check("md hidden element skipped",
          HTMLMarkdown.convert("<p>Visible<span style=\"display:none\">tracker</span></p>"),
          "Visible")

    let mimeBoth = """
    Content-Type: multipart/alternative; boundary="B2"

    --B2
    Content-Type: text/plain; charset="utf-8"

    plain version
    --B2
    Content-Type: text/html; charset="utf-8"

    <p><strong>Hi</strong> <u>there</u></p>
    --B2--
    """
    check("mime html markdown preferred over plain",
          TextExtract.htmlMarkdown(fromSource: mimeBoth) ?? "nil",
          "**Hi** there")

    if failures == 0 { print("ALL SELF-TESTS PASSED") } else { print("\(failures) SELF-TEST(S) FAILED") }
    return failures == 0 ? 0 : 1
}

// MARK: - AppleScript access to Apple Mail

enum MailScript {

    /// Joins selected messages' plain-text bodies with the given separator.
    /// NOTE: on current macOS, `content of m` / `subject of m` FAILS for items
    /// of `selection` ("Can't make item 1 of selection into type specifier").
    /// Asking inside `tell m ... end tell` works — verified against Mail.
    static func script(getter: String, separatorAppleScriptExpr: String) -> String {
        return """
        tell application "Mail"
            set sel to selection
            set out to ""
            set firstItem to true
            repeat with m in sel
                set b to ""
                try
                    tell m
                        set b to \(getter)
                    end tell
                on error
                    set b to ""
                end try
                if b is missing value then set b to ""
                if not firstItem then set out to out & (\(separatorAppleScriptExpr))
                set firstItem to false
                set out to out & b
            end repeat
            return out
        end tell
        """
    }

    static func run(_ source: String) -> String? {
        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            logMessage("failed to compile AppleScript")
            return nil
        }
        let desc = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            logMessage("AppleScript error: \(errorInfo)")
            return nil
        }
        if desc.descriptorType == typeNull { return nil }
        return desc.stringValue
    }

    static let bodySeparator = "\n\n---\n\n"

    /// Fetches one property (`content` or `source`) for every selected
    /// message, returned as a per-message list split on `separator`.
    /// NOTE: AppleScript `return` is CR, so normalize line endings BEFORE
    /// splitting on the LF spelling, or the split silently never matches.
    private static func fetchPerMessage(getter: String, separator: String) -> [String]? {
        let joined = run(script(getter: getter, separatorAppleScriptExpr: separator))
        guard let joined else { return nil }
        return Cleanup.normalizeBody(joined).components(separatedBy: bodySeparator)
    }

    private static let sourceMarker = "<<<MAILTOAI-SOURCE-SPLIT-9f3a>>>"

    private static func fetchSources() -> [String]? {
        let sepExpr = "(return & return & \"\(sourceMarker)\" & return & return)"
        guard let joined = run(script(getter: "source", separatorAppleScriptExpr: sepExpr)) else {
            return nil
        }
        return Cleanup.normalizeBody(joined).components(separatedBy: "\n\n\(sourceMarker)\n\n")
    }

    /// Whole bodies of the selected messages, each rendered twice: Markdown
    /// (clipboard string) and semantic HTML (clipboard HTML, for WYSIWYG
    /// paste). Per message: the HTML part converted when the message has one
    /// (preserves bold/italic/links/lists/…), otherwise Mail's plain-text
    /// `content` (HTML synthesized from it); the MIME plain part is the last
    /// resort. Consecutive duplicate bodies are collapsed (Mail sometimes
    /// exposes the same message twice in `selection`).
    static func selectedBodiesRendered() -> (markdown: String, html: String, mailCount: Int)? {
        let sources = fetchSources()
        let htmlPerMessage: [String?] = (sources ?? []).map { TextExtract.htmlMarkdown(fromSource: $0) }
        let anyHTML = htmlPerMessage.contains { ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        let count = max(sources?.count ?? 0, 0)

        // Plain contents are only needed for messages without usable HTML.
        var contents: [String] = []
        if !anyHTML || htmlPerMessage.contains(where: { $0 == nil }) {
            contents = fetchPerMessage(getter: "content", separator: "(return & return & \"---\" & return & return)") ?? []
        }

        var pairs: [(markdown: String, html: String)] = []
        if count > 0 {
            for i in 0..<count {
                if let md = htmlPerMessage[i], !md.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let markdown = Cleanup.normalizeBody(md)
                    let html = sources.flatMap { i < $0.count ? TextExtract.htmlFragment(fromSource: $0[i]) : nil }
                        ?? TextExtract.htmlFromPlainText(markdown)
                    pairs.append((markdown, html))
                } else if i < contents.count {
                    let markdown = Cleanup.normalizeBody(contents[i])
                    pairs.append((markdown, TextExtract.htmlFromPlainText(markdown)))
                } else if let sources, i < sources.count {
                    let markdown = Cleanup.normalizeBody(TextExtract.plainText(fromSource: sources[i]))
                    pairs.append((markdown, TextExtract.htmlFromPlainText(markdown)))
                }
            }
        } else {
            for c in contents {
                let markdown = Cleanup.normalizeBody(c)
                pairs.append((markdown, TextExtract.htmlFromPlainText(markdown)))
            }
        }

        let nonEmpty = pairs.filter { !$0.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var deduped: [(markdown: String, html: String)] = []
        for pair in nonEmpty {
            let key = pair.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if let last = deduped.last,
               last.markdown.trimmingCharacters(in: .whitespacesAndNewlines) == key {
                continue
            }
            deduped.append(pair)
        }
        if deduped.isEmpty { return nil }
        return (
            deduped.map { $0.markdown }.joined(separator: bodySeparator),
            deduped.map { $0.html }.joined(separator: "\n<hr>\n"),
            deduped.count
        )
    }
}

// MARK: - App

var sharedDelegate: AppDelegate?

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var hotKeyRef: EventHotKeyRef?
    private var popover: NSPopover?
    private var statusLabel: NSTextField?
    private var copyButton: NSButton?
    private let defaultStatusImage: NSImage = {
        NSImage(systemSymbolName: "envelope.and.arrow.down", accessibilityDescription: "MailToClipboard")
            ?? NSImage(systemSymbolName: "envelope", accessibilityDescription: "MailToClipboard")
            ?? NSImage()
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installStatusItem()
        registerHotKey()
    }

    // MARK: Menu-bar item + popover

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "MailToClipboard"
        if let button = item.button {
            button.image = defaultStatusImage
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        statusItem = item
        popover = makePopover()
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func makePopover() -> NSPopover {
        func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor? = nil) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: size, weight: weight)
            if let color { field.textColor = color }
            field.isSelectable = false
            field.lineBreakMode = .byWordWrapping
            field.maximumNumberOfLines = 0
            field.setContentCompressionResistancePriority(.required, for: .vertical)
            field.setContentHuggingPriority(.required, for: .vertical)
            return field
        }

        let status = label("Not copied yet", size: 12, color: .secondaryLabelColor)
        status.alignment = .center
        statusLabel = status

        let copyButton = NSButton(title: "Copy ⌃⌥⌘C", target: self, action: #selector(copyButtonClicked))
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .large
        copyButton.bezelColor = .controlAccentColor
        self.copyButton = copyButton
        setCopyTitle("Copy ⌃⌥⌘C")

        let quitButton = NSButton(title: "Quit", target: self, action: #selector(quitApp))
        quitButton.bezelStyle = .inline
        quitButton.font = .systemFont(ofSize: 12)
        quitButton.contentTintColor = .secondaryLabelColor

        let stack = NSStackView(views: [status, copyButton, quitButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        copyButton.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: 252),
        ])

        let viewController = NSViewController()
        viewController.view = root
        root.layoutSubtreeIfNeeded()

        let popover = NSPopover()
        popover.behavior = .transient
        // Size from the laid-out content at fixed width, so wrapped label
        // text can never clip or overlap the buttons below it.
        popover.contentSize = NSSize(width: 252, height: root.fittingSize.height)
        popover.contentViewController = viewController
        return popover
    }

    @objc private func copyButtonClicked() {
        if performCopy(fromHotKey: false) {
            copyButton?.bezelColor = .systemGreen
            setCopyTitle("✓ Copied")
            bounce(copyButton, maxScale: 1.05)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in
                self?.restoreCopyButton()
                self?.popover?.performClose(nil)
            }
        } else {
            shake(statusLabel)
        }
    }

    private func setCopyTitle(_ text: String) {
        copyButton?.attributedTitle = NSAttributedString(string: text, attributes: [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        ])
    }

    private func restoreCopyButton() {
        copyButton?.bezelColor = .controlAccentColor
        setCopyTitle("Copy ⌃⌥⌘C")
    }

    private func bounce(_ view: NSView?, maxScale: CGFloat = 1.28) {
        guard let view else { return }
        view.wantsLayer = true
        let anim = CAKeyframeAnimation(keyPath: "transform.scale")
        // Small maxScale (wide Copy button) stays within the panel margins.
        anim.values = [
            1.0,
            maxScale,
            1.0 - (maxScale - 1.0) * 0.4,
            1.0 + (maxScale - 1.0) * 0.2,
            1.0,
        ]
        anim.keyTimes = [0, 0.35, 0.6, 0.82, 1]
        anim.duration = 0.5
        view.layer?.add(anim, forKey: "bounce")
    }

    private func shake(_ view: NSView?) {
        guard let view else { return }
        view.wantsLayer = true
        let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
        anim.values = [0, -6, 6, -4, 4, 0]
        anim.duration = 0.32
        view.layer?.add(anim, forKey: "shake")
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func updateStatus(_ text: String) {
        guard let label = statusLabel else { return }
        guard label.stringValue != text else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            label.animator().alphaValue = 0
        }, completionHandler: { [weak label] in
            guard let label else { return }
            label.stringValue = text
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.18
                label.animator().alphaValue = 1
            })
        })
    }

    private func flashCopiedIcon() {
        guard let button = statusItem?.button else { return }
        button.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
        bounce(button)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.statusItem?.button?.image = self?.defaultStatusImage
        }
    }

    // MARK: Hotkey (Carbon): ⌃⌥⌘C, only while Mail is frontmost

    private func registerHotKey() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var handlerRef: EventHandlerRef?
        let handler: EventHandlerUPP = { _, _, _ in
            DispatchQueue.main.async { sharedDelegate?.performCopy(fromHotKey: true) }
            return noErr
        }
        guard InstallEventHandler(GetApplicationEventTarget(), handler, 1, &type, nil, &handlerRef) == noErr else {
            logMessage("InstallEventHandler failed")
            return
        }
        let hotKeyID = EventHotKeyID(signature: OSType(0x4D4C5443), id: 1) // "MLTC"
        let modifiers = UInt32(cmdKey | optionKey | controlKey)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_C), modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            logMessage("RegisterEventHotKey failed: \(status)")
            updateStatus("Shortcut unavailable")
        }
    }

    // MARK: Core action

    @discardableResult
    func performCopy(fromHotKey: Bool) -> Bool {
        if fromHotKey {
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.bundleIdentifier == "com.apple.mail" else { return false }
        }
        if let result = MailScript.selectedBodiesRendered(),
           setClipboard(markdown: result.markdown, html: result.html) {
            let mailWord = result.mailCount == 1 ? "mail" : "mails"
            updateStatus("✓ Copied \(result.mailCount) \(mailWord) · \(result.markdown.count)")
            flashCopiedIcon()
            return true
        }
        logMessage("copy failed: nothing selected or MailScript returned empty")
        updateStatus("No mail selected")
        return false
    }

    /// Two representations of the same content: Markdown (string) for
    /// plain-text/source destinations, semantic HTML for WYSIWYG editors
    /// (TipTap/ProseMirror parse HTML on paste; Markdown text alone would
    /// insert `[text](url)` literally there).
    @discardableResult
    private func setClipboard(markdown: String, html: String?) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        let ok = pb.setString(markdown, forType: .string)
        if let html, !html.isEmpty {
            pb.setString(html, forType: NSPasteboard.PasteboardType("public.html"))
        }
        return ok
    }
}

// MARK: - Entry point

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTests())
}

// One instance only: if another copy is running, just bring its menu forward.
if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "com.mailtoai.mailtoclipboard").first,
   existing.processIdentifier != ProcessInfo.processInfo.processIdentifier {
    existing.activate(options: [.activateAllWindows])
    exit(0)
}

let delegate = AppDelegate()
sharedDelegate = delegate
let app = NSApplication.shared
app.delegate = delegate
app.run()
