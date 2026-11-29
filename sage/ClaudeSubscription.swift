//
//  ClaudeSubscription.swift
//  sage
//
//  Claude Desktop (Chromium Cookies + Keychain Safe Storage) and Claude Code
//  OAuth subscription tracking.
//

import Foundation
import CommonCrypto

nonisolated private let claudeDesktopExpired = "Claude Desktop session expired — open Claude Desktop once to refresh it"
nonisolated private let claudeDesktopBlocked = "Claude Desktop request was blocked — try Refresh now"
nonisolated private let claudeCodeExpired = "Claude Code session expired — open Claude Code once to refresh it"

nonisolated private func claudeDesktopCookieDB() -> URL {
    homeDir("Library", "Application Support", "Claude", "Cookies")
}

nonisolated private func dataFromHex(_ value: String) -> Data? {
    guard value.count.isMultiple(of: 2) else { return nil }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(value.count / 2)
    var index = value.startIndex
    while index < value.endIndex {
        let next = value.index(index, offsetBy: 2)
        guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
        bytes.append(byte)
        index = next
    }
    return Data(bytes)
}

nonisolated private func printableString(_ data: Data) -> String? {
    guard data.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) else { return nil }
    return String(data: data, encoding: .utf8)
}

nonisolated func decryptClaudeDesktopCookie(_ encrypted: Data, safeStoragePassword: String) -> String? {
    guard encrypted.prefix(3) == Data("v10".utf8) else { return nil }
    let password = Data(safeStoragePassword.utf8)
    let salt = Data("saltysalt".utf8)
    var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
    let keyLength = key.count
    let deriveStatus = password.withUnsafeBytes { passwordBytes in
        salt.withUnsafeBytes { saltBytes in
            key.withUnsafeMutableBytes { keyBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                    password.count,
                    saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    1003,
                    keyBytes.bindMemory(to: UInt8.self).baseAddress,
                    keyLength)
            }
        }
    }
    guard deriveStatus == kCCSuccess else { return nil }

    let body = Data(encrypted.dropFirst(3))
    let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
    var output = Data(repeating: 0, count: body.count + kCCBlockSizeAES128)
    let outputCapacity = output.count
    var moved = 0
    let decryptStatus = output.withUnsafeMutableBytes { outputBytes in
        body.withUnsafeBytes { bodyBytes in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress,
                        key.count,
                        ivBytes.baseAddress,
                        bodyBytes.baseAddress,
                        body.count,
                        outputBytes.baseAddress,
                        outputCapacity,
                        &moved)
                }
            }
        }
    }
    guard decryptStatus == kCCSuccess else { return nil }
    output = Data(output.prefix(moved))
    if let value = printableString(output) { return value }
    return printableString(Data(output.dropFirst(32)))
}

nonisolated func claudeDesktopCookies() -> [String: String]? {
    guard FileManager.default.fileExists(atPath: claudeDesktopCookieDB().path),
          let passwordData = commandOutput("/usr/bin/security", arguments: [
              "find-generic-password", "-s", "Claude Safe Storage", "-a", "Claude Key", "-w",
          ]),
          let password = String(data: passwordData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !password.isEmpty else { return nil }

    let query = """
    SELECT name, hex(encrypted_value), value
    FROM cookies
    WHERE host_key LIKE '%claude.ai'
      AND (length(encrypted_value) > 0 OR length(value) > 0);
    """
    guard let data = commandOutput("/usr/bin/sqlite3", arguments: [
        "-readonly", "-separator", "\t", claudeDesktopCookieDB().path, query,
    ]), let output = String(data: data, encoding: .utf8) else { return nil }

    var cookies: [String: String] = [:]
    for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard let name = fields.first else { continue }
        let encrypted = fields.count > 1 ? String(fields[1]) : ""
        let plaintext = fields.count > 2 ? String(fields[2]) : ""
        let value = dataFromHex(encrypted).flatMap { decryptClaudeDesktopCookie($0, safeStoragePassword: password) }
            ?? (plaintext.isEmpty ? nil : plaintext)
        if let value, !value.isEmpty { cookies[String(name)] = value }
    }
    let sessionNames = ["sessionKey", "sessionKeyV3", "sessionKeyLC", "sessionKeyV3LC"]
    return sessionNames.contains(where: { cookies[$0] != nil }) ? cookies : nil
}

