import SwiftUI

struct SettingsView: View {
    @State private var githubToken = Keychain.get(Secrets.githubAccount) ?? ""
    @State private var claudeToken = Keychain.get(Secrets.claudeAccount) ?? ""
    @AppStorage(ClaudeAgent.defaultsModelKey) private var model = "claude-opus-5-5"
    @AppStorage(ClaudeAgent.defaultsPathKey) private var claudePath = ""
    @AppStorage(AIProvider.defaultsKey) private var provider = AIProvider.claude.rawValue
    @State private var copilotToken = Keychain.get(Secrets.copilotAccount) ?? ""
    @AppStorage(CopilotAgent.defaultsModelKey) private var copilotModel = CopilotAgent.defaultModel
    @AppStorage(CopilotAgent.defaultsPathKey) private var copilotPath = ""
    @AppStorage(CopilotAgent.defaultsProxyKey) private var copilotProxy = ""
    @State private var copilotStatus = ""
    @State private var githubStatus = ""
    @State private var claudeStatus = ""

    var body: some View {
        Form {
            Section("GitHub") {
                SecureField("Personal access token", text: $githubToken)
                Text("Použij **classic** PAT (ghp_…) se scope **repo** – fine-grained tokeny musí schvalovat admin organizace, classic ne. Pro SAML SSO ho autorizuj sám: Settings → Developer settings → Tokens (classic) → Configure SSO → Authorize. Když pole necháš prázdné, použije se `gh auth token` (gh auth login --web). Uloženo v Klíčence.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Uložit a ověřit") {
                        Keychain.set(Secrets.githubAccount, githubToken.trimmingCharacters(in: .whitespacesAndNewlines))
                        Task {
                            guard let t = await Secrets.githubToken() else { githubStatus = "Žádný token"; return }
                            do { githubStatus = "✓ přihlášen jako \(try await GitHubAPI(token: t).currentUser())" }
                            catch { githubStatus = "✗ \(error.localizedDescription)" }
                        }
                    }
                    Text(githubStatus).font(.caption)
                }
            }
            Section("AI asistent") {
                Picker("Poskytovatel", selection: $provider) {
                    ForEach(AIProvider.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                Text("Určuje, kdo odpovídá v chatu i třídí nálezy. Konverzaci může dál vést jen ten, kdo ji začal – po přepnutí začne nová.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Claude") {
                SecureField("OAuth token z `claude setup-token`", text: $claudeToken)
                TextField("Model", text: $model)
                TextField("Cesta ke claude CLI (prázdné = automaticky)", text: $claudePath)
                Text("Token vygeneruješ v Terminálu příkazem `claude setup-token` (vyžaduje předplatné Claude). Aplikace spouští Claude Code CLI v režimu `-p` s tímto tokenem; kontext konverzace drží přes `--resume`.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Uložit") {
                        Keychain.set(Secrets.claudeAccount, claudeToken.trimmingCharacters(in: .whitespacesAndNewlines))
                        claudeStatus = ClaudeAgent.claudePath().map { "✓ uloženo · CLI: \($0)" } ?? "✗ Claude CLI nenalezeno"
                    }
                    Text(claudeStatus).font(.caption)
                }
            }
            Section("GitHub Copilot") {
                HStack {
                    TextField("Model", text: $copilotModel, prompt: Text(CopilotAgent.defaultModel))
                    Menu("Vybrat") {
                        ForEach(CopilotAgent.suggestedModels, id: \.self) { m in
                            Button(m) { copilotModel = m }
                        }
                    }
                    .fixedSize()
                }
                TextField("Cesta ke copilot CLI (prázdné = automaticky)", text: $copilotPath)
                TextField("Proxy (prázdné = převzít z proměnných shellu)", text: $copilotProxy, prompt: Text("http://127.0.0.1:9090"))
                SecureField("Token (volitelné, jinak přihlášení z `copilot login`)", text: $copilotToken)
                Text("Model `auto` nechá výběr na Copilotu; jiné ID zadej ručně (seznam v `/model` v interaktivním `copilot`). Token musí být fine-grained PAT s oprávněním *Copilot Requests* (classic `ghp_` Copilot CLI nepřijme). Aplikace spouští `copilot -p` jen s čtecími git příkazy, kontext konverzace drží přes `--session-id`.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Uložit") {
                        Keychain.set(Secrets.copilotAccount, copilotToken.trimmingCharacters(in: .whitespacesAndNewlines))
                        copilotStatus = CopilotAgent.copilotPath().map { "✓ uloženo · CLI: \($0)" } ?? "✗ Copilot CLI nenalezeno"
                    }
                    Text(copilotStatus).font(.caption)
                }
            }
            Section("Data") {
                Text(AppPaths.root.path).font(.caption.monospaced()).textSelection(.enabled)
                Button("Otevřít ve Finderu") { NSWorkspace.shared.open(AppPaths.root) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 800)
    }
}
