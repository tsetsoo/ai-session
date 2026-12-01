import AISessionCore
import SwiftUI

/// Shared agent editor for Research Now and the Start step of a todo.
struct AgentRowsEditor: View {
    @Binding var rows: [ResearchAgentRow]
    let offered: [String]
    let computerId: String?
    var showsEffort = false

    var body: some View {
        ForEach($rows) { $row in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Picker("Agent", selection: $row.tool) {
                        ForEach(offered, id: \.self) { Text(ResearchAgents.toolName($0)).tag($0) }
                        if !offered.contains(row.tool) {
                            Text("\(ResearchAgents.toolName(row.tool)) (not installed)").tag(row.tool)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 8)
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
                ConversationModelField(tool: row.tool, computerId: computerId, model: $row.model)
                    .id(row.tool)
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
    let computerId: String?
    @Binding var model: String
    @Environment(AppModel.self) private var appModel

    private var aliases: [String] {
        tool == "claude" ? ["haiku", "sonnet", "opus"] : []
    }

    private var previouslyUsedModels: [String] {
        let previous = appModel.store.conversations.values.compactMap { conversation -> String? in
            guard conversation.tool == tool, conversation.computer.id == computerId,
                  let model = conversation.model, !model.isEmpty, !aliases.contains(model),
                  ResearchAgents.isValidModel(model) else { return nil }
            return model
        }
        return Set(previous).sorted()
    }

    private var toolName: String { ResearchAgents.toolName(tool) }

    @State private var editingCustomModel = false
    @FocusState private var customModelFocused: Bool

    private enum Selection: Hashable {
        case hostDefault
        case suggested(String)
        case custom
    }

    var body: some View {
        let previous = previouslyUsedModels
        let models = aliases + previous
        let selection = Binding<Selection>(
            get: {
                if editingCustomModel { return .custom }
                if model.isEmpty { return .hostDefault }
                return models.contains(model) ? .suggested(model) : .custom
            },
            set: { choice in
                editingCustomModel = choice == .custom
                switch choice {
                case .hostDefault: model = ""
                case .suggested(let candidate): model = candidate
                case .custom: break
                }
            }
        )

        Picker(tool == "cursor" ? "Cursor Model or Variant" : "\(toolName) Model", selection: selection) {
            Text("Host default").tag(Selection.hostDefault)
            if !aliases.isEmpty {
                Section("Claude Models") {
                    ForEach(aliases, id: \.self) { alias in
                        Text(alias.capitalized).tag(Selection.suggested(alias))
                    }
                }
            }
            if !previous.isEmpty {
                Section("Used on This Computer") {
                    ForEach(previous, id: \.self) { candidate in
                        Text(candidate).tag(Selection.suggested(candidate))
                    }
                }
            }
            Text("Custom…").tag(Selection.custom)
        }
        .pickerStyle(.menu)

        if selection.wrappedValue == .custom {
            TextField(
                tool == "cursor" ? "Custom model or variant ID" : "Custom \(toolName) model ID",
                text: $model,
                prompt: Text(tool == "cursor" ? "Enter a model or variant ID" : "Enter a model ID")
            )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .focused($customModelFocused)
                .onAppear {
                    if editingCustomModel { customModelFocused = true }
                }

            if !ResearchAgents.isValidModel(model) {
                Text(tool == "cursor" ? "Enter a valid model or variant ID." : "Enter a valid model ID.")
                    .font(.caption)
                    .foregroundStyle(DS.warning)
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
            Picker(tool == "codex" ? "Reasoning Effort" : "Effort", selection: $effort) {
                Text("Host default").tag("")
                ForEach(choices, id: \.self) { choice in
                    Text(choice == "xhigh" ? "Extra High" : choice.capitalized).tag(choice)
                }
                if !effort.isEmpty, !choices.contains(effort) { Text(effort).tag(effort) }
            }
            .pickerStyle(.menu)
        }
    }
}
