import AISessionCore
import SwiftTerm
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Owns the `SwiftTerm.TerminalView` <-> `TerminalTransport` wiring: feeds remote bytes into the
/// view, forwards keystrokes/resizes back to the SSH PTY, and does a best-effort clipboard copy.
///
/// Deliberately a plain (non-actor) class: `TerminalViewDelegate` is a nonisolated protocol that
/// UIKit calls synchronously from the main thread, and the transport's own callbacks are
/// documented to arrive off the main thread (see `TerminalTransport`) — so every hop back to
/// UI/state here goes through an explicit `DispatchQueue.main.async` rather than relying on
/// actor isolation.
enum TerminalConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case failed
}

/// Decides whether flushed PTY bytes are drawn now or held until the surface is on screen.
/// `isShown` and flush both run on the main thread.
struct HiddenTerminalOutput {
    enum Decision: Equatable {
        case feed([UInt8])
        case hold
    }

    private(set) var held: [UInt8] = []

    /// How much hidden output is kept. Older bytes are dropped so a warm session that keeps
    /// printing cannot grow the hold without bound. The tail is what the screen shows on return.
    static let maxHeldBytes = 256 * 1024

    /// Shown output is returned for an immediate feed. Hidden output is appended to the hold.
    /// If the surface is already shown and bytes were still held, they are released in front of
    /// `bytes` as one feed so the screen catches up in order.
    mutating func receive(_ bytes: [UInt8], isShown: Bool) -> Decision {
        guard isShown else {
            appendHeld(bytes)
            return .hold
        }
        guard !held.isEmpty else { return .feed(bytes) }
        if !bytes.isEmpty {
            held.append(contentsOf: bytes)
        }
        let pending = held
        held.removeAll(keepingCapacity: true)
        return .feed(pending)
    }

    /// Bytes to feed when the surface becomes visible. Hiding leaves the hold in place.
    /// A second call after a successful flush returns nil so the same bytes are not replayed.
    mutating func flushHeld(isShown: Bool) -> [UInt8]? {
        guard isShown, !held.isEmpty else { return nil }
        let pending = held
        held.removeAll(keepingCapacity: true)
        return pending
    }

    /// Drops held bytes. Used on disconnect and reconnect so the next session is not replayed.
    mutating func clear() {
        held.removeAll(keepingCapacity: false)
    }

    private mutating func appendHeld(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        held.append(contentsOf: bytes)
        if held.count > Self.maxHeldBytes {
            held.removeFirst(held.count - Self.maxHeldBytes)
        }
    }
}

final class TerminalCoordinator: TerminalViewDelegate {
    weak var terminalView: TerminalView?
    /// The connect failed. `TerminalCoordinator.message(for:)` words it for an alert.
    var onError: ((Error) -> Void)?
    var onDisconnected: ((Int?) -> Void)?
    var onStateChange: ((TerminalConnectionState) -> Void)?
    /// The user typed into the terminal view. SwiftTerm's own replies through the same channel
    /// (DA/DSR/cursor, focus and mouse reports, colour and version replies) don't count, and
    /// neither do bytes sent with `send(_:)`.
    var onUserInput: (() -> Void)?
    /// `systemUptime` of the last key, click, scroll, touch or paste on this terminal. Gates
    /// OSC 52 clipboard writes (see `TerminalClipboard.accepts`). Monotonic, main thread.
    private var lastUserInputUptime: TimeInterval?
    /// The visible rows, at most every `screenCheckDelay` after output arrives. Set it to watch
    /// for a Claude or Codex question (see `TerminalPrompt`).
    var onScreenChange: (([String]) -> Void)?
    /// The folder the conversation works in, where a clicked relative path starts.
    var linkFolder: String?
    /// The computer's name, for a clicked path that is on it and not here.
    var linkHostName: String?
    /// Pasted photos on their way to the computer; the surface shows their status.
    let photoUploads = PhotoUploads()
    private var screenCheckPending = false
    private let screenCheckDelay: TimeInterval = 0.25
    /// The surface is the one on screen. Output for a background conversation is held and fed
    /// once from `setShown(true)`. A hidden surface does not take the keyboard or play the
    /// connect sound. Set on the main thread; the coalescer flushes on the main thread too.
    private(set) var isShown = true

