import Foundation

/// Cleans LaTeX math/text wrappers that on-device models (such as Gemma 4) sometimes emit in chat
/// (e.g. `$\sqrt{gam}$`, `$\sqrt{\text{ṛ}}$`, `$\text{ara}$`, `$ara$`) into plain Unicode/Markdown
/// so `AttributedString(markdown:)` renders them cleanly instead of showing raw `$...$` and `\sqrt`.
public enum LaTeXTextSanitizer: Sendable {
    private static let rules: [(NSRegularExpression, String)] = [
        // $\text{X}$, $ \textit{X} $, $$\mathrm{X}$$ -> X
        (try! NSRegularExpression(pattern: #"\$+\s*\\(?:text|textit|textbf|textrm|mathrm|mathit|mathbf|operatorname)\s*\{\s*([^{}$\n]*?)\s*\}\s*\$+"#), "$1"),
        // Bare \text{X} (including nested inside \sqrt{\text{X}}) -> X
        (try! NSRegularExpression(pattern: #"\\(?:text|textit|textbf|textrm|mathrm|mathit|mathbf|operatorname)\s*\{\s*([^{}\n]*?)\s*\}"#), "$1"),
        // $\sqrt{X}$ or $$\sqrt{X}$$ -> √X
        (try! NSRegularExpression(pattern: #"\$+\s*\\sqrt\s*\{\s*([^{}$\n]*?)\s*\}\s*\$+"#), "√$1"),
        // Bare \sqrt{X} -> √X
        (try! NSRegularExpression(pattern: #"\\sqrt\s*\{\s*([^{}\n]*?)\s*\}"#), "√$1"),
        // Bare $X$ with no math syntax (\ ^ _ { } =) and no edge spaces -> X
        (try! NSRegularExpression(pattern: #"\$([^\s$\\^_{}=](?:[^$\\^_{}=\n]{0,78}[^\s$\\^_{}=])?)\$"#), "$1"),
    ]

    private static let inlineCodeRegex = try! NSRegularExpression(pattern: #"`[^`\n]+`"#)

    public static func clean(_ s: String) -> String {
        guard s.contains("$") || s.contains("\\") else { return s }

        // Preserve inline code spans (`...`) verbatim while sanitizing surrounding prose.
        let ns = s as NSString
        let matches = inlineCodeRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            return applyRules(s)
        }

        var result = ""
        var cursor = 0
        for match in matches {
            let r = match.range
            if r.location > cursor {
                let prose = ns.substring(with: NSRange(location: cursor, length: r.location - cursor))
                result += applyRules(prose)
            }
            result += ns.substring(with: r)
            cursor = r.location + r.length
        }
        if cursor < ns.length {
            result += applyRules(ns.substring(from: cursor))
        }
        return result
    }

    private static func applyRules(_ s: String) -> String {
        var out = s
        for (re, tpl) in rules {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: tpl)
        }
        return out
    }
}
