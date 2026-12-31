import AppKit
import AISessionCore
import SwiftTerm
import XCTest
@testable import AI_Session_Remote

@MainActor
final class TerminalSelectionTests: XCTestCase {
    private func copied(_ text: String, columns: Int = 12) -> String {
        let view = LocalClipboardTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        view.resize(cols: columns, rows: 24)
        view.feed(text: text.replacingOccurrences(of: "\n", with: "\r\n"))
        view.setSelectionRange(start: Position(col: 0, row: 0),
                                    end: view.terminalStateSnapshot().cursor)
        let clipboard = NSPasteboard(name: NSPasteboard.Name("ai-command-copy-\(UUID())"))
        defer { clipboard.releaseGlobally() }
        view.copySelection(to: clipboard)
        return clipboard.string(forType: .string) ?? ""
    }

    func testCommandSpaceAtSoftWrapBoundarySurvivesCopy() {
        // Column 12 is a real space separating two arguments, not terminal padding.
        let command = "printf '%s' hello"
        XCTAssertEqual(copied(command), command)
    }

    func testQuotedSpacesAndWrappedLongArgumentsSurviveCopy() {
        for command in ["printf '%s' 'hello  world'", "echo abcdefghijklmnopqrstuvwxyz", "echo '界🙂 café'"] {
            XCTAssertEqual(copied(command), command)
        }
    }

    func testHardNewlinesBackslashContinuationsAndBlankLinesSurviveCopy() {
        let command = "printf '%s\\n' \\\n  'hello  world'\n\ncat <<'END'\n  keep this  \n\nEND"
        XCTAssertEqual(copied(command, columns: 40), command)
    }

    func testCopyThenBracketedPastePreservesBangCommandExactly() {
        let command = "!printf '%s' 'hello  world'"
        XCTAssertEqual(TerminalPaste.bytes(for: copied(command), bracketed: true),
                       TerminalPaste.start + Array(command.utf8) + TerminalPaste.end)
    }

