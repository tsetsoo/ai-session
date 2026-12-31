import AISessionCore
import SwiftTerm
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Where a pointer event on a conversation's terminal should land.
///
/// The grid is an AppKit or UIKit view, so a SwiftUI card drawn over it does not win hit
/// testing. Cursor leaves mouse reporting on, and the click becomes a report to a pane that
/// has already exited. The Reconnect button has to be a view above the grid. A conversation
/// kept mounted behind the one on screen passes the event through, or its grid takes the click.
enum TerminalHitTarget: Equatable {
    /// The grid on screen, connected.
    case grid
    /// The Disconnected card, in front of the grid.
    case cover
    /// A conversation that is not the one on screen.
    case passThrough

    static func resolve(isFrontmost: Bool, isDisconnected: Bool) -> TerminalHitTarget {
        guard isFrontmost else { return .passThrough }
        return isDisconnected ? .cover : .grid
    }
}

#if os(macOS)
/// Dragging selects locally even when tmux or the agent requests mouse events. A plain click
/// opens the link under it; anywhere else it goes to the remote program, if that takes clicks.
/// Option sends the whole gesture there; wheel events keep their normal remote scrolling.
final class LocalClipboardTerminalView: TerminalView {
    /// The conversation's tool, for the bytes Shift+Return sends.
    var tool: String?
    var clipboardCode: [String] = []
    var onDropFiles: (([URL]) -> Bool)?
    var onPastePhoto: (() -> Bool)?
    var canDropFiles = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    private func droppedFiles(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accepts = canDropFiles && !droppedFiles(sender).isEmpty
        wantsLayer = true
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.borderWidth = accepts ? 2 : 0
        return accepts ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        layer?.borderWidth = 0
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        let urls = droppedFiles(sender)
        guard canDropFiles, !urls.isEmpty else { return false }
        window?.makeFirstResponder(self)
        return onDropFiles?(urls) ?? false
    }

    private var keyMonitor: Any?
    private var reportsPointerGesture = false
    /// The press of a click that may still go to the remote program.
    private var pendingClick: NSEvent?
    private var linkWasHit = false
    private var clickCount = 0

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        reportsPointerGesture = event.modifierFlags.contains(.option)
        linkWasHit = false
        clickCount = event.clickCount
        // A click that clears a selection, or belongs to a double-click, stays local.
        let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
        let isPlainClick = event.clickCount == 1 && modifiers.isEmpty && !selectionActive
        pendingClick = isPlainClick ? event : nil
        withPointerReporting { super.mouseDown(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        withPointerReporting { super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        withPointerReporting { super.mouseUp(with: event) }
        reportsPointerGesture = false
        clickCount = 0
        guard let press = pendingClick else { return }
        pendingClick = nil
        // Whether this is a click or a drag is only known now, so the program gets the press
        // and the release together.
        guard !linkWasHit, !selectionActive, allowMouseReporting, currentMouseMode != .off else { return }
        super.mouseDown(with: press)
        super.mouseUp(with: event)
    }

    /// Called for a link under the pointer. False when it must not open: the second click of a
    /// double-click selects the word, and the first one already opened the link.
    func shouldOpenClickedLink() -> Bool {
        linkWasHit = true
        return clickCount <= 1
    }

    /// Links react to the pointer without ⌘. Set once the view has a size, because SwiftTerm
    /// tracks the pointer over the frame it has at that moment.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize.width > 0, newSize.height > 0, linkHighlightMode != .hover {
            linkHighlightMode = .hover
        }
    }

    private func withPointerReporting(_ action: () -> Void) {
        let previous = allowMouseReporting
        allowMouseReporting = previous && reportsPointerGesture
        defer { allowMouseReporting = previous }
        action()
    }

    func feedPreservingSelection(_ bytes: ArraySlice<UInt8>) {
        // SwiftTerm clears selection at the start of every feed while mouse reporting is
        // enabled. Suppress it only during output so remote wheel gestures still work.
        let previous = allowMouseReporting
        allowMouseReporting = false
        defer { allowMouseReporting = previous }
        feed(byteArray: bytes)
    }

    override func copy(_ sender: Any) {
        copySelection(to: .general)
    }

    override func paste(_ sender: Any) {
        if onPastePhoto?() == true { return }
        super.paste(sender)
    }

