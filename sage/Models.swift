//
//  Models.swift
//  sage
//
//  Shared domain types and Codable ~/.sage/ schemas (must match the CLI JSON schema).
//

import Foundation

// MARK: - Typed domain enums

enum ApiProvider: String, CaseIterable, Identifiable, Hashable {
    case openai
    case anthropic
    case gemini
    case kimi

    var id: String { rawValue }

    var label: String {
        switch self {
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Gemini"
        case .kimi: "Kimi"
        }
    }

    var supportsAdminKey: Bool {
        self == .openai || self == .anthropic
    }

    var usesGcpFields: Bool {
        self == .gemini
    }

    nonisolated func fetchStatus(keys: ProviderKeys, cycle: Cycle) async throws -> ProviderStatus {
        switch self {
        case .openai: try await fetchOpenAI(keys, cycle: cycle)
        case .anthropic: try await fetchAnthropic(keys, cycle: cycle)
        case .gemini: try await fetchGemini(keys, cycle: cycle)
        case .kimi: try await fetchKimi(keys)
        }
    }
}

enum SubscriptionSource: String, CaseIterable, Identifiable, Hashable {
    case claude
    case codex
    case antigravity
    case geminiCli = "gemini-cli"
    case kimiCode = "kimi-code"
    case cursor

    var id: String { rawValue }

    var label: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex (ChatGPT)"
        case .antigravity: "Antigravity"
        case .geminiCli: "Gemini CLI"
        case .kimiCode: "Kimi Code"
        case .cursor: "Cursor"
        }
    }

    var minInterval: TimeInterval {
        switch self {
        case .claude, .geminiCli: 300
        case .antigravity: 0
        case .codex, .kimiCode, .cursor: 60
        }
    }

    nonisolated func isAvailable() -> Bool {
        switch self {
        case .claude: claudeAvailable()
        case .codex: codexAvailable()
        case .antigravity: antigravityAvailable()
        case .geminiCli: geminiCliAvailable()
        case .kimiCode: kimiCodeAvailable()
        case .cursor: cursorAvailable()
        }
    }

    nonisolated func fetchStatus() async throws -> ProviderStatus {
        switch self {
        case .claude: try await fetchClaudeSubscription()
        case .codex: try await fetchCodexSubscription()
        case .antigravity: try await fetchAntigravitySubscription()
        case .geminiCli: try await fetchGeminiCliSubscription()
        case .kimiCode: try await fetchKimiCodeSubscription()
        case .cursor: try await fetchCursorSubscription()
        }
    }
}

nonisolated enum WindowCategory: String, Codable, Equatable, Sendable {
    case model
    case rate
}

// MARK: - Config & cache models

nonisolated struct SageConfig: Codable, Sendable {
    var cycleResetDay: Int = 1
    var providers: [String: ProviderKeys] = [:]
}

