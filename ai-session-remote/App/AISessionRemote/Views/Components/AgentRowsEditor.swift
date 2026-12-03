import AISessionCore
import SwiftUI

/// Shared agent editor for Research Now and the Start step of a todo.
struct AgentRowsEditor: View {
    @Binding var rows: [ResearchAgentRow]
    let offered: [String]
    let computerId: String?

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
                ConversationLaunchOptions(
                    tool: row.tool, computerId: computerId, model: $row.model,
                    effort: $row.effort
                )
            }
        }
        Button("Add Agent", systemImage: "plus") {
            rows.append(StartAgents.addedRow(to: rows, offered: offered))
        }
        .disabled(!ResearchAgents.canAdd(rows) || offered.isEmpty)
    }
}

/// Shared launch settings for forms and per-agent rows.
struct ConversationLaunchOptions: View {
    let tool: String
    let computerId: String?
    @Binding var model: String
    @Binding var effort: String

    var body: some View {
        ConversationModelField(tool: tool, computerId: computerId, model: $model, effort: $effort)
            .id(tool)
        ConversationEffortPicker(tool: tool, model: model, effort: $effort)
    }
}

/// Built-in choices use provider display names and the IDs accepted by their CLIs.
private enum ConversationModelCatalog {
    struct Model: Identifiable {
        let id: String
        let name: String

        init(_ id: String, _ name: String) {
            self.id = id
            self.name = name
        }
    }

    static let codex = [
        Model("gpt-6.2-sol", "GPT-6.2 Sol"),
        Model("gpt-6.2-astra", "GPT-6.2 Astra"),
        Model("gpt-6.1-terra", "GPT-6.1 Terra"),
        Model("gpt-6.1-sol", "GPT-6.1 Sol"),
        Model("gpt-6-astra", "GPT-6 Astra"),
        Model("gpt-6-sol", "GPT-6 Sol"),
        Model("gpt-6-luna", "GPT-6 Luna"),
        Model("gpt-5.6-sol", "GPT-5.6 Sol"),
        Model("gpt-5.6-terra", "GPT-5.6 Terra"),
        Model("gpt-5.6-luna", "GPT-5.6 Luna")
    ]

    static func models(for tool: String) -> [Model] {
        switch tool {
        case "codex": codex
        case "claude": [
            Model("sonnet", "Claude Sonnet (Latest)"),
            Model("opus", "Claude Opus (Latest)"),
            Model("haiku", "Claude Haiku (Latest)"),
            Model("claude-sonnet-5-5", "Claude Sonnet 5.5"),
            Model("claude-opus-5-5", "Claude Opus 5.5"),
            Model("claude-haiku-5-5", "Claude Haiku 5.5")
        ]
        case "cursor": [
            Model("auto", "Auto"),
            Model("composer-2.5", "Composer 2.5"),
            Model("grok-4.7", "Grok 4.7"),
            Model("grok-4.6", "Grok 4.6"),
            Model("claude-opus-5-5", "Claude Opus 5.5"),
            Model("claude-opus-5-5-fast", "Claude Opus 5.5 (Fast)")
        ]
        case "antigravity": [Model("gemini-4-hydrogen", "Gemini 4 Hydrogen")]
        default: []
        }
    }

    static func efforts(for tool: String, model: String) -> [String] {
        let model = model.trimmingCharacters(in: .whitespaces)
        switch tool {
        case "codex" where codex.contains(where: { $0.id == model }):
            let standard = ["low", "medium", "high", "xhigh", "max"]
            return model == "gpt-6-luna" ? standard : standard + ["ultra"]
        case "codex": return ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        case "antigravity" where model == "gemini-4-hydrogen":
            return ["low", "medium", "high", "xhigh"]
        case "claude", "antigravity": return ["low", "medium", "high", "xhigh", "max"]
        default: return []
        }
    }

    static func effortName(_ id: String) -> String {
        switch id {
        case "xhigh": "Extra High"
        case "max": "Max"
        default: id.capitalized
        }
    }
}

/// Model IDs can vary by host and account. Offer models already used with this tool,
/// and allow any valid ID from the host's CLI.
private struct ConversationModelField: View {
    let tool: String
    let computerId: String?
    @Binding var model: String
    @Binding var effort: String
    @Environment(AppModel.self) private var appModel

    private func previouslyUsedModels(excluding catalogIDs: Set<String>) -> [String] {
        let previous = appModel.store.conversations.values.compactMap { conversation -> String? in
            guard conversation.tool == tool, conversation.computer.id == computerId,
                  let model = conversation.model, !model.isEmpty, !catalogIDs.contains(model),
                  ResearchAgents.isValidModel(model) else { return nil }
            return model
        }
        return Set(previous).sorted()
    }

    private func selectModel(_ id: String) {
        model = id
        if !effort.isEmpty, !ConversationModelCatalog.efforts(for: tool, model: id).contains(effort) {
            effort = ""
        }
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
        let catalog = ConversationModelCatalog.models(for: tool)
        let catalogIDs = Set(catalog.map(\.id))
        let previous = previouslyUsedModels(excluding: catalogIDs)
        let selection = Binding<Selection>(
            get: {
                if editingCustomModel { return .custom }
                if model.isEmpty { return .hostDefault }
                return catalogIDs.contains(model) || previous.contains(model) ? .suggested(model) : .custom
            },
            set: { choice in
                editingCustomModel = choice == .custom
                switch choice {
                case .hostDefault: selectModel("")
                case .suggested(let candidate): selectModel(candidate)
                case .custom: break
                }
            }
        )

        Picker(tool == "cursor" ? "Cursor Model or Variant" : "\(toolName) Model", selection: selection) {
            Text("Host default").tag(Selection.hostDefault)
            ForEach(catalog) { option in
                Text(option.name).tag(Selection.suggested(option.id))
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
                text: Binding(get: { model }, set: { value in
                    let id = value.trimmingCharacters(in: .whitespaces)
                    if catalogIDs.contains(id) {
                        selectModel(value)
                    } else {
                        model = value
                    }
                }),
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
private struct ConversationEffortPicker: View {
    let tool: String
    let model: String
    @Binding var effort: String

    var body: some View {
        let choices = ConversationModelCatalog.efforts(for: tool, model: model)
        if !choices.isEmpty {
            Picker(tool == "codex" ? "Reasoning Effort" : "Effort", selection: $effort) {
                Text("Host default").tag("")
                ForEach(choices, id: \.self) { choice in
                    Text(ConversationModelCatalog.effortName(choice)).tag(choice)
                }
                if !effort.isEmpty, !choices.contains(effort) {
                    Text(ConversationModelCatalog.effortName(effort)).tag(effort)
                }
            }
            .pickerStyle(.menu)
        }
    }
}