nonisolated private func claudeDesktopPlan(_ organization: [String: Any]?) -> String? {
    let tier = (organization?["rate_limit_tier"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let multiplier: String? = if let range = tier.range(of: #"(\d+x)"#, options: .regularExpression) {
        String(tier[range])
    } else {
        nil
    }
    if tier.localizedCaseInsensitiveContains("max") { return multiplier.map { "Max (\($0))" } ?? "Max" }
    if tier.localizedCaseInsensitiveContains("pro") { return multiplier.map { "Pro (\($0))" } ?? "Pro" }
    if tier.localizedCaseInsensitiveContains("team") { return "Team" }
    if tier.localizedCaseInsensitiveContains("enterprise") { return "Enterprise" }
    if let billing = organization?["billing_type"] as? String, !billing.isEmpty { return billing.capitalized }
    return nil
}

nonisolated private func claudeOrganizationID(_ organization: [String: Any]?) -> String? {
    (organization?["uuid"] as? String)
        ?? (organization?["organization_uuid"] as? String)
        ?? (organization?["id"] as? String)
}

nonisolated private func modelLabelFromKey(_ key: String) -> String {
    let raw = key
        .replacingOccurrences(of: "seven_day_", with: "")
        .replacingOccurrences(of: "model_limit_", with: "")
    let parts = raw.split { $0 == "_" || $0 == "-" }
    let label = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    return label.isEmpty ? "Model" : label
}

nonisolated private func parseClaudeModelLimit(_ value: [String: Any], fallback: String) -> UsageWindow? {
    guard let used = number(value["utilization"] ?? value["used_percent"] ?? value["percent"]) else { return nil }
    let label = modelLabel(value, fallback: fallback) ?? fallback
    return UsageWindow(label: label, usedPercent: used, resetsAt: value["resets_at"] as? String ?? value["reset_at"] as? String,
                       category: .model)
}

nonisolated private func parseRateLimit(_ value: [String: Any], fallback: String?) -> UsageWindow? {
    let detail = value["detail"] as? [String: Any] ?? value
    let limit = number(detail["limit"] ?? value["capacity"])
    let remaining = number(detail["remaining"])
    let directUsed = number(detail["utilization"] ?? detail["used_percent"] ?? detail["percent"])
    let used = directUsed ?? ((limit != nil && remaining != nil && limit! > 0)
                              ? ((limit! - remaining!) / limit! * 1000).rounded() / 10
                              : nil)
    guard limit != nil || remaining != nil || used != nil else { return nil }
    return UsageWindow(label: value["name"] as? String ?? value["label"] as? String ?? value["kind"] as? String ?? fallback ?? "Rate limit",
                       usedPercent: used,
                       resetsAt: detail["resets_at"] as? String ?? detail["reset_at"] as? String,
                       category: .rate,
                       limit: limit,
                       remaining: remaining,
                       unit: value["unit"] as? String ?? detail["unit"] as? String)
}

nonisolated private func parseClaudeCredits(_ data: [String: Any]) -> CreditsInfo? {
    guard let extra = data["extra_usage"] as? [String: Any],
          extra["is_enabled"] as? Bool == true else { return nil }
    return CreditsInfo(
        balance: nil,
        used: jsonString(extra["used_credits"]),
        limit: jsonString(extra["monthly_limit"]),
        currency: (extra["currency"] as? String) ?? "USD")
}

nonisolated private func parseClaudeUsageLimits(_ data: [String: Any]) -> [UsageWindow] {
    var windows: [UsageWindow] = []
    for (key, label) in [("five_hour", "Session (5h)"), ("seven_day", "Weekly (all models)")] {
        if let window = data[key] as? [String: Any], let used = number(window["utilization"]) {
            windows.append(UsageWindow(label: label, usedPercent: used, resetsAt: window["resets_at"] as? String))
        }
    }

    for (key, value) in data {
        guard key.hasPrefix("seven_day_"), key != "seven_day_opus", key != "seven_day_sonnet",
              let value = value as? [String: Any],
              let parsed = parseClaudeModelLimit(value, fallback: modelLabelFromKey(key)) else { continue }
        windows.append(parsed)
    }
    if let values = data["model_limits"] as? [[String: Any]] {
        windows.append(contentsOf: values.compactMap { parseClaudeModelLimit($0, fallback: "Model") })
    }
    for (key, value) in [("seven_day_opus", data["seven_day_opus"]), ("seven_day_sonnet", data["seven_day_sonnet"])] {
        if let value = value as? [String: Any],
           let parsed = parseClaudeModelLimit(value, fallback: modelLabelFromKey(key)),
           !windows.contains(where: { $0.label == parsed.label }) {
            windows.append(parsed)
        }
    }
    if let values = data["rate_limits"] as? [[String: Any]] {
        windows.append(contentsOf: values.compactMap { parseRateLimit($0, fallback: nil) })
    }
    if let values = data["rate_limits"] as? [String: Any] {
        windows.append(contentsOf: values.compactMap { key, raw in
            guard let value = raw as? [String: Any] else { return nil }
            return parseRateLimit(value, fallback: modelLabelFromKey(key))
        })
    }
    for limit in data["limits"] as? [[String: Any]] ?? [] {
        let model = modelLabel(limit, fallback: nil)
        let label = model ?? limit["kind"] as? String ?? "Limit"
        if let used = number(limit["percent"] ?? limit["utilization"]) {
            let duplicate = windows.contains { existing in
                if let model {
                    return existing.category == .model
                        && existing.label.caseInsensitiveCompare(model) == .orderedSame
                }
                return existing.category == nil
                    && canonicalBucketKey(existing.label) == canonicalBucketKey(label)
            }
            if duplicate { continue }
            windows.append(UsageWindow(label: label, usedPercent: used,
                                       resetsAt: limit["resets_at"] as? String ?? limit["reset_at"] as? String,
                                       category: model == nil ? nil : .model))
        }
    }
    return windows
}

nonisolated func parseClaudeUsage(_ data: [String: Any], plan: String?) -> ProviderStatus {
    ProviderStatus(
        ok: true,
        usageAvailable: true,
        usage: nil,
        note: nil,
        error: nil,
        fetchedAt: nil,
        kind: "subscription",
        plan: plan,
        windows: parseClaudeUsageLimits(data),
        credits: parseClaudeCredits(data))
}

nonisolated private func performClaudeDesktopJSON(_ url: URL, headers: [String: String]) async throws -> Any {
    do {
        return try await httpJSON(url, headers: headers)
    } catch ProviderError.http(401, _) {
        throw ProviderError.auth(claudeDesktopExpired)
    } catch ProviderError.http(403, _) {
        throw ProviderError.auth(claudeDesktopBlocked)
    }
}

nonisolated private func fetchClaudeDesktopSubscription() async throws -> ProviderStatus {
    guard let cookies = claudeDesktopCookies() else {
        throw ProviderError.auth("no active Claude Desktop session found")
    }
    let headers = [
        "Cookie": cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; "),
        "Accept": "application/json",
        "Accept-Language": "en-US,en;q=0.9",
        "Referer": "https://claude.ai/",
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/139.0.0.0 Safari/537.36",
    ]
    let orgsURL = URL(string: "https://claude.ai/api/organizations")!

    func fetchUsage(orgID: String) async throws -> [String: Any] {
        let encoded = orgID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? orgID
        guard let url = URL(string: "https://claude.ai/api/organizations/\(encoded)/usage") else {
            throw ProviderError.message("invalid Claude organization ID")
        }
        return (try await performClaudeDesktopJSON(url, headers: headers)) as? [String: Any] ?? [:]
    }

    if let organizationID = cookies["lastActiveOrg"], !organizationID.isEmpty {
        let usage = try await fetchUsage(orgID: organizationID)
        let organizations = (try? await httpJSON(orgsURL, headers: headers)) as? [[String: Any]] ?? []
        let organization = organizations.first { claudeOrganizationID($0) == organizationID }
        return parseClaudeUsage(usage, plan: claudeDesktopPlan(organization))
    }

    let organizations = (try await performClaudeDesktopJSON(orgsURL, headers: headers)) as? [[String: Any]] ?? []
    guard let activeOrganization = organizations.first,
          let organizationID = claudeOrganizationID(activeOrganization), !organizationID.isEmpty else {
        throw ProviderError.auth("Claude Desktop session has no active organization")
    }
    let usage = try await fetchUsage(orgID: organizationID)
    return parseClaudeUsage(usage, plan: claudeDesktopPlan(activeOrganization))
}

// MARK: - Claude Code OAuth

nonisolated private func claudeCodeCredentials() -> [String: Any]? {
    if let env = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"], !env.isEmpty {
        return ["accessToken": env]
    }
    if let data = commandOutput("/usr/bin/security", arguments: ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let oauth = json["claudeAiOauth"] as? [String: Any], oauth["accessToken"] != nil {
        return oauth
    }
    if let json = readJSONFile(homeDir(".claude", ".credentials.json")),
       let oauth = json["claudeAiOauth"] as? [String: Any], oauth["accessToken"] != nil {
        return oauth
    }
    return nil
}

nonisolated func claudeAvailable() -> Bool {
    if let env = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"], !env.isEmpty {
        return true
    }
    return claudeDesktopCookies() != nil || claudeCodeCredentials() != nil
}

nonisolated func fetchClaudeSubscription() async throws -> ProviderStatus {
    // Explicit CLAUDE_CODE_OAUTH_TOKEN env override takes precedence over Claude Desktop cookies.
    let hasEnvToken = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"]?.isEmpty == false
    if !hasEnvToken, claudeDesktopCookies() != nil {
        return try await fetchClaudeDesktopSubscription()
    }
    guard let oauth = claudeCodeCredentials(), let token = oauth["accessToken"] as? String else {
        throw ProviderError.auth("no Claude Code credentials found")
    }
    if let expiresAtMs = number(oauth["expiresAt"]),
       Date(timeIntervalSince1970: expiresAtMs / 1000) < Date() {
        throw ProviderError.auth(claudeCodeExpired)
    }

    let data: [String: Any]
    do {
        data = try await httpJSONObject(URL(string: "https://api.anthropic.com/api/oauth/usage")!, headers: [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "Accept": "application/json",
            "User-Agent": "claude-code/2.1.0 (external, cli)",
        ])
    } catch ProviderError.http(401, _) {
        throw ProviderError.auth(claudeCodeExpired)
    }

    var plan: String? = (oauth["subscriptionType"] as? String)?.capitalized
    if let tier = oauth["rateLimitTier"] as? String,
       let range = tier.range(of: #"(\d+x)"#, options: .regularExpression) {
        plan = "\(plan ?? "Max") (\(tier[range]))"
    }
    return parseClaudeUsage(data, plan: plan)
}