    private let hostConfig: HostConnectionConfig
    private let mode: TerminalMode
    private var session: (any TerminalTransport)?
    private(set) var state: TerminalConnectionState = .idle {
        didSet { onStateChange?(state) }
    }

    /// Batches remote output into one `feed()` per display frame instead of one per inbound SSH
    /// chunk. `append` is thread-safe and called from `session.onOutput`, which arrives off the
    /// main thread; `onFlush` runs after the injected scheduler hops to the main thread.
    private let coalescer: TerminalOutputCoalescer

    /// Bytes flushed while this surface is off screen. Cleared in `disconnect()`, which
    /// `reconnect()` calls first, so the next session is not replayed.
    private var hiddenOutput = HiddenTerminalOutput()

    /// Keeps default-coloured text readable on a background a program chose for the other
    /// palette (see `TerminalContrastGuard`). Main thread only, like the flush that uses it.
    private var contrastGuard = TerminalContrastGuard(palette: TerminalPalette.light.contrastPalette)
    private var guardedPalette: TerminalPalette = .light
    /// Tells tmux whether the palette is light or dark (see `TerminalThemeReporter`).
    private var themeReporter = TerminalThemeReporter(theme: .light)

    /// Debounces `sizeChanged` reports (see `TerminalResizeDebouncer`). Only ever touched from
    /// the main thread.
    private let resizeDebouncer: TerminalResizeDebouncer

    private let makeTransport: (HostConnectionConfig, TerminalMode) -> any TerminalTransport

    /// Bumped on every connect and disconnect. A pane that exits (Cursor does this) delivers
    /// its close on the next main turn. Reconnect must ignore that late close, or it marks
    /// the new session failed and the Disconnected card never leaves.
    private var sessionGeneration = 0

    init(
        hostConfig: HostConnectionConfig,
        mode: TerminalMode,
        makeTransport: @escaping (HostConnectionConfig, TerminalMode) -> any TerminalTransport = {
            SSHTerminalSession(config: $0, mode: $1)
        },
        resizeScheduler: TerminalResizeDebouncer.Scheduler? = nil
    ) {
        self.hostConfig = hostConfig
        self.mode = mode
        self.makeTransport = makeTransport
        self.coalescer = TerminalOutputCoalescer { drain in
            DispatchQueue.main.async(execute: drain)
        }
        let scheduler = resizeScheduler ?? { work in
            #if os(macOS)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: work)
            #else
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
            #endif
        }
        #if os(macOS)
        self.resizeDebouncer = TerminalResizeDebouncer(scheduler: scheduler, liveUpdates: true)
        #else
        self.resizeDebouncer = TerminalResizeDebouncer(scheduler: scheduler)
        #endif
        // Safe to capture `self` here: by this point every stored property has an initial
        // value, so `self` is fully initialized.
        self.coalescer.onFlush = { [weak self] token, bytes in
            self?.deliverFlushed(token, bytes)
        }
    }

    /// Shown surfaces feed SwiftTerm immediately. Hidden ones append to `hiddenOutput` and
    /// catch up in one feed from `setShown(true)`. Bytes from a session `disconnect()` already
    /// retired are ignored, including a drain that was queued before the disconnect.
    private func deliverFlushed(_ token: Int, _ bytes: [UInt8]) {
        guard token == sessionGeneration else { return }
        // Answered on arrival, even while hidden, so tmux isn't left waiting.
        let replies = themeReporter.scan(bytes)
        if !replies.isEmpty { session?.send(replies[...]) }
        deliver(contrastGuard.process(bytes))
    }

    private func deliver(_ bytes: [UInt8]) {
        switch hiddenOutput.receive(bytes, isShown: isShown) {
        case .feed(let pending):
            guard !pending.isEmpty else { return }
            feedTerminal(pending[...])
        case .hold:
            break
        }
    }

    /// Records whether this surface is on screen and, when it becomes visible, feeds every
    /// byte held while it was hidden. Hiding cancels a resize already waiting out the
    /// debounce, so that window-change cannot land on the hidden session.
    func setShown(_ shown: Bool) {
        isShown = shown
        guard shown else {
            resizeDebouncer.cancelPending()
            return
        }
        guard terminalView != nil else { return }
        flushHeldOutput()
        sendThemeNotice()
    }

