import AISessionCore
import SwiftData
import SwiftUI

/// 5-hour, weekly and monthly limits for this chat's tool, read on the
/// computer the chat runs on. A window that login does not have is absent,
/// and a computer without the script shows nothing. A failed read with no
/// earlier numbers says the limits are unavailable. On the right, what this todo's
/// conversations used (`usage`, from the hub), when there is a reading.
struct UsageLimitsBar: View {
    let computer: Computer
    let tool: String
    let sessionId: String?
    /// Off for a conversation that is mounted but not the one on screen. Included in `taskID`,
    /// so turning it off cancels an in-flight loop and turning it on starts a load.
    let polls: Bool
    let usage: UsageSummary?

    init(computer: Computer, tool: String, sessionId: String?, polls: Bool = true, usage: UsageSummary? = nil) {
        self.computer = computer
        self.tool = tool
        self.sessionId = sessionId
        self.polls = polls
        self.usage = usage
    }

    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]
    @State private var limits: UsageLimits?
    @State private var unavailable = false
    @State private var checkedAt = Date()

    var body: some View {
        VStack(spacing: 0) {
            if shows {
                strip {
                    if !visibleWindows.isEmpty {
                        chips(visibleWindows)
                        if unavailable || (tool == "codex" && limits?.source != "account") {
                            Label("Last known", systemImage: "clock")
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(readingHelp)
                                .help(readingHelp)
                        }
                    } else if unavailable {
                        Text("Limits unavailable")
                            .foregroundStyle(.secondary)
                            .help("Couldn't read this tool's usage limits on \(computer.name).")
                    }
                } trailing: {
                    if let usage = shownUsage {
                        TodoUsageChip(usage: usage)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: shows ? nil : 0)
        .task(id: taskID) {
            guard polls else { return }
            await poll()
        }
    }

    private var shownUsage: UsageSummary? {
        guard let usage, !usage.isEmpty else { return nil }
        return usage
    }

    private var readingHelp: String {
        var details = ""
        if unavailable {
            details = "The latest refresh failed."
        } else if tool == "codex" {
            switch limits?.source {
            case "account": details = "Live Codex account quota."
            case "account_cache": details = "Last successful Codex account reading."
            default: details = "Last known quota from Codex conversation logs."
            }
        }
        if let date = limits?.measuredAt {
            let time = date.formatted(date: .abbreviated, time: .shortened)
            if !details.isEmpty { details += " " }
            details += "Read at " + time + "."
        }
        return details
    }

    private var visibleWindows: [UsageLimitWindow] {
        guard let limits else { return [] }
        if tool == "codex", unavailable, let measuredAt = limits.measuredAt,
           checkedAt.timeIntervalSince(measuredAt) >= 3600 {
            return []
        }
        return limits.activeWindows(at: checkedAt)
    }

    private var shows: Bool {
        !visibleWindows.isEmpty || unavailable || shownUsage != nil
    }

    /// Reloads when the chat's computer, tool, saved host, or polling gate changes.
    private var taskID: String {
        let ready = HostLookup.host(for: computer, in: hosts) != nil
        return "\(computer.id)|\(tool)|\(sessionId ?? "")|\(ready)|\(polls)"
    }

    private func chips(_ windows: [UsageLimitWindow]) -> some View {
        ForEach(windows) { window in
            let help = [window.accessibilityText, readingHelp].filter { !$0.isEmpty }.joined(separator: ". ")
            Text("\(window.title) \(window.percentText)")
                .foregroundStyle(window.isElevated ? DS.accent : Color.secondary)
                .fontWeight(window.isHigh ? .semibold : .regular)
                .help(help)
                .accessibilityLabel(help)
        }
    }

    private func strip(@ViewBuilder _ content: () -> some View,
                       @ViewBuilder trailing: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.spacing.m) {
                content()
                Spacer(minLength: 0)
                trailing()
            }
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, DS.spacing.l)
            .padding(.vertical, DS.spacing.xs)
            Divider()
        }
        .background(.background)
        .accessibilityElement(children: .contain)
    }

    private func poll() async {
        #if DEBUG
        if DemoFixtures.isEnabled { return }
        #endif
        // A host saved later changes `taskID` and starts a new poll.
        guard HostLookup.host(for: computer, in: hosts) != nil else { return }
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: .seconds(60))
        }
    }

    private func load() async {
        guard HostLookup.host(for: computer, in: hosts) != nil else { return }
        do {
            let config = try HostLookup.config(for: computer, in: hosts)
            let next = try await RemoteLimits.fetch(config: config, tool: tool, sessionId: sessionId)
            guard !Task.isCancelled else { return }
            checkedAt = Date()
            limits = next
            unavailable = false
        } catch {
            // Keep the last reading. A dropped SSH call should not blank the strip.
            guard !Task.isCancelled else { return }
            checkedAt = Date()
            unavailable = true
        }
    }
}
