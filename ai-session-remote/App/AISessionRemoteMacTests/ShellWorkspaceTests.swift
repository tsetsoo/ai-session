import AISessionCore
import XCTest
@testable import AI_Session_Remote

@MainActor
final class ShellWorkspaceTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "shell-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testScopedHubDisablesTodayNavigation() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScopedFocusHub.self]
        let client = TodoHubClient(baseURL: try XCTUnwrap(URL(string: "https://hub.invalid")), token: nil,
                                   session: URLSession(configuration: config))
        let store = TodoHubStore(cache: TodoHubStore.scratchCache(), makeClient: { client })
        let model = AppModel(store: store, demo: false)

        await store.loadFocus()
        XCTAssertTrue(store.todayAccessDenied)
        XCTAssertNil(store.focusPlan)
        model.openToday()
        XCTAssertEqual(model.appMode, .sessions)
    }

    func testTodayKeepsItsConversationAndPreservesTheSessionsSelection() {
        let model = AppModel(store: TodoHubStore(cache: TodoHubStore.scratchCache()), demo: false)
        model.sidebarSelection = .review
        model.selectedTodoID = "review-todo"
        model.selectedConversationID = "review-conversation"

        model.openToday()
        model.selectedTodoID = "focus-todo"
        model.selectedConversationID = "focus-conversation"
        XCTAssertTrue(model.showsTodayConversation)
        XCTAssertEqual(model.conversationKey(forTodo: "review-todo"), "review-conversation")
        model.todayItem = .todaysTodos
        XCTAssertTrue(model.showsTodayConversation)
        XCTAssertEqual(model.selectedTodoID, "focus-todo")

        model.todayItem = .reminders
        XCTAssertFalse(model.showsTodayConversation)
        model.appMode = .sessions
        XCTAssertEqual(model.sidebarSelection, .review)
        XCTAssertEqual(model.selectedTodoID, "review-todo")
        XCTAssertEqual(model.selectedConversationID, "review-conversation")

        model.openToday()
        XCTAssertTrue(model.showsTodayConversation)
        XCTAssertEqual(model.selectedTodoID, "focus-todo")
        XCTAssertEqual(model.selectedConversationID, "focus-conversation")

        model.clearConversationSelection(forTodo: "focus-todo")
        XCTAssertFalse(model.showsTodayConversation)
        model.appMode = .sessions
        XCTAssertEqual(model.selectedTodoID, "review-todo")
    }

    func testPopOutSelectionDoesNotReplaceEitherWorkspaceConversation() {
        let model = AppModel(store: TodoHubStore(cache: TodoHubStore.scratchCache()), demo: false)
        model.selectedTodoID = "review-todo"
        model.selectedConversationID = "review-conversation"
        model.openToday()
        model.selectedTodoID = "focus-todo"
        model.selectedConversationID = "focus-conversation"

        model.poppedOut.insert("window-todo")
        model.selectConversation("window-conversation", forTodo: "window-todo")
        XCTAssertEqual(model.conversationKey(forTodo: "window-todo"), "window-conversation")
        XCTAssertEqual(model.selectedConversationID, "focus-conversation")
        model.appMode = .sessions
        XCTAssertEqual(model.selectedConversationID, "review-conversation")

        model.closeConversationWindow(forTodo: "window-todo")
        XCTAssertNil(model.conversationKey(forTodo: "window-todo"))
    }

    func testComputerPageSelectionTracksTheDetailWhenSwitchingToAShellAndBack() {
        let shellID = UUID()
        for page in [ComputerPage.otherSessions, .onThisComputer] {
            let pageDestination = ShellDestination.resolve(sidebar: .computer("mac"), page: page,
                                                           shellID: nil, todoID: "previous-todo")
            XCTAssertEqual(pageDestination, .computerPage(page))
            XCTAssertEqual(pageDestination.listTag, page.tag)

            let shellDestination = ShellDestination.resolve(sidebar: .computer("mac"), page: page,
                                                            shellID: shellID, todoID: "previous-todo")
            XCTAssertEqual(shellDestination, .shell(shellID))
            XCTAssertEqual(shellDestination.listTag, ComputerPage.shell.tag)
            XCTAssertNotEqual(shellDestination.listTag, pageDestination.listTag)
            XCTAssertFalse(shellDestination.showsConversation)

            // Back retains the page underneath; selecting that page after the shell now also
            // changes the list selection, so the binding delivers the navigation event.
            let returned = ShellDestination.resolve(sidebar: .computer("mac"), page: page,
                                                    shellID: nil, todoID: "previous-todo")
            XCTAssertEqual(returned, pageDestination)
        }
    }

    func testPopOutOnlyTargetsTheVisibleConversation() {
        var opened: [String] = []
        let open: (String) -> Void = { opened.append($0) }
        let conversation = ShellDestination.resolve(sidebar: .project("project"), page: nil,
                                                      shellID: nil, todoID: "visible-todo")
        let action = conversation.popOutAction(open)
        XCTAssertNotNil(action)
        action?()
        XCTAssertEqual(opened, ["visible-todo"])

        for destination in [
            ShellDestination.resolve(sidebar: .project("project"), page: nil,
                                     shellID: UUID(), todoID: "hidden-todo"),
            .resolve(sidebar: .computer("mac"), page: .otherSessions,
                     shellID: nil, todoID: "hidden-todo"),
            .resolve(sidebar: .review, page: nil, shellID: nil, todoID: nil),
        ] {
            XCTAssertNil(destination.popOutAction(open))
        }
        XCTAssertEqual(opened, ["visible-todo"])
    }

    func testReturningToCompactShellScreenKeepsItsCurrentSelection() throws {
        let workspace = ShellWorkspace(defaults: try isolatedDefaults())
        let host = UUID()
        let first = workspace.create(hostID: host, computerName: "Mac")
        let second = workspace.create(hostID: host, computerName: "Mac")
        workspace.rememberSelection(first.id, for: host)
        XCTAssertEqual(workspace.selection(for: host, current: second.id), second.id)
    }

    func testReopeningCompactShellScreenRestoresEachHostsChoiceAndHandlesRemoval() throws {
        let defaults = try isolatedDefaults()
        let workspace = ShellWorkspace(defaults: defaults)
        let host = UUID(), otherHost = UUID()
        let first = workspace.create(hostID: host, computerName: "Mac")
        let second = workspace.create(hostID: host, computerName: "Mac")
        let other = workspace.create(hostID: otherHost, computerName: "Other Mac")
        workspace.rememberSelection(second.id, for: host)
        workspace.rememberSelection(other.id, for: host)
        let restored = ShellWorkspace(defaults: defaults)
        XCTAssertEqual(restored.selection(for: host), second.id)
        XCTAssertEqual(restored.selection(for: otherHost), other.id)
        XCTAssertEqual(restored.selection(for: host, current: other.id), second.id)
        restored.forget(second)
        XCTAssertEqual(restored.selection(for: host, current: second.id), first.id)
        XCTAssertEqual(ShellWorkspace(defaults: defaults).selection(for: host), first.id)
        restored.forget(first)
        XCTAssertNil(restored.selection(for: host))
        XCTAssertEqual(restored.selection(for: otherHost), other.id)
    }

    func testShellsKeepSeparateHostsAndRestoreTheSameTmuxTargets() throws {
        let suite = "shell-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = ShellWorkspace(defaults: defaults)
        let firstHost = UUID(), secondHost = UUID()
        let first = workspace.create(hostID: firstHost, computerName: "First Mac")
        let second = workspace.create(hostID: firstHost, computerName: "First Mac")
        let other = workspace.create(hostID: secondHost, computerName: "Second Mac")
        XCTAssertEqual([first.title, second.title, other.title], ["Shell 1", "Shell 2", "Shell 1"])
        XCTAssertEqual(Set(workspace.shells.map(\.tmuxName)).count, 3)
        workspace.selectedID = first.id
        workspace.selectedID = nil // Visiting a todo only detaches the client.
        let restored = ShellWorkspace(defaults: defaults)
        XCTAssertEqual(restored.shells, workspace.shells)
        XCTAssertNil(restored.selectedID)
        workspace.selectedID = second.id
        workspace.forget(first)
        XCTAssertEqual(workspace.selectedID, second.id)
        workspace.forget(second)
        XCTAssertNil(workspace.selectedID)
        XCTAssertEqual(ShellWorkspace(defaults: defaults).shells, [other])
    }
}


private final class ScopedFocusHub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: 403, httpVersion: nil, headerFields: nil
        ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