    /// Called before the Mac grid changes dimensions, including when a hidden grid returns.
    func flushHeldOutput() {
        coalescer.flush()
        if let pending = hiddenOutput.flushHeld(isShown: true) {
            feedTerminal(pending[...])
        }
    }

    /// Tells tmux the palette's theme if it changed since tmux last heard. Only while shown:
    /// tmux follows up with colour queries, and a hidden surface holds them unanswered.
    private func sendThemeNotice() {
        guard isShown, let notice = themeReporter.pendingNotice() else { return }
        session?.send(notice[...])
    }

    /// The palette the surface draws with. Output from here on is checked against it.
    func setPalette(_ palette: TerminalPalette) {
        guard palette != guardedPalette else { return }
        guardedPalette = palette
        // Goes through the same path as output, so it lands after any bytes still held.
        if let fix = contrastGuard.setPalette(palette.contrastPalette) {
            deliver(fix)
        }
        // Sent after `TerminalAppearance.apply`, so SwiftTerm already reports the new colours
        // when tmux asks for them again.
        themeReporter.setTheme(palette.isDark ? .dark : .light)
        sendThemeNotice()
    }

    func attach(to terminalView: TerminalView) {
        guard self.terminalView !== terminalView else { return }
        self.terminalView = terminalView
        terminalView.terminalDelegate = self
    }

    /// Connects and execs the attach command. Safe to call once; subsequent calls (e.g. from a
    /// SwiftUI `.task` re-run) are a no-op while a session already exists.
    func connect() async {
        guard session == nil, let terminalView else { return }
        sessionGeneration += 1
        let generation = sessionGeneration
        state = .connecting
        let terminal = terminalView.terminalDimensions
        let cols = terminal.cols > 0 ? terminal.cols : 80
        let rows = terminal.rows > 0 ? terminal.rows : 24

        let session = makeTransport(hostConfig, mode)
        let outputToken = generation
        session.onOutput = { [weak self] bytes in
            // Arrives off the main thread. The coalescer is thread-safe and hops to the main
            // thread, where a shown surface feeds SwiftTerm and a hidden one holds the bytes.
            // `outputToken` is this connect's generation, so a flush from the session
            // `disconnect()` retired cannot land on the next one.
            self?.coalescer.append(bytes, token: outputToken)
        }
        session.onDisconnect = { [weak self] exitStatus in
            DispatchQueue.main.async {
                guard let self, self.sessionGeneration == generation else { return }
                self.session = nil
                self.state = .failed
                self.onDisconnected?(exitStatus)
            }
        }
        self.session = session

        do {
            try await session.connect(cols: cols, rows: rows)
            guard sessionGeneration == generation else { return }
            let liveTerminal = terminalView.terminalDimensions
            // The PTY was already requested at cols x rows; only tell the host if the view
            // actually changed size while connecting. An unnecessary window-change makes tmux
            // repaint the whole screen at the worst possible moment.
            if liveTerminal.cols > 0, liveTerminal.rows > 0,
               liveTerminal.cols != cols || liveTerminal.rows != rows {
                session.resize(cols: liveTerminal.cols, rows: liveTerminal.rows)
                resizeDebouncer.noteSentSize(cols: liveTerminal.cols, rows: liveTerminal.rows)
            } else {
                resizeDebouncer.noteSentSize(cols: cols, rows: rows)
            }
            state = .connected
        } catch {
            guard sessionGeneration == generation else { return }
            TerminalConnectionDiagnostics.record(error, host: hostConfig.host)
            self.session = nil
            state = .failed
            DispatchQueue.main.async { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.onError?(error)
            }
        }
    }

