import AISessionCore
import SwiftUI

enum NeedsYouPresentation {
    static let symbol = "hand.raised.fill"
    static let title = ConversationDisplayStatus.needsYou.label
    static var color: Color { DS.attention }
}

/// Conversation status as a pill (indicator + label) or a bare dot for dense rows.
struct StatusBadge: View {
    enum Style { case pill, dot }

    private let status: ConversationDisplayStatus
    private let style: Style
    /// Replaces the label when set: "Session limit · resets 00:40" for a paused conversation.
    private let detail: String?

    init(_ status: ConversationDisplayStatus, style: Style = .pill, detail: String? = nil) {
        self.status = status
        self.style = style
        self.detail = detail
    }

    var body: some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(detail.map { "\(status.label), \($0)" } ?? status.label)
    }

    @ViewBuilder private var content: some View {
        switch (status, style) {
        case (.needsYou, .pill):
            HStack(spacing: DS.spacing.xs) {
                Image(systemName: NeedsYouPresentation.symbol)
                Text(NeedsYouPresentation.title)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(NeedsYouPresentation.color)
            .fixedSize(horizontal: true, vertical: false)
        case (.needsYou, .dot):
            Image(systemName: NeedsYouPresentation.symbol)
                .font(.caption)
                .foregroundStyle(NeedsYouPresentation.color)
        case (.working, .pill):
            HStack(spacing: DS.spacing.xs + 2) {
                WorkingDots()
                label
            }
        case (.working, .dot):
            WorkingDots()
        case (.idle, .pill), (.ready, .pill):
            HStack(spacing: DS.spacing.xs + 2) {
                idleDot
                label
            }
        case (.idle, .dot), (.ready, .dot):
            idleDot
        case (.closed, .pill):
            Text(status.label)
                .font(.caption)
                .foregroundStyle(.tertiary)
        case (.closed, .dot):
            Color.clear.frame(width: 1, height: 1)
        case (.paused, .pill):
            HStack(spacing: DS.spacing.xs + 2) {
                pauseGlyph
                Text(detail ?? status.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case (.paused, .dot):
            pauseGlyph
        }
    }

    private var label: some View {
        Text(status.label)
            .font(.caption)
            .foregroundStyle(status == .working ? .primary : .secondary)
    }

    private var pauseGlyph: some View {
        Image(systemName: "pause.fill")
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 8, height: 8)
    }

    private var idleDot: some View {
        Circle()
            .strokeBorder(Color.secondary, lineWidth: 1.5)
            .frame(width: 8, height: 8)
    }
}

/// Three dots pulsing in sequence; static when Reduce Motion is on.
private struct WorkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.primary)
                    .frame(width: 5, height: 5)
                    .opacity(reduceMotion || pulsing ? 1 : 0.3)
                    .animation(
                        reduceMotion ? nil : .easeInOut(duration: 0.6).repeatForever(autoreverses: true).delay(Double(index) * 0.2),
                        value: pulsing
                    )
            }
        }
        .onAppear { pulsing = true }
    }
}
