import AISessionCore
import SwiftUI

/// Agent rows (tool + model + remove) and Add Agent: Research Now and the Start step of a todo.
struct AgentRowsEditor: View {
    @Binding var rows: [ResearchAgentRow]
    let offered: [String]
    var showsEffort = false

    var body: some View {
        ForEach($rows) { $row in
            VStack(alignment: .leading) {
                HStack {
                    Picker("Agent", selection: $row.tool) {
                        ForEach(offered, id: \.self) { Text(ResearchAgents.toolName($0)).tag($0) }
                        if !offered.contains(row.tool) {
                            Text("\(ResearchAgents.toolName(row.tool)) (not installed)").tag(row.tool)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    ConversationModelField(tool: row.tool, model: $row.model)
                    Button {
                        rows.removeAll { $0.id == row.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!ResearchAgents.canRemove(rows))
                    .help("Remove this agent")
                }
                .onChange(of: row.tool) {
                    row.model = ""
                    row.effort = ""
                }
                if showsEffort {
                    ConversationEffortPicker(tool: row.tool, effort: $row.effort)
                }
            }
        }
        Button("Add Agent", systemImage: "plus") {
            rows.append(StartAgents.addedRow(to: rows, offered: offered))
        }
        .disabled(!ResearchAgents.canAdd(rows) || offered.isEmpty)
    }
}

/// Model IDs can vary by host and account. Offer models already used with this tool,
/// and allow any valid ID from the host's CLI.
struct ConversationModelField: View {
    let tool: String
    @Binding var model: String
    @Environment(AppModel.self) private var appModel

    private var suggestions: [String] {
        let aliases = tool == "claude" ? ["haiku", "sonnet", "opus"] : []
        let previous = appModel.store.conversations.values.compactMap { conversation in
            conversation.tool == tool ? conversation.model : nil
        }
        return Set(aliases + previous).sorted()
    }

    var body: some View {
        HStack {
            TextField("Model", text: $model,
                      prompt: Text(tool == "cursor" ? "Default model or variant" : "Default model"))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .foregroundStyle(ResearchAgents.isValidModel(model) ? Color.primary : DS.warning)
            let models = suggestions
            if !models.isEmpty || !model.isEmpty {
                Menu {
                    Button("Default") { model = "" }
                    ForEach(models, id: \.self) { candidate in
                        Button(candidate) { model = candidate }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
                .fixedSize()
                .accessibilityLabel("Choose Model")
            }
        }
    }
}

/// Effort tiers are model-dependent. Cursor exposes them through its model variants.
struct ConversationEffortPicker: View {
    let tool: String
    @Binding var effort: String

    private var choices: [String] {
        switch tool {
        case "codex": ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        case "claude", "antigravity": ["low", "medium", "high", "xhigh", "max"]
        default: []
        }
    }

    var body: some View {
        if !choices.isEmpty {
            Picker("Effort", selection: $effort) {
                Text("Default").tag("")
                ForEach(choices, id: \.self) { Text($0).tag($0) }
                if !effort.isEmpty, !choices.contains(effort) { Text(effort).tag(effort) }
            }
        }
    }
}