nonisolated struct ProviderKeys: Codable, Equatable, Sendable {
    var apiKey: String? = nil
    var adminKey: String? = nil
    var projectId: String? = nil
    var billingTable: String? = nil
    var serviceAccountPath: String? = nil
    var useAdc: Bool? = nil

    var isEmpty: Bool {
        apiKey == nil && adminKey == nil && projectId == nil
            && billingTable == nil && serviceAccountPath == nil && useAdc != true
    }

    func trimmed() -> ProviderKeys {
        func clean(_ value: String?) -> String? {
            guard let t = value?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        return ProviderKeys(
            apiKey: clean(apiKey),
            adminKey: clean(adminKey),
            projectId: clean(projectId),
            billingTable: clean(billingTable),
            serviceAccountPath: clean(serviceAccountPath),
            useAdc: useAdc == true ? true : nil)
    }

    func scoped(for provider: ApiProvider) -> ProviderKeys {
        let clean = trimmed()
        switch provider {
        case .gemini:
            return ProviderKeys(
                apiKey: clean.apiKey,
                projectId: clean.projectId,
                billingTable: clean.billingTable,
                serviceAccountPath: clean.serviceAccountPath,
                useAdc: clean.useAdc)
        case .openai, .anthropic:
            return ProviderKeys(apiKey: clean.apiKey, adminKey: clean.adminKey)
        case .kimi:
            return ProviderKeys(apiKey: clean.apiKey)
        }
    }

    func canSave(for provider: ApiProvider) -> Bool {
        let clean = scoped(for: provider)
        switch provider {
        case .gemini:
            return !clean.isEmpty
        case .openai, .anthropic:
            return clean.apiKey != nil || clean.adminKey != nil
        case .kimi:
            return clean.apiKey != nil
        }
    }

    func merged(over existing: ProviderKeys?) -> ProviderKeys {
        let incoming = trimmed()
        var mergedServiceAccount = incoming.serviceAccountPath ?? existing?.serviceAccountPath
        var mergedUseAdc = incoming.useAdc ?? existing?.useAdc
        // Switching explicitly between ADC and service-account clears the stale mode.
        if incoming.useAdc == true && incoming.serviceAccountPath == nil {
            mergedServiceAccount = nil
        } else if incoming.serviceAccountPath != nil && incoming.useAdc != true {
            mergedUseAdc = nil
        }
        return ProviderKeys(
            apiKey: incoming.apiKey ?? existing?.apiKey,
            adminKey: incoming.adminKey ?? existing?.adminKey,
            projectId: incoming.projectId ?? existing?.projectId,
            billingTable: incoming.billingTable ?? existing?.billingTable,
            serviceAccountPath: mergedServiceAccount,
            useAdc: mergedUseAdc)
    }
}

nonisolated struct UsageInfo: Codable, Equatable, Sendable {
    var spent: Double? = nil
    var balance: Double? = nil
    var voucherBalance: Double? = nil
    var cashBalance: Double? = nil
    var requests: Double? = nil
    var currency: String? = nil
}

nonisolated struct UsageWindow: Codable, Equatable, Sendable {
    var label: String
    var usedPercent: Double?
    var resetsAt: String?
    var category: WindowCategory? = nil
    var limit: Double? = nil
    var remaining: Double? = nil
    var unit: String? = nil
}

nonisolated struct CreditsInfo: Codable, Equatable, Sendable {
    var balance: String?
    var used: String?
    var limit: String?
    var currency: String?

    init(balance: String?, used: String?, limit: String?, currency: String?) {
        self.balance = balance
        self.used = used
        self.limit = limit
        self.currency = currency
    }

    // The CLI writes balances as strings ("12.34") and credit amounts as
    // numbers — accept both.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func flex(_ key: CodingKeys) -> String? {
            if let s = try? c.decode(String.self, forKey: key) { return s }
            if let d = try? c.decode(Double.self, forKey: key) { return "\(d)" }
            if let i = try? c.decode(Int.self, forKey: key) { return "\(i)" }
            return nil
        }
        balance = flex(.balance)
        used = flex(.used)
        limit = flex(.limit)
        currency = try? c.decode(String.self, forKey: .currency)
    }
}

nonisolated struct ProviderStatus: Codable, Equatable, Sendable {
    var ok: Bool
    var usageAvailable: Bool? = nil
    var usage: UsageInfo? = nil
    var quotas: [UsageWindow]? = nil
    var note: String? = nil
    var error: String? = nil
    var stale: Bool? = nil
    var fetchedAt: String? = nil
    // subscription-only fields
    var kind: String? = nil
    var plan: String? = nil
    var windows: [UsageWindow]? = nil
    var credits: CreditsInfo? = nil

    var isCacheableSuccess: Bool {
        ok && error == nil && stale != true
    }

    func cleanedForCache() -> ProviderStatus {
        var copy = self
        copy.error = nil
        copy.stale = nil
        return copy
    }

    func markedStale(error message: String) -> ProviderStatus {
        var copy = self
        copy.stale = true
        copy.error = message
        return copy
    }
}

struct SageCache: Codable {
    var api: [String: ProviderStatus]?
    var subscriptions: [String: ProviderStatus]?
}

// MARK: - Errors

enum ProviderError: LocalizedError {
    case http(Int, String)
    case auth(String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .http(let code, let message): "\(code): \(message)"
        case .auth(let text): text
        case .message(let text): text
        }
    }
}

nonisolated func isAuthFailure(_ error: Error) -> Bool {
    if case let ProviderError.http(code, _) = error, code == 401 || code == 403 {
        return true
    }
    if case ProviderError.auth = error {
        return true
    }
    let msg = error.localizedDescription.lowercased()
    return msg.contains("expired")
        || msg.contains("blocked")
        || msg.contains("access denied")
        || msg.contains("credentials found")
        || msg.contains("unauthorized")
}