    func testTerminalPasteRecognizesClipboardImageWithAccompanyingText() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("ai-photo-paste-\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("https://example.com/image.png", forType: .string)
        XCTAssertNil(PastedPhoto.fromClipboard(board: board))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.setColor(.red, atX: 0, y: 0)
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            let format: NSBitmapImageRep.FileType = type == .png ? .png : .tiff
            let data = try XCTUnwrap(bitmap.representation(using: format, properties: [:]))
            let item = NSPasteboardItem()
            item.setData(data, forType: type)
            item.setString("https://example.com/image.png", forType: .string)
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            XCTAssertNotNil(PastedPhoto.fromClipboard(board: board))
        }
    }

    func testClaudeRenderedCommandCopiesSavedSourceWithNoLayoutNewlines() throws {
        let view = LocalClipboardTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let command = "printf '%s' 'hello  world'"
        view.clipboardCode = CommandClipboard.candidates(in: ["```sh\n\(command)\n```"])
        view.feed(text: "  printf '%s'\r\n    'hello  world'")
        view.setSelectionRange(start: Position(col: 2, row: 0),
                                    end: view.terminalStateSnapshot().cursor)
        XCTAssertNotEqual(view.getSelection(), command, "reproduce Claude's layout newlines and padding")
        let clipboard = NSPasteboard(name: NSPasteboard.Name("ai-claude-command-\(UUID())"))
        defer { clipboard.releaseGlobally() }
        view.copySelection(to: clipboard)
        XCTAssertEqual(clipboard.string(forType: .string), command)
        let shell = Process()
        let output = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-c", try XCTUnwrap(clipboard.string(forType: .string))]
        shell.standardOutput = output
        try shell.run()
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
        XCTAssertEqual(String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8), "hello  world")
    }

    func testDragSelectsLocallyWhileRemoteMouseModeIsOnAndOutputContinues() throws {
        let view = LocalClipboardTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.feed(text: "copy this text\r\n\u{1B}[?1000h\u{1B}[?1002h")
        XCTAssertNotEqual(view.currentMouseMode, .off)
        XCTAssertTrue(view.allowMouseReporting)
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: view.bounds.height - 8),
                                             modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, x: 2))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 10))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 90))
        view.mouseUp(with: try event(.leftMouseUp, x: 90))
        XCTAssertTrue(view.selectionActive)
        let selection = try XCTUnwrap(view.getSelection())
        XCTAssertFalse(selection.isEmpty)
        view.feedPreservingSelection(Array("more output\r\n".utf8)[...])
        XCTAssertTrue(view.selectionActive)
        XCTAssertEqual(view.getSelection(), selection)
        let clipboard = NSPasteboard(name: NSPasteboard.Name("ai-session-selection-test-\(UUID())"))
        defer { clipboard.releaseGlobally() }
        view.copySelection(to: clipboard)
        XCTAssertEqual(clipboard.string(forType: .string), selection)
        XCTAssertTrue(view.allowMouseReporting, "wheel scrolling must keep remote reporting")
        window.contentView = nil
    }

    // MARK: - Clicks

    /// Collects what the terminal sends and which links it opens.
    private final class Recorder: TerminalViewDelegate {
        var sent = ""
        var links: [String] = []
        func send(source: TerminalView, data: ArraySlice<UInt8>) { sent += String(decoding: data, as: UTF8.self) }
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
            if (source as? LocalClipboardTerminalView)?.shouldOpenClickedLink() == true { links.append(request.link) }
        }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    /// Presses at `from` and releases at `to` on the first row, `count` clicks in a row.
    private func click(on text: String, from: CGFloat = 30, to: CGFloat? = nil, count: Int = 1,
                       flags: NSEvent.ModifierFlags = []) throws -> Recorder {
        let view = LocalClipboardTerminalView(frame: .zero)
        let recorder = Recorder()
        view.terminalDelegate = recorder
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.feed(text: text)
        // SwiftTerm hands mouse reports to the delegate on a later turn of the main queue.
        func deliverReports() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        deliverReports()
        recorder.sent = ""
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ clicks: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: view.bounds.height - 8),
                                             modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
        }
        for clicks in 1...count {
            view.mouseDown(with: try event(.leftMouseDown, from, clicks))
            if let to { view.mouseDragged(with: try event(.leftMouseDragged, to, clicks)) }
            view.mouseUp(with: try event(.leftMouseUp, to ?? from, clicks))
        }
        XCTAssertTrue(view.allowMouseReporting)
        deliverReports()
        window.contentView = nil
        return recorder
    }

    private let mouseOn = "\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h"

    func testPlainClickReachesAProgramThatTakesClicks() throws {
        let sent = try click(on: mouseOn + "1. Yes").sent
        XCTAssertEqual(sent.components(separatedBy: "\u{1B}[<0;").count - 1, 2, "one press, one release: \(sent.debugDescription)")
        XCTAssertTrue(sent.contains("M"))
        XCTAssertTrue(sent.hasSuffix("m"))
    }

    func testPlainClickSendsNothingWhenTheProgramTakesNoClicks() throws {
        XCTAssertEqual(try click(on: "1. Yes").sent, "")
    }

    func testDragAndSecondClickStayLocal() throws {
        XCTAssertEqual(try click(on: mouseOn + "copy this text", from: 2, to: 90).sent, "")
        let double = try click(on: mouseOn + "copy this text", count: 2).sent
        XCTAssertEqual(double.components(separatedBy: "\u{1B}[<0;").count - 1, 2)
    }

    func testPlainClickOpensALinkOnceAndIsNotAlsoSent() throws {
        for text in ["https://example.com/a", "\u{1B}]8;;https://example.com/a\u{1B}\\pull request\u{1B}]8;;\u{1B}\\"] {
            for count in [1, 2] {
                let result = try click(on: mouseOn + text, count: count)
                XCTAssertEqual(result.links, ["https://example.com/a"], "\(count) clicks")
                XCTAssertEqual(result.sent, "")
            }
            XCTAssertEqual(try click(on: mouseOn + text, flags: .command).links, ["https://example.com/a"])
        }
    }

    func testDraggingOverALinkSelectsInsteadOfOpening() throws {
        XCTAssertEqual(try click(on: mouseOn + "https://example.com/a", from: 2, to: 90).links, [])
    }

    func testARelativePathInOutputIsOneLink() throws {
        XCTAssertEqual(try click(on: mouseOn + "src/app/main.swift:12").links, ["src/app/main.swift:12"])
    }

    func testClickedPathMenuSaysWhyAndOffersCopy() throws {
        let (owner, menu) = ClickedPathMenu.testing(path: "/r/a.swift", title: "This file is on mac")
        withExtendedLifetime(owner) {
            XCTAssertEqual(menu.items.map(\.title), ["This file is on mac", "/r/a.swift", "", "Copy Path"])
            XCTAssertEqual(menu.items.map(\.isEnabled).last, true)
            XCTAssertTrue(menu.items.last?.target === owner)
        }
    }
}
