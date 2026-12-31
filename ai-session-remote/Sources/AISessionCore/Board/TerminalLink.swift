import Foundation

public enum TerminalLinkTarget: Equatable {
    /// Opens in the browser.
    case web(URL)
    /// A local path: revealed in Finder, never opened or run.
    case file(URL)
}

/// SwiftTerm reports both URLs and plain paths as link text, and agents print `file:` hyperlinks
/// for paths. Terminal output is untrusted, so only web links and files on this computer are
/// accepted; every other scheme is refused.
public enum TerminalLink {
    public static func target(
        for link: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> TerminalLinkTarget? {
        guard !link.unicodeScalars.contains(where: isInvisible) else { return nil }
        if link.hasPrefix("/") {
            return file(link, fileExists)
        }
        if link.hasPrefix("~/") {
            return file((link as NSString).expandingTildeInPath, fileExists)
        }
        if let url = URL(string: link), url.scheme?.lowercased() == "file" {
            // Another host would be a network share.
            let host = url.host ?? ""
            guard host.isEmpty || host.lowercased() == "localhost", url.path.hasPrefix("/"),
                  !url.path.unicodeScalars.contains(where: isInvisible) else { return nil }
            return file(url.path, fileExists)
        }
        return SafeLink.webURL(link).map(TerminalLinkTarget.web)
    }

    /// Agents write `path:12` and `path:12:3`. The suffix goes unless a file really has that name.
    private static func file(_ path: String, _ exists: (String) -> Bool) -> TerminalLinkTarget {
        if !exists(path), let suffix = path.range(of: #"(:[0-9]+){1,2}$"#, options: .regularExpression) {
            return .file(URL(fileURLWithPath: String(path[..<suffix.lowerBound])))
        }
        return .file(URL(fileURLWithPath: path))
    }

    /// Control and text-direction characters, which can disguise a target.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}
