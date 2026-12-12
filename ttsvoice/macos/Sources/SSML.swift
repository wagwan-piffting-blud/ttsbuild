import Foundation

/// A request's SSML as the protocol wants it: plain text, and the outermost
/// <prosody> as rate, pitch and volume on the protocol's scales.
struct Utterance {
    var text = ""
    var rate = 0.0
    var pitch = 0.0
    var volume = 100.0
}

enum SSML {
    static func parse(_ ssml: String) -> Utterance {
        let reader = Reader()
        let parser = XMLParser(data: Data(ssml.utf8))
        parser.delegate = reader
        if parser.parse() {
            reader.out.text = tidy(reader.out.text)
            return reader.out
        }
        // not XML after all: drop anything tag-shaped
        var u = Utterance()
        let bare = ssml.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
        u.text = tidy(unescape(bare))
        return u
    }

    private static func tidy(_ s: String) -> String {
        s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unescape(_ s: String) -> String {
        var t = s
        for (e, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: e, with: c)
        }
        return t
    }

    /// "x-slow" ... "x-fast", "150%", "+20%", "-20%" or a bare multiplier.
    static func rate(_ v: String) -> Double? {
        let words = ["x-slow": 0.5, "slow": 0.75, "medium": 1.0, "default": 1.0, "fast": 1.5, "x-fast": 2.0]
        guard let m = words[v] ?? multiplier(v), m > 0 else { return nil }
        return clamp(10 * log(m) / log(3), 10)
    }

    /// "x-low" ... "x-high", "+10%", "-2st", "120%" or a bare multiplier; absolute Hz is ignored.
    static func pitch(_ v: String) -> Double? {
        let words = ["x-low": 0.7, "low": 0.85, "medium": 1.0, "default": 1.0, "high": 1.15, "x-high": 1.3]
        var m = words[v]
        if m == nil, v.hasSuffix("st"), let st = Double(v.dropLast(2)) {
            m = pow(2, st / 12)
        }
        guard let m = m ?? (v.hasSuffix("Hz") ? nil : multiplier(v)), m > 0 else { return nil }
        return clamp(20 * log2(m), 10)
    }

    /// "silent" ... "x-loud", "+6dB", "-6dB", "50%" or 0..100.
    static func volume(_ v: String) -> Double? {
        let words = ["silent": 0.0, "x-soft": 20, "soft": 40, "medium": 60, "loud": 80, "x-loud": 100, "default": 100]
        if let w = words[v] {
            return w
        }
        if v.hasSuffix("dB"), let db = Double(v.dropLast(2)) {
            return min(100, max(0, 100 * pow(10, db / 20)))
        }
        if v.hasSuffix("%"), let p = Double(v.dropLast()) {
            return min(100, max(0, v.hasPrefix("+") || v.hasPrefix("-") ? 100 + p : p))
        }
        guard let n = Double(v) else { return nil }
        // a bare value is SSML's 0..100; AVSpeechUtterance-style 0..1 would read as near silence
        return min(100, max(0, n <= 1 && v.contains(".") ? n * 100 : n))
    }

    private static func multiplier(_ v: String) -> Double? {
        if v.hasSuffix("%"), let p = Double(v.dropLast()) {
            return v.hasPrefix("+") || v.hasPrefix("-") ? 1 + p / 100 : p / 100
        }
        return Double(v)
    }

    private static func clamp(_ x: Double, _ lim: Double) -> Double {
        min(lim, max(-lim, x))
    }
}

private final class Reader: NSObject, XMLParserDelegate {
    var out = Utterance()
    private var skip = 0
    private var prosody = 0

    private static let silent: Set<String> = ["desc", "metadata", "meta", "lexicon", "mark"]

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        let tag = local(name)
        if skip > 0 || Self.silent.contains(tag) {
            skip += 1
            return
        }
        switch tag {
        case "sub":
            out.text += " " + (attributes["alias"] ?? "") + " "
            skip += 1
        case "break":
            out.text += " "
        case "prosody":
            if prosody == 0 {
                if let r = attributes["rate"].flatMap(SSML.rate) { out.rate = r }
                if let p = attributes["pitch"].flatMap(SSML.pitch) { out.pitch = p }
                if let v = attributes["volume"].flatMap(SSML.volume) { out.volume = v }
            }
            prosody += 1
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let tag = local(name)
        if skip > 0 {
            skip -= 1
            return
        }
        switch tag {
        case "prosody":
            prosody -= 1
        case "p", "s":
            out.text += "\n"
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if skip == 0 {
            out.text += string
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if skip == 0 {
            out.text += String(decoding: data, as: UTF8.self)
        }
    }

    private func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }
}