    /// Closes the SSH connection only. `tmux` keeps the session running on the remote host.
    func disconnect() {
        // Must run before tearing down `session`: without it, a resize debounced for this
        // session could still fire later (after a `reconnect()`) and land — at a now-stale
        // size — on whatever new session replaces it.
        // Also drops this session's generation so its close, which arrives on a later turn,
        // cannot fail the session `reconnect()` is about to open.
        sessionGeneration += 1
        resizeDebouncer.cancelPending()
        photoUploads.cancelAll()
        // Drop output held while this surface was hidden, and anything still queued in the
        // coalescer. A drain already scheduled then flushes an empty buffer. `reconnect()`
        // calls this before opening the next session, so that session is not replayed.
        hiddenOutput.clear()
        coalescer.discard()
        themeReporter.reset()
        if let fix = contrastGuard.reset() {
            feedTerminal(fix[...])
        }
        session?.disconnect()
        session = nil
    }

    private func feedTerminal(_ bytes: ArraySlice<UInt8>) {
        #if os(macOS)
        if let view = terminalView as? LocalClipboardTerminalView {
            view.feedPreservingSelection(bytes)
            return
        }
        #endif
        terminalView?.feed(byteArray: bytes)
        scheduleScreenCheck()
    }

    private func scheduleScreenCheck() {
        guard onScreenChange != nil, !screenCheckPending else { return }
        screenCheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + screenCheckDelay) { [weak self] in
            guard let self else { return }
            screenCheckPending = false
            onScreenChange?(screenLines())
        }
    }

    /// Read the live screen even while the viewport is scrolled into history.
    func screenLines() -> [String] {
        terminalView?.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0))?
            .rows.map(\.text) ?? []
    }

    func currentPrompt() -> TerminalPrompt? {
        TerminalPrompt.parse(screen: screenLines())
    }

    /// The prompt still on screen, if it is the one the user was shown.
    private func sameShown(_ prompt: TerminalPrompt) -> TerminalPrompt? {
        guard state == .connected, let current = currentPrompt(), current.signature == prompt.signature else { return nil }
        return current
    }

    /// Chooses `option` with arrow keys and Enter, only if `prompt` is still the one on screen.
    /// Moves from where the cursor is now, which may differ from when the prompt was read.
    func answer(_ prompt: TerminalPrompt, option: Int, tool: String) -> Bool {
        guard let current = sameShown(prompt), current.options.indices.contains(option) else { return false }
        send(current.keys(toChoose: option, tool: tool))
        return true
    }

    /// An option that takes words. Claude's "Type something" takes them while highlighted; an
    /// option like Codex's "tell Codex what to do differently" is chosen first and the words
    /// go to the input box once the menu has closed (3 s at most).
    @MainActor
    func answer(_ prompt: TerminalPrompt, option: Int, text: String, tool: String) async -> Bool {
        guard let current = sameShown(prompt), current.options.indices.contains(option) else { return false }
        if current.options[option].typesInPlace {
            send(current.keys(toChoose: option, tool: tool, enter: false))
            submit(text)
            return true
        }
        send(current.keys(toChoose: option, tool: tool))
        let deadline = ContinuousClock.now + .seconds(3)
        while currentPrompt()?.signature == prompt.signature, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, state == .connected else { return false }
        }
        // Still in that menu, or another question took its place: the words would answer it.
        guard currentPrompt() == nil else { return false }
        return await submitWhenPasteReady(text, timeout: .seconds(3))
    }

    func send(_ bytes: [UInt8]) {
        session?.send(bytes[...])
    }

    /// Pastes the clipboard the way SwiftTerm's own paste does: bracketed when the program
    /// asked for bracketed paste, so a multi-line paste isn't taken as several Returns.
    /// A photo on the clipboard is copied to the computer and its path is pasted.
    func pasteFromClipboard() {
        if pastePhotoFromClipboard() { return }
        guard let text = PlatformSupport.pasteboardString, !text.isEmpty else { return }
        noteUserInputEvent()
        send(TerminalPaste.bytes(for: text, bracketed: isBracketedPasteMode))
    }

    /// True when a clipboard photo is being copied to the computer over SSH.
    func pastePhotoFromClipboard() -> Bool {
        guard state == .connected, let photo = PastedPhoto.fromClipboard() else { return false }
        noteUserInputEvent()
        photoUploads.start(photo, config: hostConfig) { [weak self] path in
            self?.insertAttachment(path)
        }
        return true
    }

    /// An attachment is ready on this host. Match the terminal photo paste's expiry.
    func insertAttachment(_ path: String) {
        let config = hostConfig
        Task.detached {
            _ = try? await NIOSSHClient().exec(config, command: PhotoUpload.deleteCommand(paths: [path]))
        }
        guard state == .connected else { return }
        send(TerminalPaste.bytes(for: PhotoUpload.typed(path) + " ", bracketed: isBracketedPasteMode))
        onUserInput?()
    }

    /// Types `text` as a paste, then Return.
    func submit(_ text: String) {
        send(TerminalPaste.submission(text, bracketed: isBracketedPasteMode))
    }

    /// `submit` once the program has turned bracketed paste on, which a tool that is still
    /// starting hasn't done yet. Gives up waiting after `timeout` and types it as before.
    /// False when nothing was typed: the wait was cancelled or the connection went.
    @MainActor
    func submitWhenPasteReady(_ text: String, timeout: Duration = .seconds(8)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !isBracketedPasteMode, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, state == .connected else { return false }
        }
        guard !Task.isCancelled, state == .connected else { return false }
        submit(text)
        return true
    }

    /// Chat drafts are sent only as bracketed pastes. Preserve all whitespace, including
    /// final blank lines, and never send a multiline draft as individual terminal commands.
    @MainActor
    func sendMessage(_ text: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while !isBracketedPasteMode, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, state == .connected else { return false }
        }
        guard !Task.isCancelled, state == .connected, session != nil, isShown, isBracketedPasteMode else { return false }
        // Return would pick the highlighted option of a question that appeared since the chat
        // last looked; the caller keeps the draft.
        guard currentPrompt() == nil else { return false }
        send(TerminalPaste.bytes(for: text, bracketed: true) + [0x0D])
        onUserInput?()
        return true
    }

    /// The program in the terminal turned bracketed paste on (`ESC[?2004h`).
    private var isBracketedPasteMode: Bool {
        terminalView?.terminalInputStateSnapshot()?.bracketedPasteMode ?? false
    }

    /// Runs `disconnect()` on this turn, before the first await, so a close already queued
    /// for the pane that just exited cannot fail the session this opens.
    @MainActor
    func reconnect() async {
        disconnect()
        await connect()
    }

    /// Makes the embedded `TerminalView` first responder so the soft keyboard appears.
    func focusTerminal() {
        guard isShown, let terminalView else { return }
        #if os(iOS)
        if !terminalView.isFirstResponder {
            _ = terminalView.becomeFirstResponder()
        }
        #else
        if terminalView.window?.firstResponder !== terminalView {
            terminalView.window?.makeFirstResponder(terminalView)
        }
        #endif
    }

    /// Drops keyboard focus if this terminal has it, so a hidden session doesn't keep typing.
    func resignFocus() {
        guard let terminalView else { return }
        #if os(iOS)
        if terminalView.isFirstResponder {
            _ = terminalView.resignFirstResponder()
        }
        #else
        if terminalView.window?.firstResponder === terminalView {
            terminalView.window?.makeFirstResponder(nil)
        }
        #endif
    }

    #if os(iOS)
    /// Puts the soft keyboard away.
    func hideKeyboard() {
        guard let terminalView, terminalView.isFirstResponder else { return }
        _ = terminalView.resignFirstResponder()
    }

    /// SwiftTerm's sticky Ctrl: applies to the next typed key, then resets itself (posting
    /// `.terminalViewControlModifierReset`).
    var controlModifier: Bool {
        get { terminalView?.controlModifier ?? false }
        set { terminalView?.controlModifier = newValue }
    }
    #endif

    /// Best-effort clipboard copy: copies the active selection if there is one, otherwise
    /// briefly selects the whole visible buffer to grab its text. True when something was
    /// copied, so the caller can say so.
    @discardableResult
    func copySelection() -> Bool {
        guard let terminalView else { return false }
        let text: String?
        if terminalView.selectionActive {
            #if os(macOS)
            text = (terminalView as? LocalClipboardTerminalView)?.clipboardSelectionText() ?? terminalView.getSelection()
            #else
            text = terminalView.getSelection()
            #endif
        } else {
            terminalView.selectAll()
            text = terminalView.getSelection()
            terminalView.selectNone()
        }
        guard let text, !text.isEmpty else { return false }
        PlatformSupport.pasteboardString = text
        return true
    }

    // MARK: TerminalViewDelegate

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        // A frame kept mounted behind the one on screen can be given a useless size. Applying
        // it would resize that tmux session. The real size is sent again when it is shown.
        guard isShown else {
            resizeDebouncer.noteUnsentSize(cols: newCols, rows: newRows)
            return
        }
        resizeDebouncer.sizeChanged(cols: newCols, rows: newRows) { [weak self] cols, rows in
            guard let self, self.isShown else { return }
            self.session?.resize(cols: cols, rows: rows)
        }
    }

    /// The frame came back on screen: tell tmux the size it has now.
    func syncSizeToView() {
        guard let terminalView else { return }
        let terminal = terminalView.terminalDimensions
        sizeChanged(source: terminalView, newCols: terminal.cols, newRows: terminal.rows)
    }

    /// Called for every key, pointer, scroll or touch event the view receives, and for a paste.
    func noteUserInputEvent() {
        lastUserInputUptime = ProcessInfo.processInfo.systemUptime
    }

    /// The user can see this terminal: it is the one shown, the app is active and, on the Mac,
    /// its window is the key window. A hidden or background terminal has no business writing
    /// to the clipboard.
    private var isFrontmost: Bool {
        guard isShown else { return false }
        #if os(macOS)
        return NSApp.isActive && terminalView?.window?.isKeyWindow == true
        #else
        return UIApplication.shared.applicationState == .active
        #endif
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !TerminalInputClassifier.isTerminalReport(Array(data)) {
            noteUserInputEvent()
            onUserInput?()
        }
        session?.send(data)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func scrolled(source: TerminalView, position: Double) {}

    /// Takes the link as printed. SwiftTerm's default turns a path into a `file:` URL and blocks
    /// scripts, which matters for opening a file; here a file is only ever revealed.
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        #if os(macOS)
        if let view = source as? LocalClipboardTerminalView, !view.shouldOpenClickedLink() { return }
        #endif
        #if os(macOS)
        let isLocal = ThisMac.matches(hostConfig)
        #else
        let isLocal = false
        #endif
        switch TerminalLink.target(for: request.link, folder: linkFolder, isLocal: isLocal) {
        case .web(let url): PlatformSupport.open(url)
        case .file(let url): PlatformSupport.reveal(url)
        case .missing(let path):
            #if os(macOS)
            ClickedPathMenu.show(path: path, title: "File not found", in: source)
            #else
            break
            #endif
        case .remote(let path):
            #if os(macOS)
            ClickedPathMenu.show(path: path, title: "This file is on \(linkHostName ?? hostConfig.host)", in: source)
            #else
            break
            #endif
        case nil: break
        }
    }

    /// OSC 52 from the session: tmux (`set-clipboard external`) or the program itself. SwiftTerm's
    /// default delegate drops this, so a copy inside the session never reached this computer.
    /// Applied only for a visible terminal within `TerminalClipboard.inputWindow` of the user's
    /// last input, and never to clear the clipboard.
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let decoded = TerminalClipboard.pasteboardText(from: content) else { return }
        let apply = { [weak self] in
            guard let self else { return }
            let since = self.lastUserInputUptime.map { ProcessInfo.processInfo.systemUptime - $0 }
            guard TerminalClipboard.accepts(text: decoded, isFrontmost: self.isFrontmost, secondsSinceUserInput: since) else { return }
            PlatformSupport.pasteboardString = TerminalClipboard.sanitized(decoded)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    static func message(for error: Error) -> String {
        if let error = error as? SSHRemoteError {
            return error.userMessage
        }
        switch error {
        case SSHTerminalSessionError.invalidPrivateKey:
            return "The SSH key for this host could not be parsed."
        case SSHTerminalSessionError.connectionFailed:
            return "Could not reach the host. Check the network and try again."
        case SSHTerminalSessionError.channelSetupFailed:
            return "The SSH server rejected the terminal session."
        default:
            return "Connection failed: \(error.localizedDescription)"
        }
    }
}

