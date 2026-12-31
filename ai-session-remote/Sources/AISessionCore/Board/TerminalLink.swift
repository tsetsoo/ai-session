import Foundation

public enum TerminalLinkTarget: Equatable {
    /// Opens in the browser.
    case web(URL)
    /// A file on this computer: revealed in Finder, never opened or run.
    case file(URL)
    /// A path on this computer with nothing there.
    case missing(String)
    /// A path on the computer the conversation runs on, which isn't this one.
    case remote(String)
}

/// SwiftTerm reports both URLs and plain paths as link text, and agents print `file:` hyperlinks
/// for paths. Terminal output is untrusted, so only web links and paths are accepted; every
/// other scheme is refused.
public enum TerminalLink {
    /// - Parameters:
    ///   - folder: where the conversation works; a relative path starts there. Nil refuses them.
    ///   - isLocal: the conversation runs on this computer, so its paths can be looked up.
    public static func target(
        for link: String,
        folder: String? = nil,
        isLocal: Bool = true,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> TerminalLinkTarget? {
        guard !link.unicodeScalars.contains(where: isInvisible) else { return nil }
        if let url = SafeLink.webURL(link) { return .web(url) }
        guard let path = path(in: link, folder: folder) else { return nil }
        // `~` is the other computer's home there, so it stays as written.
        guard isLocal else { return .remote(withoutLine(path)) }

        let full = (path as NSString).expandingTildeInPath
        // A real file can end in `:12` or contain spaces, so the text as printed goes first.
        // Detection can also run on into the next words of a sentence.
        let word = path.contains(" ") ? firstWord(of: link, folder: folder) : nil
        let candidates = [full, withoutLine(full)] + (word.map { [$0, withoutLine($0)] } ?? [])
        if let found = candidates.first(where: fileExists) {
            return .file(URL(fileURLWithPath: found))
        }
        return .missing(withoutLine(full))
    }

    /// The path a link names: absolute, or starting with `~/`. Nil when it isn't a path.
    private static func path(in link: String, folder: String?) -> String? {
        if link.hasPrefix("/") || link.hasPrefix("~/") { return link }
        if let url = URL(string: link), url.scheme?.lowercased() == "file" {
            // Another host would be a network share.
            let host = url.host ?? ""
            guard host.isEmpty || host.lowercased() == "localhost", url.path.hasPrefix("/"),
                  !url.path.unicodeScalars.contains(where: isInvisible) else { return nil }
            return url.path
        }
        // A colon before the first slash is a scheme (`smb://`, `mailto:`), `$` a shell variable.
        guard let folder, folder.hasPrefix("/") || folder == "~" || folder.hasPrefix("~/"),
              let slash = link.firstIndex(of: "/"),
              !link[..<slash].contains(":"), !link.contains("$") else { return nil }
        return joined(folder, link)
    }

    /// `folder` and a relative path, with `.` and `..` worked out. Done on the text: the path
    /// may belong to another computer.
    private static func joined(_ folder: String, _ relative: String) -> String {
        var parts = folder.split(separator: "/").map(String.init)
        let root = parts.first == "~" ? 1 : 0
        for part in relative.split(separator: "/") where part != "." {
            if part == ".." {
                if parts.count > root { parts.removeLast() }
            } else {
                parts.append(String(part))
            }
        }
        return (root == 1 ? "" : "/") + parts.joined(separator: "/")
    }

    private static func firstWord(of link: String, folder: String?) -> String? {
        guard let word = link.split(separator: " ").first,
              let path = path(in: String(word), folder: folder) else { return nil }
        return (path as NSString).expandingTildeInPath
    }

    /// Without the `:12`, `:12:3` or `:12-20` agents put after a path.
    private static func withoutLine(_ path: String) -> String {
        guard let suffix = path.range(of: #":[0-9]+([:-][0-9]+)?$"#, options: .regularExpression) else { return path }
        return String(path[..<suffix.lowerBound])
    }

    /// Control and text-direction characters, which can disguise a target.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}
