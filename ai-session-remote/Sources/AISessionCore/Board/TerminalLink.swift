import Foundation

public enum TerminalLinkTarget: Equatable {
    /// Opens in the browser.
    case web(URL)
    /// A local path: revealed in Finder, never opened or run.
    case file(URL)
}

/// SwiftTerm reports both URLs and plain paths as link text. Terminal output is untrusted,
/// so only web links and plain paths are accepted; every other scheme is refused.
public enum TerminalLink {
    public static func target(for link: String) -> TerminalLinkTarget? {
        if link.hasPrefix("/") {
            return .file(URL(fileURLWithPath: link))
        }
        if link.hasPrefix("~/") {
            return .file(URL(fileURLWithPath: (link as NSString).expandingTildeInPath))
        }
        return SafeLink.webURL(link).map(TerminalLinkTarget.web)
    }
}