/// Interactive terminal for a single tmux session. On iOS the surface docks the key bar (Esc,
/// Tab, Ctrl, arrows) under it. Detaching closes SSH only — tmux keeps running on the host.
struct TerminalScreen: View {
    let hostConfig: HostConnectionConfig
    let mode: TerminalMode
    let title: String
    let onKill: () async throws -> Void
    private let onDetach: (() -> Void)?
    private let makeTransport: (HostConnectionConfig, TerminalMode) -> any TerminalTransport

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("terminal.theme") private var themeRaw = TerminalTheme.system.rawValue
    @State private var terminal = TerminalHandle()
    @State private var errorMessage: String?
    @State private var killErrorMessage: String?
    @State private var showingKillConfirmation = false
    @State private var copied = TransientValue<Bool>(for: .toast)

    init(
        hostConfig: HostConnectionConfig,
        mode: TerminalMode,
        title: String,
        onKill: @escaping () async throws -> Void,
        onDetach: (() -> Void)? = nil,
        makeTransport: @escaping (HostConnectionConfig, TerminalMode) -> any TerminalTransport = {
            SSHTerminalSession(config: $0, mode: $1)
        }
    ) {
        self.hostConfig = hostConfig
        self.mode = mode
        self.title = title
        self.onKill = onKill
        self.onDetach = onDetach
        self.makeTransport = makeTransport
    }

