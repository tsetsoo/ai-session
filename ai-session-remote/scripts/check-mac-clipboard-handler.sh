#!/usr/bin/env bash
# Exercises the app's clipboard handler against a private macOS pasteboard.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

python3 - "$root" "$scratch/check.swift" <<'PY'
from pathlib import Path
import sys

root, output = map(Path, sys.argv[1:])
terminal = root / "App/AISessionRemote/Terminal"
source = (terminal / "TerminalScreen.swift").read_text()
signature = "    func clipboardCopy(source: TerminalView, content: Data) {"
if source.count(signature) != 1:
    raise SystemExit("Expected one clipboard handler in TerminalScreen.swift")
start = source.index(signature)
end = source.index("\n    func rangeChanged(", start)

environment = """
import AppKit

struct TerminalView {}

enum PlatformSupport {
    static let pasteboard = NSPasteboard.withUniqueName()
    static var pasteboardString: String? {
        get { pasteboard.string(forType: .string) }
        set {
            pasteboard.clearContents()
            if let newValue {
                precondition(pasteboard.setString(newValue, forType: .string))
            }
        }
    }
}

final class TerminalCoordinator {
    var lastUserInputUptime: TimeInterval?
    var isFrontmost = true
"""

checks = """
}

func checkClipboardHandler() {
    precondition(Thread.isMainThread)
    let pasteboard = PlatformSupport.pasteboard
    defer { pasteboard.releaseGlobally() }

    let coordinator = TerminalCoordinator()
    let terminal = TerminalView()
    let sentinel = "clipboard before the check"
    let incoming = "clipboard check marker"
    let content = Data(incoming.utf8)

    PlatformSupport.pasteboardString = sentinel
    let originalChangeCount = pasteboard.changeCount

    coordinator.clipboardCopy(source: terminal, content: content)
    precondition(pasteboard.changeCount == originalChangeCount, "Write succeeded without input")

    coordinator.lastUserInputUptime = ProcessInfo.processInfo.systemUptime - 3
    coordinator.clipboardCopy(source: terminal, content: content)
    precondition(pasteboard.changeCount == originalChangeCount, "Write succeeded after three idle seconds")
    precondition(pasteboard.string(forType: .string) == sentinel, "Idle write altered the pasteboard")
    print("PASS: The clipboard handler left the pasteboard unchanged after three idle seconds.")

    coordinator.isFrontmost = false
    coordinator.lastUserInputUptime = ProcessInfo.processInfo.systemUptime
    coordinator.clipboardCopy(source: terminal, content: content)
    precondition(pasteboard.changeCount == originalChangeCount, "Background write succeeded")

    coordinator.isFrontmost = true
    coordinator.lastUserInputUptime = ProcessInfo.processInfo.systemUptime
    coordinator.clipboardCopy(source: terminal, content: content)
    precondition(pasteboard.changeCount != originalChangeCount, "The positive control did not write")
    precondition(pasteboard.string(forType: .string) == incoming, "The positive control wrote different text")
    print("PASS: The same handler wrote the marker after recent input in the foreground.")
}

checkClipboardHandler()
"""

guard_source = (terminal / "TerminalClipboard.swift").read_text()
output.write_text(guard_source + "\n" + environment + source[start:end] + "\n" + checks)
PY

xcrun swift -module-cache-path "$scratch/module-cache" - < "$scratch/check.swift"
