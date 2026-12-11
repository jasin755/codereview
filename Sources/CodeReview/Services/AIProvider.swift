import Foundation

/// Which CLI answers the AI chat: Claude Code or GitHub Copilot CLI.
enum AIProvider: String, CaseIterable, Identifiable {
    case claude, copilot

    static let defaultsKey = "aiProvider"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .copilot: "GitHub Copilot"
        }
    }

    static var current: AIProvider {
        AIProvider(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .claude
    }

    /// Model passed to the CLI (`--model`) for the chat and the grouping call.
    var model: String {
        let stored = UserDefaults.standard.string(forKey: modelKey) ?? ""
        return stored.isEmpty ? defaultModel : stored
    }

    var modelKey: String {
        switch self {
        case .claude: ClaudeAgent.defaultsModelKey
        case .copilot: CopilotAgent.defaultsModelKey
        }
    }

    var defaultModel: String {
        switch self {
        case .claude: "claude-opus-5-5"
        case .copilot: CopilotAgent.defaultModel
        }
    }

    /// Whether the chat can run: Claude needs its token, Copilot only the CLI (login or an optional token).
    var isConfigured: Bool {
        switch self {
        case .claude: Secrets.claudeToken != nil
        case .copilot: !Secrets.disabled && CopilotAgent.copilotPath() != nil
        }
    }

    var missingMessage: String {
        switch self {
        case .claude:
            "Chybí Claude token. Vygeneruj ho v terminálu příkazem `claude setup-token` a vlož ho v Nastavení (⌘,)."
        case .copilot:
            "Copilot CLI nebylo nalezeno. Nainstaluj ho (`brew install copilot-cli`), přihlas se příkazem `copilot login` nebo nastav cestu v Nastavení (⌘,)."
        }
    }
}