    private func detach() {
        if let onDetach { onDetach() } else { dismiss() }
    }

    private var palette: TerminalPalette {
        TerminalAppearance.palette(theme: TerminalTheme(rawValue: themeRaw) ?? .system, colorScheme: colorScheme, skin: SkinStore.shared.skin)
    }

    var body: some View {
        TerminalSurface(
            config: hostConfig,
            mode: mode,
            handle: terminal,
            onDetach: { detach() },
            disconnectedMessage: "The SSH connection was closed.",
            onConnectionFailed: { error in errorMessage = TerminalCoordinator.message(for: error) },
            makeTransport: makeTransport
        )
        .overlay(alignment: .top) {
            if copied.value == true {
                CopiedToast().transition(.opacity)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarBackground(Color(palette.background).opacity(0.85), for: .navigationBar)
        .toolbarColorScheme(palette.isDark ? .dark : .light, for: .navigationBar)
        .toolbar {
            // Phosphor's headings are monospaced; this screen styles its own bar, which the
            // global title font doesn't reach, so it draws the title itself (Standard: system).
            if SkinStore.shared.skin.headingFontDesign != nil {
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(.headline)
                        .fontDesign(SkinStore.shared.skin.headingFontDesign)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            // No ⌨ here on iOS: the key bar's ⌨ shows and hides the keyboard.
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        terminal.focus()
                    } label: {
                        Label("Show Keyboard", systemImage: "keyboard")
                    }
                    Button {
                        terminal.paste()
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        errorMessage = nil
                        terminal.reconnect()
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                    }
                    Button {
                        copyScreen()
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    if case .attach = mode {
                        Button(role: .destructive) {
                            showingKillConfirmation = true
                        } label: {
                            Label("Kill Session", systemImage: "xmark.circle")
                        }
                    }
                    Button {
                        detach()
                    } label: {
                        Label("Detach", systemImage: "arrow.uturn.left")
                    }
                } label: {
                    // Coloured here, not by the bar's cached tint, so it follows a skin switch.
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(DS.accent)
                }
            }
        }
        .confirmationDialog(
            "Kill this session? This ends the tmux session on the remote host.",
            isPresented: $showingKillConfirmation,
            titleVisibility: .visible
        ) {
            Button("Kill Session", role: .destructive) {
                Task {
                    do {
                        try await onKill()
                        dismiss()
                    } catch {
                        killErrorMessage = Self.killMessage(for: error)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "Could Not Kill Session",
            isPresented: Binding(
                get: { killErrorMessage != nil },
                set: { if !$0 { killErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(killErrorMessage ?? "")
        }
        .alert(
            "Connection Error",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { dismiss() }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    /// Copies the selection, or else the screen, and says so like the conversation frame does.
    private func copyScreen() {
        guard terminal.copyScreen() else { return }
        copied.show(true)
    }

    private static func killMessage(for error: Error) -> String {
        if let sshError = error as? SSHRemoteError {
            return sshError.userMessage
        }
        return "Could not kill the session: \(error.localizedDescription)"
    }
}
