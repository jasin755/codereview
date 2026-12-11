import Foundation
import Security

enum Keychain {
    private static let service = "cz.codereview.app"
    /// Each item is read from the Keychain at most once per launch (every read can trigger a password prompt).
    private static var cache: [String: String?] = [:]
    private static let lock = NSLock()

    static func get(_ account: String) -> String? {
        if Secrets.disabled { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[account] { return cached }
        let value = read(account)
        cache[account] = .some(value)
        return value
    }

    private static func read(_ account: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ account: String, _ value: String?) {
        lock.lock()
        cache[account] = .some((value?.isEmpty ?? true) ? nil : value)
        lock.unlock()
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}

enum Secrets {
    static let githubAccount = "github-token"
    static let claudeAccount = "claude-oauth-token"
    static let copilotAccount = "copilot-github-token"

    /// No secrets at all: under unit tests (hosted inside the app, so they must never touch – and prompt for –
    /// the real Keychain) or when launched with `-CR_NO_KEYCHAIN YES`. Deliberately only the launch argument,
    /// never a persisted default, so a leftover value can't silently disable tokens in the real app.
    static let disabled: Bool = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return true }
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        return (args["CR_NO_KEYCHAIN"] as? NSString)?.boolValue ?? (args["CR_NO_KEYCHAIN"] as? Bool) ?? false
    }()

    /// GitHub token: Keychain → `gh auth token` → env.
    static func githubToken() async -> String? {
        if disabled { return nil }
        if let t = Keychain.get(githubAccount), !t.isEmpty { return t }
        if let env = ProcessInfo.processInfo.environment["GITHUB_TOKEN"], !env.isEmpty { return env }
        if let gh = Shell.which("gh"),
           let r = try? await Shell.run(gh, ["auth", "token"], check: false), r.status == 0 {
            let t = r.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return nil
    }

    static var claudeToken: String? {
        if disabled { return nil }
        return Keychain.get(claudeAccount)
    }

    /// Optional token for the Copilot CLI; without it the CLI uses its own login (`copilot login`).
    static var copilotToken: String? {
        if disabled { return nil }
        guard let t = Keychain.get(copilotAccount), !t.isEmpty else { return nil }
        return t
    }
}
