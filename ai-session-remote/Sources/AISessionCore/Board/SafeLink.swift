import Foundation

/// Text from terminals, the hub and markdown is untrusted. Only web links may be opened from it:
/// `smb://`, `vnc://`, `file:` and custom schemes can mount shares or launch programs.
public enum SafeLink {
    /// The URL when `string` is `http` or `https` with a host; otherwise `nil`.
    public static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Inline markdown as `Text` shows it, with every link that is not a web link removed.
    /// The raw text when it doesn't parse.
    public static func markdown(_ text: String) -> AttributedString {
        guard var parsed = try? AttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return AttributedString(text) }
        for run in parsed.runs {
            if let link = run.link, webURL(link.absoluteString) == nil {
                parsed[run.range].link = nil
            }
        }
        return parsed
    }
}