    func copySelection(to clipboard: NSPasteboard) {
        guard selectionActive else { return }
        let text = clipboardSelectionText()
        guard !text.isEmpty else { return }
        clipboard.clearContents()
        clipboard.setString(text, forType: .string)
    }

    func clipboardSelectionText() -> String {
        CommandClipboard.text(for: getSelection() ?? "", candidates: clipboardCode)
    }

    /// Keys SwiftTerm gets wrong on the Mac. Shift+Return sends a plain carriage return, so the
    /// agent submits instead of starting a new line. ⌘← and ⌘→ become "move to left/right end of
    /// line", which SwiftTerm ignores, and ⌘⌫ does nothing either. Its `keyDown` can't be
    /// overridden from here; a local monitor catches these while this view has focus.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, self.window?.firstResponder === self else { return event }
            let flags = event.modifierFlags.intersection([.shift, .command, .control, .option])
            if self.tool == "codex", flags == .control, event.charactersIgnoringModifiers == "v",
               self.onPastePhoto?() == true {
                return nil
            }
            guard let bytes = Self.bytes(for: event, tool: self.tool ?? "claude") else { return event }
            self.send(bytes)
            return nil
        }
    }

    /// Shift+Return (or keypad Enter) sends the key bar's ⇧⏎. With ⌘ alone: ← is Ctrl+A (start
    /// of line), → is Ctrl+E (end of line), ⌫ is Ctrl+U (delete to the start of the line).
    private static func bytes(for event: NSEvent, tool: String) -> [UInt8]? {
        let flags = event.modifierFlags.intersection([.shift, .command, .control, .option])
        switch (flags, event.keyCode) {
        case (.shift, 36), (.shift, 76): return TerminalKey.shiftEnter.bytes(tool: tool)
        case (.command, 123): return [0x01]
        case (.command, 124): return [0x05]
        case (.command, 51): return [0x15]
        default: return nil
        }
    }
}

/// A menu at the pointer for a clicked path Finder can't show: why, and Copy Path. Copying
/// without asking would let a stray click replace the clipboard.
final class ClickedPathMenu: NSObject {
    private let path: String

    private init(path: String) { self.path = path }

    static func show(path: String, title: String, in view: NSView) {
        // After the click is handled: the menu runs its own event loop until it closes.
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window else { return }
            let owner = ClickedPathMenu(path: path)
            let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            withExtendedLifetime(owner) {
                _ = owner.menu(title: title).popUp(positioning: nil, at: point, in: view)
            }
        }
    }

    static func testing(path: String, title: String) -> (owner: ClickedPathMenu, menu: NSMenu) {
        let owner = ClickedPathMenu(path: path)
        return (owner, owner.menu(title: title))
    }

    private func menu(title: String) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for text in [title, path] {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let copy = NSMenuItem(title: "Copy Path", action: #selector(copyPath), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        return menu
    }

    @objc private func copyPath() { PlatformSupport.pasteboardString = path }
}

/// Hosts the terminal and, while disconnected, the Reconnect card in front of it.
/// The card is a subview, so AppKit hit testing reaches the button. Hidden grids keep their
/// dimensions until held output has been parsed at the size that produced it.
final class TerminalClickGate: NSView {
    let terminalView: TerminalView
    var beforeGridResize: (() -> Void)?
    /// A key, click, drag or scroll for this terminal's window (see `TerminalClipboard`).
    var onUserInput: (() -> Void)?
    private var inputMonitor: Any?
    var onKeyboardFocusChanged: (() -> Void)?
    private var firstResponderObservation: NSKeyValueObservation?
    private var coverView: NSView?
    private var passesThrough = false

    init(terminalView: TerminalView) {
        self.terminalView = terminalView
        super.init(frame: .zero)
        terminalView.translatesAutoresizingMaskIntoConstraints = true
        terminalView.autoresizingMask = []
        terminalView.frame = bounds
        addSubview(terminalView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        firstResponderObservation = window?.observe(\.firstResponder) { [weak self] _, _ in
            self?.scheduleFocusUpdate()
        }
        scheduleFocusUpdate()
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        guard window != nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel,
        ]
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .keyDown {
                if self.window?.firstResponder === self.terminalView { self.onUserInput?() }
            } else if self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                self.onUserInput?()
            }
            return event
        }
    }

    private func scheduleFocusUpdate() {
        DispatchQueue.main.async { [weak self] in self?.onKeyboardFocusChanged?() }
    }

    func apply(_ target: TerminalHitTarget, cover: NSView? = nil) {
        switch target {
        case .cover:
            guard let cover else {
                passesThrough = true
                setCover(nil)
                return
            }
            passesThrough = false
            setCover(cover)
        case .grid:
            passesThrough = false
            setCover(nil)
        case .passThrough:
            passesThrough = true
            setCover(nil)
        }
        resizeGridIfShown()
    }

    override func layout() {
        super.layout()
        resizeGridIfShown()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resizeGridIfShown()
    }

    private func resizeGridIfShown() {
        guard !passesThrough, terminalView.frame != bounds else { return }
        // Cursor-addressed output belongs to the old grid. Replaying it after a resize
        // leaves fragments and background fills in unrelated columns.
        beforeGridResize?()
        terminalView.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if passesThrough { return nil }
        return super.hitTest(point)
    }

    private func setCover(_ view: NSView?) {
        guard view !== coverView else { return }
        coverView?.removeFromSuperview()
        coverView = view
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

/// AppKit host for SwiftTerm's macOS `TerminalView`. Copy/Paste/Select All come from the
/// standard Edit menu: they target the first responder, which is this view once focused.
private struct TerminalContainerView: NSViewRepresentable {
    let coordinator: TerminalCoordinator
    let palette: TerminalPalette
    let fontSize: Double
    let hitTarget: TerminalHitTarget
    let cover: AnyView?
    let tool: String?
    let selectsTextOnDrag: Bool
    let canDropFiles: Bool
    let onDropFiles: ([URL]) -> Bool
    let onKeyboardFocusChanged: () -> Void

    func makeCoordinator() -> CoverHost { CoverHost() }

    final class CoverHost {
        let view = NSHostingView(rootView: AnyView(EmptyView()))
    }

    func makeNSView(context: Context) -> TerminalClickGate {
        let view = selectsTextOnDrag ? LocalClipboardTerminalView(frame: .zero) : TerminalView(frame: .zero)
        TerminalAppearance.apply(to: view, palette: palette, fontSize: fontSize)
        coordinator.setPalette(palette)
        view.optionAsMetaKey = true
        if let view = view as? LocalClipboardTerminalView {
            view.tool = tool
            view.canDropFiles = canDropFiles
            view.onDropFiles = onDropFiles
            view.onPastePhoto = { [weak coordinator] in coordinator?.pastePhotoFromClipboard() ?? false }
        }
        coordinator.attach(to: view)
        let gate = TerminalClickGate(terminalView: view)
        gate.onKeyboardFocusChanged = onKeyboardFocusChanged
        gate.beforeGridResize = { [weak coordinator] in coordinator?.flushHeldOutput() }
        gate.onUserInput = { [weak coordinator] in coordinator?.noteUserInputEvent() }
        updateCover(gate, context: context)
        return gate
    }

    func updateNSView(_ gate: TerminalClickGate, context: Context) {
        TerminalAppearance.apply(to: gate.terminalView, palette: palette, fontSize: fontSize)
        coordinator.setPalette(palette)
        if let view = gate.terminalView as? LocalClipboardTerminalView {
            view.tool = tool
            view.canDropFiles = canDropFiles
            view.onDropFiles = onDropFiles
        }
        gate.onKeyboardFocusChanged = onKeyboardFocusChanged
        coordinator.attach(to: gate.terminalView)
        updateCover(gate, context: context)
    }

    private func updateCover(_ gate: TerminalClickGate, context: Context) {
        if hitTarget == .cover, let cover {
            context.coordinator.view.rootView = cover
            gate.apply(.cover, cover: context.coordinator.view)
        } else {
            gate.apply(hitTarget)
        }
    }
}
#else
private struct TerminalContainerView: UIViewRepresentable {
    let coordinator: TerminalCoordinator
    let palette: TerminalPalette
    let fontSize: Double
    let hitTarget: TerminalHitTarget
    let showsGrid: Bool

    func makeUIView(context: Context) -> TouchScrollTerminalView {
        let view = TouchScrollTerminalView(frame: .zero)
        // The surface docks `KeyBar` instead of SwiftTerm's `TerminalAccessory`.
        view.inputAccessoryView = UIView(frame: .zero)
        view.onPastePhoto = { [weak coordinator] in coordinator?.pastePhotoFromClipboard() ?? false }
        view.onTouch = { [weak coordinator] in coordinator?.noteUserInputEvent() }
        TerminalAppearance.apply(to: view, palette: palette, fontSize: fontSize)
        coordinator.setPalette(palette)
        view.setGridVisible(showsGrid)
        view.isUserInteractionEnabled = showsGrid && hitTarget == .grid
        coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: TouchScrollTerminalView, context: Context) {
        uiView.setGridVisible(showsGrid)
        TerminalAppearance.apply(to: uiView, palette: palette, fontSize: fontSize)
        coordinator.setPalette(palette)
        coordinator.attach(to: uiView)
        let interactive = showsGrid && hitTarget == .grid
        if uiView.isUserInteractionEnabled != interactive {
            uiView.isUserInteractionEnabled = interactive
        }
    }
}
#endif

/// Lets the chrome around a `TerminalSurface` (menus, key bars) act on its terminal. The
/// surface fills it in when it appears; until then every action is a no-op.
@MainActor
@Observable
final class TerminalHandle {
    fileprivate(set) var connectionState: TerminalConnectionState = .idle
    /// The Claude or Codex question on screen, if any (see `TerminalPrompt`).
    fileprivate(set) var prompt: TerminalPrompt?
    /// All non-empty rows on screen, for answering a question the app can't read. Long
    /// approval warnings must not crowd the question or its options out of the preview.
    fileprivate(set) var screenTail: [String] = []
    @ObservationIgnored fileprivate weak var coordinator: TerminalCoordinator?
    @ObservationIgnored fileprivate var reconnectAction: () -> Void = {}

    var isConnected: Bool { connectionState == .connected }

    func reconnect() { reconnectAction() }
    func focus() { coordinator?.focusTerminal() }
    func resignFocus() { coordinator?.resignFocus() }
    func paste() { coordinator?.pasteFromClipboard() }
    func setClipboardCode(_ snippets: [String]) {
        #if os(macOS)
        (coordinator?.terminalView as? LocalClipboardTerminalView)?.clipboardCode = snippets
        #endif
    }
    /// The selection if there is one, otherwise the whole visible screen. True when something
    /// was copied.
    @discardableResult
    func copyScreen() -> Bool { coordinator?.copySelection() ?? false }
    func send(_ bytes: [UInt8]) { coordinator?.send(bytes) }
    /// Types `text` as a paste (bracketed when the program asked for it), then Return.
    func submit(_ text: String) { coordinator?.submit(text) }
    func sendMessage(_ text: String) async -> Bool { await coordinator?.sendMessage(text) ?? false }
    /// `submit`, after waiting for a tool that is still starting to turn bracketed paste on.
    /// False when nothing was typed: the wait was cancelled or the connection went.
    func submitWhenPasteReady(_ text: String) async -> Bool {
        await coordinator?.submitWhenPasteReady(text) ?? false
    }
    /// Chooses `option` only if `prompt` is still the question on screen.
    func answer(_ prompt: TerminalPrompt, option: Int, tool: String) -> Bool {
        coordinator?.answer(prompt, option: option, tool: tool) ?? false
    }
    func answer(_ prompt: TerminalPrompt, option: Int, text: String, tool: String) async -> Bool {
        await coordinator?.answer(prompt, option: option, text: text, tool: tool) ?? false
    }

    func screenChanged(_ lines: [String]) {
        let next = TerminalPrompt.parse(screen: lines)
        if next != prompt { prompt = next }
        let tail = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if tail != screenTail { screenTail = tail }
    }

    /// A question read before the connection went may already be answered, or gone; drop it.
    func connectionChanged(to state: TerminalConnectionState) {
        connectionState = state
        guard state != .connected else { return }
        if prompt != nil { prompt = nil }
        if !screenTail.isEmpty { screenTail = [] }
    }
}

/// One live terminal on a host: connects when it appears, focuses after connecting, shows the
/// connecting and disconnected states on the terminal's own background, and closes SSH when it
/// goes away (tmux keeps running on the host). On iOS it docks the `KeyBar` under the terminal.
/// Navigation chrome belongs to the caller.
struct TerminalSurface: View {
    /// Room around the grid, filled with the terminal background so it reads as terminal.
    private static var inset: CGFloat {
        #if os(macOS)
        10
        #else
        6
        #endif
    }

    let config: HostConnectionConfig
    let mode: TerminalMode
    private let hostName: String?
    private let inputDestination: String
    private let folder: String?
    private let focusOnConnect: Bool
    private let handle: TerminalHandle?
    private let onDetach: (() -> Void)?
    private let disconnectedMessage: String
    private let onConnectionFailed: (Error) -> Void
    private let onEnded: (Int?) -> Void
    private let onUserInput: () -> Void
    private let tool: String?
    private let selectsTextOnDrag: Bool
    private let approveEnabled: Bool
    /// False while another conversation is the one on screen. The session stays connected.
    private let isFrontmost: Bool
    /// On screen without being frontmost: a side-by-side pane. It draws and takes clicks;
    /// only the frontmost pane gets the toolbar. Nil: on screen exactly when frontmost.
    private let isOnScreen: Bool?
    private let showsTerminalGrid: Bool
    private var shown: Bool { isOnScreen ?? isFrontmost }

    @Environment(\.colorScheme) private var colorScheme
    /// Absent in previews and other screens that don't provide it.
    @Environment(AppModel.self) private var appModel: AppModel?
    @AppStorage("terminal.fontSize") private var fontSize = TerminalAppearance.defaultFontSize
    @AppStorage("terminal.theme") private var themeRaw = TerminalTheme.system.rawValue
    @State private var coordinator: TerminalCoordinator
    @State private var fileAttachments = FileAttachments()
    @State private var connectionState: TerminalConnectionState = .idle
    @State private var isDisconnected = false
    @State private var connectionError: String?
    @State private var hostKeyConfirmation: TOFUHostKeyStore.Confirmation?
    /// Why the session ended, for the card: a lost connection, or the tool quitting.
    @State private var ending: TerminalEnding = .connectionLost
    /// Gates `connectingOverlay`. With a warm connection pool, attach (and reconnect) are
    /// usually fast enough that showing this immediately would just be a flash; it's only
    /// raised once `.connecting`/`.idle` has held for ~250ms. Applies to every connect/reconnect,
    /// not just the first, via the `onChange` below.
    @State private var showConnectingOverlay = false
    @State private var connectingOverlayTask: Task<Void, Never>?
    #if os(iOS)
    @State private var ctrlArmed = false
    @State private var keyboardVisible = false
    #else
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var hasKeyboardFocus = false
    #endif

    /// - Parameters:
    ///   - hostName: shown while connecting; defaults to the config's host.
    ///   - folder: where the conversation works; a clicked relative path starts there.
    ///   - handle: filled in so the caller's menus can reconnect, copy, paste and focus.
    ///   - onDetach: when set, the disconnected state offers Detach next to Reconnect.
    ///   - disconnectedMessage: the line under "Disconnected" when the connection was lost.
    ///   - onConnectionFailed: the connect failed, with why.
    ///   - onEnded: the session ended, with the PTY's exit status (nil = connection dropped).
    ///   - onUserInput: the user typed into the terminal or used the key bar (not the terminal's
    ///     own replies, see `TerminalInputClassifier`).
    ///   - tool: the conversation's tool; shows Approve on the key bar (iOS) and picks the bytes for
    ///     Shift+Return. Nil hides Approve.
    ///   - approveEnabled: whether Approve can be pressed now.
    init(
        config: HostConnectionConfig,
        mode: TerminalMode,
        hostName: String? = nil,
        inputDestination: String? = nil,
        folder: String? = nil,
        focusOnConnect: Bool = true,
        handle: TerminalHandle? = nil,
        onDetach: (() -> Void)? = nil,
        disconnectedMessage: String = "The connection was closed.",
        onConnectionFailed: @escaping (Error) -> Void = { _ in },
        onEnded: @escaping (Int?) -> Void = { _ in },
        onUserInput: @escaping () -> Void = {},
        tool: String? = nil,
        selectsTextOnDrag: Bool = true,
        approveEnabled: Bool = false,
        isFrontmost: Bool = true,
        isOnScreen: Bool? = nil,
        showsTerminalGrid: Bool = true,
        makeTransport: @escaping (HostConnectionConfig, TerminalMode) -> any TerminalTransport = {
            SSHTerminalSession(config: $0, mode: $1)
        }
    ) {
        self.config = config
        self.mode = mode
        self.hostName = hostName
        self.inputDestination = inputDestination ?? hostName ?? config.host
        self.folder = folder
        self.focusOnConnect = focusOnConnect
        self.handle = handle
        self.onDetach = onDetach
        self.disconnectedMessage = disconnectedMessage
        self.onConnectionFailed = onConnectionFailed
        self.onEnded = onEnded
        self.onUserInput = onUserInput
        self.tool = tool
        self.selectsTextOnDrag = selectsTextOnDrag
        self.approveEnabled = approveEnabled
        self.isFrontmost = isFrontmost
        self.isOnScreen = isOnScreen
        self.showsTerminalGrid = showsTerminalGrid
        _coordinator = State(initialValue: TerminalCoordinator(
            hostConfig: config, mode: mode, makeTransport: makeTransport
        ))
    }

    private var palette: TerminalPalette {
        TerminalAppearance.palette(theme: TerminalTheme(rawValue: themeRaw) ?? .system, colorScheme: colorScheme, skin: SkinStore.shared.skin)
    }

    var body: some View {
        #if os(iOS)
        surface
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    destinationBar
                    keyBar
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
            }
            .onReceive(NotificationCenter.default.publisher(for: .terminalViewControlModifierReset)) { note in
                // SwiftTerm applied Ctrl to a typed key.
                if (note.object as AnyObject?) === coordinator.terminalView {
                    ctrlArmed = false
                }
            }
            .onChange(of: ctrlArmed) { _, armed in
                coordinator.controlModifier = armed
            }
        #else
        VStack(spacing: 0) {
            destinationBar
            surface
        }
        .overlay {
            if shown, hasKeyboardFocus, hitTarget == .grid {
                let outline = RoundedRectangle(cornerRadius: DS.radius(6))
                outline
                    .strokeBorder(Color(palette.background), lineWidth: colorSchemeContrast == .increased ? 5 : 4)
                    .overlay {
                        outline.inset(by: 1)
                            .strokeBorder(Color(palette.foreground), lineWidth: colorSchemeContrast == .increased ? 3 : 2)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            updateKeyboardFocus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            updateKeyboardFocus()
        }
        #endif
    }

    private var destinationBar: some View {
        InputDestinationLabel(destination: inputDestination)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(.regularMaterial)
    }

    #if os(macOS)
    private func updateKeyboardFocus() {
        guard let view = coordinator.terminalView, let window = view.window else {
            hasKeyboardFocus = false
            return
        }
        hasKeyboardFocus = window.isKeyWindow && window.firstResponder === view
    }
    #endif

    #if os(iOS)
    /// Docked under the terminal, so the terminal resizes (through SwiftTerm's normal resize)
    /// when the keyboard comes and goes. Present from the start, so connecting doesn't resize it.
    private var keyBar: some View {
        KeyBar(
            tool: tool,
            approveEnabled: approveEnabled,
            ctrlArmed: $ctrlArmed,
            keyboardVisible: keyboardVisible,
            send: { bytes in
                coordinator.send(bytes)
                onUserInput()
            },
            toggleKeyboard: {
                if keyboardVisible {
                    coordinator.hideKeyboard()
                } else {
                    coordinator.focusTerminal()
                }
            },
            paste: {
                coordinator.pasteFromClipboard()
                onUserInput()
            }
        )
        .disabled(connectionState != .connected)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }
    #endif

    private var hitTarget: TerminalHitTarget {
        TerminalHitTarget.resolve(isFrontmost: shown, isDisconnected: isDisconnected)
    }

    private var surface: some View {
        ZStack {
            terminalGrid
                .skinnedTerminalFrame()
            // "Uploading photo…" over the top of the terminal while a pasted photo is on its way.
            if let photoStatus = coordinator.photoUploads.status {
                VStack {
                    Text(photoStatus)
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if showConnectingOverlay && (connectionState == .connecting || connectionState == .idle) {
                connectingOverlay
            }
            // On the Mac the card is a subview of the grid's host, in front of `TerminalView`.
            // A SwiftUI sibling never wins that hit test. On iOS the grid stops taking touches
            // and this sibling does.
            #if !os(macOS)
            if isDisconnected {
                disconnectedOverlay
                    .zIndex(1)
            }
            #endif
        }
        .overlay(alignment: .top) {
            FileAttachmentStatus(attachments: fileAttachments).padding(.top, 8)
        }
        .onChange(of: folder, initial: true) { _, folder in
            coordinator.linkFolder = folder
            coordinator.linkHostName = hostName
        }
        .onChange(of: connectionState) { _, state in
            if state != .connected { fileAttachments.cancel() }
        }
        #if os(iOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Spacer(minLength: 0)
                FileAttachmentButton(config: config, connected: connectionState == .connected,
                                     attachments: fileAttachments) { path in
                    coordinator.insertAttachment(path)
                }
            }
            .padding(8)
            .background(.regularMaterial)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard connectionState == .connected, shown, !urls.isEmpty else { return false }
            fileAttachments.upload(urls, config: config) { coordinator.insertAttachment($0) }
            return true
        }
        #endif
        .animation(.easeInOut(duration: 0.2), value: coordinator.photoUploads.status)
        .alert(
            "Confirm SSH Host Key",
            isPresented: Binding(
                get: { shown && hostKeyConfirmation != nil },
                set: { if !$0 && shown { hostKeyConfirmation = nil } }
            ),
            presenting: hostKeyConfirmation
        ) { confirmation in
            Button("Trust and Connect") { trust(confirmation) }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text("Compare this fingerprint for \(hostName ?? config.host) with one you verified independently before trusting it.\n\n\(confirmation.fingerprint)")
        }
        .onAppear {
            coordinator.setShown(shown)
            coordinator.onStateChange = { state in
                connectionState = state
                handle?.connectionChanged(to: state)
                if state == .connected {
                    isDisconnected = false
                    connectionError = nil
                    // A session that finished connecting behind another conversation stays quiet.
                    if coordinator.isShown { PlatformSupport.connectedFeedback() }
                }
            }
            connectionState = coordinator.state
            handle?.connectionChanged(to: coordinator.state)
            coordinator.onError = { error in
                connectionError = TerminalConnectionDiagnostics.details(error)
                isDisconnected = true
                let noted = SSHSignInRecord.problem(hostID: config.hostID)
                if case .hostKeyConfirmation(let confirmation) = TerminalConnectFailure.classify(error, signInProblem: noted) {
                    hostKeyConfirmation = confirmation
                    return
                }
                onConnectionFailed(error)
            }
            coordinator.onDisconnected = { exitStatus in
                ending = TerminalEnding(exitStatus: exitStatus)
                isDisconnected = true
                if coordinator.isShown { PlatformSupport.disconnectedFeedback() }
                onEnded(exitStatus)
            }
            coordinator.onUserInput = onUserInput
            coordinator.onScreenChange = { [weak handle] lines in handle?.screenChanged(lines) }
            handle?.coordinator = coordinator
            handle?.reconnectAction = { Task { await reconnect() } }
        }
        .onChange(of: shown) { _, shown in
            coordinator.setShown(shown)
            if shown {
                // Not on first appear: connect already tells tmux the size, and a second
                // window-change makes it repaint.
                coordinator.syncSizeToView()
            } else {
                coordinator.resignFocus()
                handle?.resignFocus()
            }
        }
        .onChange(of: connectionState, initial: true) { _, newState in
            // Re-armed on every transition into `.connecting`/`.idle`, so this also covers
            // `reconnect()` — not just the very first connect from `.task` below.
            connectingOverlayTask?.cancel()
            if newState == .connecting || newState == .idle {
                connectingOverlayTask = Task {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if !Task.isCancelled {
                        showConnectingOverlay = true
                    }
                }
            } else {
                showConnectingOverlay = false
            }
        }
        .task {
            await coordinator.connect()
            #if DEBUG && os(iOS)
            // Screenshots: `-uiDemoCtrlArmed` arms Ctrl, `-uiDemoKeyboard down` keeps the keyboard away.
            if DemoFixtures.isEnabled {
                if ProcessInfo.processInfo.arguments.contains("-uiDemoCtrlArmed") { ctrlArmed = true }
                if DemoFixtures.value(after: "-uiDemoKeyboard") == "down" { return }
            }
            #endif
            guard focusOnConnect else { return }
            // Focus after the view is in a window so the soft keyboard can appear.
            try? await Task.sleep(nanoseconds: 150_000_000)
            // Not from under the ⌘K palette's search field; closing it brings focus back.
            guard appModel?.allowsTerminalAutoFocus ?? true else { return }
            coordinator.focusTerminal()
        }
        .onDisappear {
            connectingOverlayTask?.cancel()
            fileAttachments.cancel()
            coordinator.disconnect()
            // Unless a newer surface already took the handle over.
            if handle?.coordinator === coordinator {
                handle?.connectionChanged(to: .idle)
            }
        }
    }

    /// Drawn on the terminal background (no scrim), in the terminal's own light/dark scheme so
    /// the system text colours stay legible whatever the app's appearance.
    private func onTerminalBackground(_ content: some View) -> some View {
        content
            .padding(DS.spacing.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(palette.background))
            .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }

    private var connectingOverlay: some View {
        onTerminalBackground(
            VStack(spacing: DS.spacing.m) {
                ProgressView()
                Text(connectionState == .idle ? "Preparing…" : "Connecting to \(hostName ?? config.host)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Connecting to \(hostName ?? config.host)")
        .transition(.opacity)
    }

    /// The grid host. Hit testing differs by platform: see `surface`.
    private var terminalGrid: some View {
        #if os(macOS)
        // The card is a subview of this host. Pass-through is the only case that must miss.
        TerminalContainerView(
            coordinator: coordinator,
            palette: palette,
            fontSize: fontSize,
            hitTarget: hitTarget,
            cover: hitTarget == .cover ? AnyView(disconnectedOverlay) : nil,
            tool: tool,
            selectsTextOnDrag: selectsTextOnDrag,
            canDropFiles: connectionState == .connected && hitTarget == .grid,
            onDropFiles: { urls in
                guard connectionState == .connected, hitTarget == .grid else { return false }
                fileAttachments.upload(urls, config: config) { coordinator.insertAttachment($0) }
                return true
            },
            onKeyboardFocusChanged: updateKeyboardFocus
        )
        .padding(Self.inset)
        .background(Color(palette.background))
        .allowsHitTesting(hitTarget != .passThrough)
        .ignoresSafeArea(.container, edges: .bottom)
        #else
        // The card is the sibling above. The grid has to miss or it keeps the click.
        TerminalContainerView(
            coordinator: coordinator,
            palette: palette,
            fontSize: fontSize,
            hitTarget: hitTarget,
            showsGrid: showsTerminalGrid
        )
        .padding(Self.inset)
        .background(Color(palette.background))
        .allowsHitTesting(hitTarget == .grid)
        #endif
    }

    /// The card after the session ended. A lost connection says so. A clean exit is either the
    /// tool quitting or a tmux detach (which leaves it running), and the app can't tell which,
    /// so it says both; Resume reattaches a running one and resumes one that quit.
    private var endedCard: (symbol: String, title: String, message: String, action: String) {
        let host = hostName ?? config.host
        let what = tool.map(RowText.toolName) ?? "The session"
        if let connectionError {
            return ("exclamationmark.triangle", "Couldn't open a terminal on \(host)", connectionError, "Try Again")
        }
        switch ending {
        case .connectionLost:
            return ("wifi.slash", "Disconnected", disconnectedMessage, "Reconnect")
        case .finished:
            return ("stop.circle", tool == nil ? "Session closed" : "Conversation closed",
                    "\(what) quit on \(host), or this view was detached from it.",
                    tool == nil ? "Reconnect" : "Resume")
        case .stopped:
            return ("stop.circle", tool == nil ? "Session ended" : "Conversation ended",
                    "\(what) stopped on \(host).", tool == nil ? "Reconnect" : "Resume")
        }
    }

    private var disconnectedOverlay: some View {
        let card = endedCard
        return onTerminalBackground(
            VStack(spacing: DS.spacing.m) {
                VStack(spacing: DS.spacing.m) {
                    Image(systemName: card.symbol)
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(card.title)
                        .font(.title3.weight(.semibold))
                    Text(card.message)
                        .textSelection(.enabled)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(onDetach == nil
                    ? "\(card.title). \(card.action)."
                    : "\(card.title). \(card.action) or detach.")
                HStack(spacing: DS.spacing.m) {
                    Button(card.action) {
                        Task { await reconnect() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DS.accent)
                    .accessibilityLabel(card.action)
                    if let onDetach {
                        Button("Detach", action: onDetach)
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Detach")
                    }
                }
                .padding(.top, DS.spacing.xs)
            }
        )
    }

    private func reconnect() async {
        isDisconnected = false
        connectionError = nil
        await coordinator.reconnect()
    }

    private func trust(_ confirmation: TOFUHostKeyStore.Confirmation) {
        do {
            try TOFUHostKeyStore().confirm(confirmation)
            Task { await reconnect() }
        } catch {
            connectionError = error.localizedDescription
        }
    }
}

/// The host and project bound to the surface or composer that sends input.
struct InputDestinationLabel: View {
    let destination: String

    var body: some View {
        Text(destination)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Input destination: \(destination)")
            #if os(macOS)
            .help(destination)
            #endif
    }
}
