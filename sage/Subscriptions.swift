//
//  Subscriptions.swift
//  sage
//
//  Subscription usage (Claude Max, ChatGPT/Codex, Kimi Code), auto-detected
//  from the local desktop apps and CLIs installed on this Mac. Session refresh
//  stays inside each provider's existing local credential store.
//

import Foundation
import CommonCrypto

// MARK: - Helpers

nonisolated func readJSONFile(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return json
}

nonisolated func homeDir(_ components: String...) -> URL {
    components.reduce(FileManager.default.homeDirectoryForCurrentUser) { $0.appendingPathComponent($1) }
}

nonisolated func windowLabel(seconds: Any?) -> String {
    guard let s = (seconds as? Double) ?? (seconds as? Int).map(Double.init) else { return "Limit" }
    if s >= 604800 { return "Weekly" }
    if s >= 86400 { return "\(Int(s / 86400))d window" }
    if s >= 3600 { return "Session (\(Int(s / 3600))h)" }
    return "\(Int(s / 60))m window"
}

nonisolated func isoFromUnix(_ value: Any?) -> String? {
    guard let raw = (value as? Double) ?? (value as? Int).map(Double.init) ?? (value as? String).flatMap(Double.init) else { return nil }
    return ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: raw))
}

nonisolated func number(_ value: Any?) -> Double? {
    (value as? Double) ?? (value as? Int).map(Double.init) ?? (value as? String).flatMap(Double.init)
}

nonisolated func commandOutput(_ executable: String, arguments: [String], timeout: TimeInterval = 5) -> Data? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = arguments
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    let deadline = Date().addingTimeInterval(timeout)
    while task.isRunning && Date() < deadline { usleep(50_000) }
    if task.isRunning {
        task.terminate()
        return nil
    }
    guard task.terminationStatus == 0 else { return nil }
    return pipe.fileHandleForReading.readDataToEndOfFile()
}

nonisolated func dataFromHex(_ value: String) -> Data? {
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

nonisolated func printableString(_ data: Data) -> String? {
    guard data.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) else { return nil }
    return String(data: data, encoding: .utf8)
}

// MARK: - Claude Desktop session

nonisolated func claudeDesktopCookieDB() -> URL {
    homeDir("Library", "Application Support", "Claude", "Cookies")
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

nonisolated func claudeDesktopPlan(_ organization: [String: Any]?) -> String? {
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

nonisolated func modelLabel(_ value: [String: Any], fallback: String?) -> String? {
    if let scope = value["scope"] as? [String: Any],
       let model = scope["model"] as? [String: Any],
       let name = model["display_name"] as? String, !name.isEmpty { return name }
    if let model = value["model"] as? [String: Any],
       let name = model["display_name"] as? String, !name.isEmpty { return name }
    if let name = value["model_name"] as? String, !name.isEmpty { return name }
    if let name = value["model"] as? String, !name.isEmpty { return name }
    return fallback
}

nonisolated func modelLabelFromKey(_ key: String) -> String {
    let raw = key
        .replacingOccurrences(of: "seven_day_", with: "")
        .replacingOccurrences(of: "model_limit_", with: "")
    let parts = raw.split { $0 == "_" || $0 == "-" }
    let label = parts.map { part in
        part.prefix(1).uppercased() + part.dropFirst()
    }.joined(separator: " ")
    return label.isEmpty ? "Model" : label
}

nonisolated func parseClaudeModelLimit(_ value: [String: Any], fallback: String) -> UsageWindow? {
    guard let used = number(value["utilization"] ?? value["used_percent"] ?? value["percent"]) else { return nil }
    let label = modelLabel(value, fallback: fallback) ?? fallback
    return UsageWindow(label: label, usedPercent: used, resetsAt: value["resets_at"] as? String ?? value["reset_at"] as? String,
                       category: "model")
}

nonisolated func parseRateLimit(_ value: [String: Any], fallback: String?) -> UsageWindow? {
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
                       category: "rate",
                       limit: limit,
                       remaining: remaining,
                       unit: value["unit"] as? String ?? detail["unit"] as? String)
}

// The usage API's `limits` list repeats the primary buckets under raw kinds
// ("session" ≈ five_hour, "weekly_all" ≈ seven_day). Map those aliases to a
// canonical bucket so each limit is shown once.
nonisolated func claudeBucketKey(_ label: String) -> String {
    switch label.lowercased() {
    case "session", "five_hour", "session (5h)": return "session"
    case "weekly", "weekly_all", "seven_day", "weekly (all models)": return "weekly"
    default: return label.lowercased()
    }
}

nonisolated func parseClaudeUsageLimits(_ data: [String: Any]) -> [UsageWindow] {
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
            // Skip entries that duplicate a bucket or model already collected.
            let duplicate = windows.contains { existing in
                if let model {
                    return existing.category == "model"
                        && existing.label.caseInsensitiveCompare(model) == .orderedSame
                }
                return existing.category == nil
                    && claudeBucketKey(existing.label) == claudeBucketKey(label)
            }
            if duplicate { continue }
            windows.append(UsageWindow(label: label, usedPercent: used,
                                       resetsAt: limit["resets_at"] as? String ?? limit["reset_at"] as? String,
                                       category: model == nil ? nil : "model"))
        }
    }
    return windows
}

nonisolated func parseClaudeDesktopUsage(_ data: [String: Any], organization: [String: Any]?) -> ProviderStatus {
    let windows = parseClaudeUsageLimits(data)

    var credits: CreditsInfo?
    if let extra = data["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == true {
        credits = CreditsInfo(balance: nil, used: extra["used_credits"].map { "\($0)" },
                              limit: extra["monthly_limit"].map { "\($0)" },
                              currency: extra["currency"] as? String ?? "USD")
    }
    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription", plan: claudeDesktopPlan(organization),
                          windows: windows, credits: credits)
}

nonisolated func fetchClaudeDesktopSubscription() async throws -> ProviderStatus {
    guard let cookies = claudeDesktopCookies(), let organizationID = cookies["lastActiveOrg"] else {
        throw ProviderError.http(0, "no active Claude Desktop session found")
    }
    let headers = [
        "Cookie": cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; "),
        "Accept": "application/json",
        "Accept-Language": "en-US,en;q=0.9",
        "Referer": "https://claude.ai/",
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/139.0.0.0 Safari/537.36",
    ]
    let usage: [String: Any]
    do {
        usage = (try await httpJSON(URL(string: "https://claude.ai/api/organizations/\(organizationID)/usage")!, headers: headers)) as? [String: Any] ?? [:]
    } catch ProviderError.http(401, _) {
        throw ProviderError.http(401, "Claude Desktop session expired — open Claude Desktop once to refresh it")
    } catch ProviderError.http(403, _) {
        throw ProviderError.http(403, "Claude Desktop request was blocked — try Refresh now")
    }
    let organizations = (try? await httpJSON(URL(string: "https://claude.ai/api/organizations")!, headers: headers)) as? [[String: Any]] ?? []
    let organization = organizations.first { ($0["uuid"] as? String) == organizationID }
    return parseClaudeDesktopUsage(usage, organization: organization)
}

// MARK: - Claude (Claude Code Max/Pro)

nonisolated func claudeCredentials() -> [String: Any]? {
    if let env = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"], !env.isEmpty {
        return ["accessToken": env]
    }
    // macOS: Claude Code stores OAuth in the login Keychain.
    // NB: a pending keychain permission dialog can block `security` forever,
    // so run it with a hard timeout instead of waitUntilExit().
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    task.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    if (try? task.run()) != nil {
        let deadline = Date().addingTimeInterval(5)
        while task.isRunning && Date() < deadline { usleep(50_000) }
        if task.isRunning {
            task.terminate()
        } else if task.terminationStatus == 0,
                  let json = try? JSONSerialization.jsonObject(with: pipe.fileHandleForReading.readDataToEndOfFile()) as? [String: Any],
                  let oauth = json["claudeAiOauth"] as? [String: Any], oauth["accessToken"] != nil {
            return oauth
        }
    }
    // Linux/headless fallback.
    if let json = readJSONFile(homeDir(".claude", ".credentials.json")),
       let oauth = json["claudeAiOauth"] as? [String: Any], oauth["accessToken"] != nil {
        return oauth
    }
    return nil
}

nonisolated func claudeAvailable() -> Bool {
    claudeDesktopCookies() != nil || claudeCredentials() != nil
}

nonisolated func fetchClaudeSubscription() async throws -> ProviderStatus {
    if claudeDesktopCookies() != nil {
        return try await fetchClaudeDesktopSubscription()
    }
    guard let oauth = claudeCredentials(), let token = oauth["accessToken"] as? String else {
        throw ProviderError.http(0, "no Claude Code credentials found")
    }
    if let expiresAt = number(oauth["expiresAt"]), expiresAt < Date().timeIntervalSince1970 * 1000 {
        throw ProviderError.http(401, "Claude Code session expired — open Claude Code once to refresh it")
    }

    let json: Any
    do {
        json = try await httpJSON(URL(string: "https://api.anthropic.com/api/oauth/usage")!, headers: [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "Accept": "application/json",
            "User-Agent": "claude-code/2.1.0 (external, cli)",
        ])
    } catch ProviderError.http(401, _) {
        throw ProviderError.http(401, "Claude Code session expired — open Claude Code once to refresh it")
    }
    let data = json as? [String: Any] ?? [:]

    let windows = parseClaudeUsageLimits(data)

    var plan: String? = (oauth["subscriptionType"] as? String)?.capitalized
    if let tier = oauth["rateLimitTier"] as? String,
       let range = tier.range(of: #"(\d+x)"#, options: .regularExpression) {
        plan = "\(plan ?? "Max") (\(tier[range]))"
    }

    var credits: CreditsInfo?
    if let extra = data["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == true {
        credits = CreditsInfo(balance: nil, used: extra["used_credits"].map { "\($0)" },
                              limit: extra["monthly_limit"].map { "\($0)" },
                              currency: extra["currency"] as? String ?? "USD")
    }

    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription", plan: plan, windows: windows, credits: credits)
}

// MARK: - Codex (ChatGPT Plus/Pro)

nonisolated func codexTokens() -> [String: Any]? {
    let base = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? homeDir(".codex")
    guard let auth = readJSONFile(base.appendingPathComponent("auth.json")),
          let tokens = auth["tokens"] as? [String: Any], tokens["access_token"] != nil else { return nil }
    return tokens
}

nonisolated func codexAvailable() -> Bool {
    codexTokens() != nil
}

nonisolated func codexWindow(_ w: [String: Any]?, label: String?) -> UsageWindow? {
    guard let w, let used = number(w["used_percent"]) else { return nil }
    return UsageWindow(label: label ?? windowLabel(seconds: w["limit_window_seconds"]),
                       usedPercent: used, resetsAt: isoFromUnix(w["reset_at"]))
}

nonisolated func jwtExpSeconds(_ token: String) -> Double? {
    let parts = token.split(separator: ".")
    guard parts.count > 1 else { return nil }
    var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while base64.count % 4 != 0 { base64 += "=" }
    guard let data = Data(base64Encoded: base64),
          let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return number(payload["exp"])
}

nonisolated func fetchCodexSubscription() async throws -> ProviderStatus {
    guard let tokens = codexTokens(), let token = tokens["access_token"] as? String else {
        throw ProviderError.http(0, "no Codex credentials found")
    }
    if let exp = jwtExpSeconds(token), exp < Date().timeIntervalSince1970 {
        throw ProviderError.http(401, "Codex session expired — run any codex command once to refresh it")
    }
    var headers = ["Authorization": "Bearer \(token)",
                   "Accept": "application/json",
                   "User-Agent": "codex_cli_rs/0.50.0 (sage)"]
    if let accountId = tokens["account_id"] as? String { headers["ChatGPT-Account-Id"] = accountId }
    let json = try await httpJSON(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: headers)
    let data = json as? [String: Any] ?? [:]

    let rateLimit = data["rate_limit"] as? [String: Any]
    var windows: [UsageWindow] = []
    if let w = codexWindow(rateLimit?["primary_window"] as? [String: Any], label: nil) { windows.append(w) }
    if let w = codexWindow(rateLimit?["secondary_window"] as? [String: Any], label: nil) { windows.append(w) }
    for extra in data["additional_rate_limits"] as? [[String: Any]] ?? [] {
        let rl = extra["rate_limit"] as? [String: Any]
        if var w = codexWindow(rl?["secondary_window"] as? [String: Any] ?? rl?["primary_window"] as? [String: Any],
                               label: extra["limit_name"] as? String) {
            let model = extra["model_name"] as? String ?? (extra["model"] as? [String: Any])?["display_name"] as? String ?? extra["limit_name"] as? String
            w.category = model != nil ? "model" : "rate"
            windows.append(w)
        }
    }

    var credits: CreditsInfo?
    if let c = data["credits"] as? [String: Any], c["has_credits"] as? Bool == true {
        credits = CreditsInfo(balance: (c["balance"] as? String) ?? number(c["balance"]).map { "\($0)" },
                              used: nil, limit: nil, currency: "USD")
    }

    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription",
                          plan: (data["plan_type"] as? String)?.capitalized,
                          windows: windows, credits: credits)
}

// MARK: - Kimi Code (membership)

struct KimiCodeCredentials {
    let token: String
    let refreshToken: String?
    let expiresAt: Double?
    let path: URL?
}

nonisolated func kimiCodeCredentials() -> KimiCodeCredentials? {
    if let env = ProcessInfo.processInfo.environment["KIMI_CODE_API_KEY"], !env.isEmpty {
        return KimiCodeCredentials(token: env, refreshToken: nil, expiresAt: nil, path: nil)
    }
    for dir in [".kimi-code", ".kimi"] {
        let path = homeDir(dir, "credentials", "kimi-code.json")
        if let creds = readJSONFile(path),
           let token = creds["access_token"] as? String {
            return KimiCodeCredentials(token: token,
                                       refreshToken: creds["refresh_token"] as? String,
                                       expiresAt: number(creds["expires_at"]).map { $0 * 1000 },
                                       path: path)
        }
    }
    return nil
}

nonisolated func kimiCodeAvailable() -> Bool {
    kimiCodeCredentials() != nil
}

nonisolated func kimiCodeIdentity() -> (version: String, deviceID: String?) {
    let install = readJSONFile(homeDir(".kimi-code", "updates", "install.json"))
    let version = ((install?["lastSuccess"] as? [String: Any])?["version"] as? String) ?? "unknown"
    let deviceID = try? String(contentsOf: homeDir(".kimi-code", "device_id"), encoding: .utf8)
    let trimmedDeviceID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (version, trimmedDeviceID.flatMap { $0.isEmpty ? nil : $0 })
}

nonisolated func formEncoded(_ values: [String: String]) -> Data? {
    var components = URLComponents()
    components.queryItems = values.map { URLQueryItem(name: $0.key, value: $0.value) }
    return components.percentEncodedQuery?.data(using: .utf8)
}

nonisolated func refreshKimiCodeCredentials(_ credentials: KimiCodeCredentials) async throws -> KimiCodeCredentials {
    guard let refreshToken = credentials.refreshToken, let path = credentials.path else {
        throw ProviderError.http(401, "Kimi Code session expired — sign in to Kimi Code once to refresh it")
    }
    let identity = kimiCodeIdentity()
    var headers = [
        "Content-Type": "application/x-www-form-urlencoded",
        "Accept": "application/json",
        "User-Agent": "Kimi Code CLI/\(identity.version)",
        "X-Msh-Platform": "kimi_code_cli",
        "X-Msh-Version": identity.version,
        "X-Msh-Device-Name": ProcessInfo.processInfo.hostName,
        "X-Msh-Device-Model": "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
        "X-Msh-Os-Version": ProcessInfo.processInfo.operatingSystemVersionString,
    ]
    if let deviceID = identity.deviceID { headers["X-Msh-Device-Id"] = deviceID }
    let body = formEncoded([
        "client_id": "17e5f671-d194-4dfb-9706-5516cb48c098",
        "grant_type": "refresh_token",
        "refresh_token": refreshToken,
    ])
    guard let body else { throw ProviderError.http(401, "Kimi Code token refresh could not be encoded") }
    let json = try await httpJSON(URL(string: "https://auth.kimi.com/api/oauth/token")!, headers: headers,
                                  method: "POST", body: body, contentType: "application/x-www-form-urlencoded")
    guard let response = json as? [String: Any], let accessToken = response["access_token"] as? String,
          !accessToken.isEmpty, let expiresIn = number(response["expires_in"]), expiresIn > 0 else {
        throw ProviderError.http(401, "Kimi Code token refresh response was incomplete")
    }
    let nextRefreshToken = (response["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? refreshToken
    var updated = readJSONFile(path) ?? [:]
    updated["access_token"] = accessToken
    updated["refresh_token"] = nextRefreshToken
    updated["expires_at"] = Date().timeIntervalSince1970 + expiresIn
    updated["expires_in"] = expiresIn
    updated["scope"] = response["scope"] ?? updated["scope"] ?? "kimi-code"
    updated["token_type"] = response["token_type"] ?? updated["token_type"] ?? "Bearer"
    if let data = try? JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: path, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    return KimiCodeCredentials(token: accessToken, refreshToken: nextRefreshToken,
                               expiresAt: (Date().timeIntervalSince1970 + expiresIn) * 1000,
                               path: path)
}

nonisolated func kimiWindowLabel(_ window: [String: Any]?) -> String {
    guard let duration = number(window?["duration"]) else { return "Limit" }
    let unit = window?["timeUnit"] as? String ?? ""
    let minutes = unit.contains("SECOND") ? duration / 60 : duration
    if minutes >= 60 * 24 * 7 { return "Weekly" }
    if minutes >= 60 { return "\(Int(minutes / 60))h" }
    return "\(Int(minutes))m"
}

nonisolated func fetchKimiCodeUsage(_ creds: KimiCodeCredentials) async throws -> ProviderStatus {
    let token = creds.token
    let headers = ["Authorization": "Bearer \(token)", "Accept": "application/json"]
    let base = "https://api.kimi.com/coding/v1"

    let usageJSON = try await httpJSON(URL(string: "\(base)/usages")!, headers: headers)
    let usage = usageJSON as? [String: Any] ?? [:]

    var windows: [UsageWindow] = []
    if let weekly = usage["usage"] as? [String: Any],
       let used = number(weekly["used"]), let limit = number(weekly["limit"]), limit > 0 {
        windows.append(UsageWindow(label: weekly["name"] as? String ?? "Weekly",
                                   usedPercent: (used / limit * 1000).rounded() / 10,
                                   resetsAt: (weekly["resetTime"] ?? weekly["reset_at"]) as? String))
    }
    for entry in usage["limits"] as? [[String: Any]] ?? [] {
        let detail = entry["detail"] as? [String: Any]
        let limit = number(detail?["limit"])
        let remaining = number(detail?["remaining"])
        let used = number(detail?["used"]) ?? (limit.flatMap { l in remaining.map { l - $0 } })
        guard let usedPercent = used.flatMap({ used in limit.flatMap { limit in limit > 0 ? (used / limit * 1000).rounded() / 10 : nil } })
                ?? (limit != nil || remaining != nil ? 0 : nil) else { continue }
        let model = modelLabel(entry, fallback: nil)
        windows.append(UsageWindow(label: model ?? kimiWindowLabel(entry["window"] as? [String: Any]),
                                   usedPercent: usedPercent,
                                   resetsAt: (detail?["resetTime"] ?? detail?["reset_at"]) as? String,
                                   category: model == nil ? "rate" : "model",
                                   limit: limit, remaining: remaining,
                                   unit: detail?["unit"] as? String ?? "requests"))
    }
    if let parallel = usage["parallel"] as? [String: Any], let limit = number(parallel["limit"]) {
        let remaining = number(parallel["remaining"]) ?? limit
        let usedPercent = limit > 0 ? ((limit - remaining) / limit * 1000).rounded() / 10 : 0
        windows.append(UsageWindow(label: "Concurrency", usedPercent: usedPercent, resetsAt: nil,
                                   category: "rate", limit: limit, remaining: remaining,
                                   unit: "concurrent requests"))
    }

    var plan: String?
    if let me = try? await httpJSON(URL(string: "\(base)/me")!, headers: headers) as? [String: Any] {
        plan = me["user_level_name"] as? String
    }

    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription", plan: plan, windows: windows, credits: nil)
}

nonisolated func fetchKimiCodeSubscription() async throws -> ProviderStatus {
    guard var creds = kimiCodeCredentials() else {
        throw ProviderError.http(0, "no Kimi Code credentials found")
    }
    if let expiresAt = creds.expiresAt, expiresAt < Date().timeIntervalSince1970 {
        creds = try await refreshKimiCodeCredentials(creds)
    }
    do {
        return try await fetchKimiCodeUsage(creds)
    } catch ProviderError.http(401, _) {
        creds = try await refreshKimiCodeCredentials(creds)
        return try await fetchKimiCodeUsage(creds)
    }
}

// MARK: - Cursor (editor subscription)

// Cursor stores its session in the editor's state DB. Read-only: query the
// token, call the same dashboard endpoint cursor.com uses.
nonisolated func cursorDBPath() -> URL {
    homeDir("Library", "Application Support", "Cursor", "User", "globalStorage", "state.vscdb")
}

nonisolated func cursorAuthValue(_ key: String) -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    task.arguments = [cursorDBPath().path, "SELECT value FROM ItemTable WHERE key='cursorAuth/\(key)';"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    let deadline = Date().addingTimeInterval(5)
    while task.isRunning && Date() < deadline { usleep(50_000) }
    if task.isRunning {
        task.terminate()
        return nil
    }
    guard task.terminationStatus == 0 else { return nil }
    let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return output?.isEmpty == false ? output : nil
}

nonisolated func cursorAvailable() -> Bool {
    FileManager.default.fileExists(atPath: cursorDBPath().path) && cursorAuthValue("accessToken") != nil
}

nonisolated func fetchCursorSubscription() async throws -> ProviderStatus {
    guard let token = cursorAuthValue("accessToken") else {
        throw ProviderError.http(0, "no Cursor credentials found")
    }
    let membership = cursorAuthValue("stripeMembershipType")
    let json: Any
    do {
        json = try await httpJSON(
            URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")!,
            headers: ["Authorization": "Bearer \(token)", "Accept": "application/json"],
            method: "POST",
            body: Data("{}".utf8))
    } catch ProviderError.http(401, _) {
        throw ProviderError.http(401, "Cursor session expired — open Cursor once to refresh it")
    }
    let data = json as? [String: Any] ?? [:]

    var windows: [UsageWindow] = []
    if let used = number((data["planUsage"] as? [String: Any])?["totalPercentUsed"]) {
        windows.append(UsageWindow(
            label: "Monthly",
            usedPercent: (used * 10).rounded() / 10,
            resetsAt: number(data["billingCycleEnd"]).flatMap { isoFromUnix($0 / 1000) }))
    }

    return ProviderStatus(ok: true, kind: "subscription",
                          plan: membership?.capitalized, windows: windows)
}

// MARK: - Gemini CLI (subscription)

// Gemini CLI stores OAuth credentials in ~/.gemini/oauth_creds.json.
// Read-only: we never mutate Gemini CLI's refresh tokens.
private struct GeminiCliCredentials {
    let accessToken: String
    let expiresAtMs: Double?
}

nonisolated private func geminiCliDirs() -> [URL] {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"], !custom.isEmpty {
        return [URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)]
    }
    return [homeDir(".gemini"), homeDir(".config", "gemini")]
}

nonisolated private func geminiCliCredentials() -> GeminiCliCredentials? {
    if let envToken = ProcessInfo.processInfo.environment["GEMINI_CLI_OAUTH_TOKEN"], !envToken.isEmpty {
        return GeminiCliCredentials(accessToken: envToken, expiresAtMs: nil)
    }
    for dir in geminiCliDirs() {
        if let json = readJSONFile(dir.appendingPathComponent("oauth_creds.json")),
           let token = json["access_token"] as? String, !token.isEmpty {
            let rawExp = number(json["expiry_date"] ?? json["expires_at"])
            let expiresAtMs = rawExp.map { $0 < 1_000_000_000_000 ? $0 * 1000 : $0 }
            return GeminiCliCredentials(accessToken: token, expiresAtMs: expiresAtMs)
        }
    }
    return nil
}

nonisolated private func geminiCliConfiguredProject() -> String? {
    if let envProject = ProcessInfo.processInfo.environment["GOOGLE_CLOUD_PROJECT"], !envProject.isEmpty {
        return envProject
    }
    for dir in geminiCliDirs() {
        if let settings = readJSONFile(dir.appendingPathComponent("settings.json")),
           let project = (settings["googleCloudProject"] as? String) ?? (settings["project"] as? String),
           !project.isEmpty {
            return project
        }
    }
    return nil
}

nonisolated func geminiCliAvailable() -> Bool {
    geminiCliCredentials() != nil
}

nonisolated private func formatGeminiPlan(_ loadData: [String: Any]?) -> String? {
    let tier = (loadData?["paidTier"] as? [String: Any]) ?? (loadData?["currentTier"] as? [String: Any])
    let id = (tier?["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    switch id {
    case "g1-ultra-tier", "google-ai-ultra", "ultra-tier": return "Google AI Ultra"
    case "g1-pro-tier", "google-ai-pro", "pro-tier": return "Google AI Pro"
    case "standard-tier": return "Standard"
    case "free-tier": return "Free"
    default: break
    }
    if let name = (tier?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
        return name
    }
    guard !id.isEmpty else { return nil }
    return id
        .replacingOccurrences(of: "-tier", with: "")
        .replacingOccurrences(of: "-", with: " ")
        .replacingOccurrences(of: "_", with: " ")
        .capitalized
}

nonisolated func fetchGeminiCliSubscription() async throws -> ProviderStatus {
    let expiredMessage = "Gemini CLI session expired — run `gemini` once to refresh it"
    guard let creds = geminiCliCredentials() else {
        throw ProviderError.http(0, "no Gemini CLI credentials found")
    }
    if let expiresAtMs = creds.expiresAtMs, expiresAtMs < Date().timeIntervalSince1970 * 1000 {
        throw ProviderError.http(401, expiredMessage)
    }

    let base = "https://cloudcode-pa.googleapis.com"
    let configuredProject = geminiCliConfiguredProject()
    var baseHeaders = [
        "Authorization": "Bearer \(creds.accessToken)",
        "Accept": "application/json",
    ]
    if let configuredProject { baseHeaders["x-goog-user-project"] = configuredProject }

    var loadBody: [String: Any] = [
        "metadata": [
            "ideType": "IDE_UNSPECIFIED",
            "platform": "PLATFORM_UNSPECIFIED",
            "pluginType": "GEMINI",
        ],
    ]
    if let configuredProject { loadBody["cloudaicompanionProject"] = configuredProject }

    var loadData: [String: Any]?
    do {
        let raw = try await httpJSON(
            URL(string: "\(base)/v1internal:loadCodeAssist")!,
            headers: baseHeaders,
            method: "POST",
            body: try JSONSerialization.data(withJSONObject: loadBody))
        loadData = raw as? [String: Any]
    } catch ProviderError.http(401, _) {
        throw ProviderError.http(401, expiredMessage)
    } catch ProviderError.http(403, _) {
        throw ProviderError.http(403, "Gemini CLI project access denied — set GOOGLE_CLOUD_PROJECT or run `gemini` once to refresh")
    } catch {
        loadData = nil
    }

    let projectId: String? =
        ((loadData?["cloudaicompanionProject"] as? [String: Any])?["id"] as? String)
        ?? (loadData?["cloudaicompanionProject"] as? String)
        ?? configuredProject

    var quotaHeaders = [
        "Authorization": "Bearer \(creds.accessToken)",
        "Accept": "application/json",
    ]
    if let projectId { quotaHeaders["x-goog-user-project"] = projectId }
    let quotaBodyObj: [String: Any] = projectId.map { ["project": $0] } ?? [:]

    let quotaJSON: Any
    do {
        quotaJSON = try await httpJSON(
            URL(string: "\(base)/v1internal:retrieveUserQuota")!,
            headers: quotaHeaders,
            method: "POST",
            body: try JSONSerialization.data(withJSONObject: quotaBodyObj))
    } catch ProviderError.http(401, _) {
        throw ProviderError.http(401, expiredMessage)
    } catch ProviderError.http(403, _) {
        throw ProviderError.http(403, "Gemini CLI quota access denied — set GOOGLE_CLOUD_PROJECT or enable cloudaicompanion.googleapis.com")
    }

    let quotaData = quotaJSON as? [String: Any] ?? [:]
    var byModel: [String: UsageWindow] = [:]
    var modelOrder: [String] = []
    for bucket in quotaData["buckets"] as? [[String: Any]] ?? [] {
        guard let remaining = number(bucket["remainingFraction"]) else { continue }
        let clamped = min(1.0, max(0.0, remaining))
        let usedPercent = ((1.0 - clamped) * 1000.0).rounded() / 10.0
        let model = ((bucket["modelId"] as? String) ?? (bucket["model"] as? String) ?? "Gemini")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resetsAt = (bucket["resetTime"] as? String) ?? (bucket["reset_time"] as? String)
        if byModel[model] == nil { modelOrder.append(model) }
        if let existing = byModel[model], (existing.usedPercent ?? 0) >= usedPercent {
            continue
        }
        byModel[model] = UsageWindow(label: model, usedPercent: usedPercent, resetsAt: resetsAt, category: "model")
    }

    let windows = modelOrder.compactMap { byModel[$0] }
    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription", plan: formatGeminiPlan(loadData),
                          windows: windows, credits: nil)
}

// MARK: - Antigravity CLI (statusLine hook snapshot)

nonisolated private func antigravitySnapshotURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["SAGE_ANTIGRAVITY_SNAPSHOT"], !custom.isEmpty {
        return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
    }
    return homeDir(".sage", "antigravity.json")
}

nonisolated func antigravityAvailable() -> Bool {
    FileManager.default.fileExists(atPath: antigravitySnapshotURL().path)
}

nonisolated private func formatAntigravityBucketLabel(_ bucketId: String) -> String {
    let tokens = bucketId
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .split(whereSeparator: { $0 == "-" || $0 == "_" })
        .map(String.init)
        .filter { !$0.isEmpty }
    guard !tokens.isEmpty else { return "Quota" }
    let upper = Set(["gpt", "ai", "3p", "oss"])
    var out: [String] = []
    var i = 0
    while i < tokens.count {
        let raw = tokens[i]
        let lower = raw.lowercased()
        if lower == "five", i + 1 < tokens.count, tokens[i + 1].lowercased() == "hour" {
            out.append("(5h)")
            i += 2
            continue
        }
        if lower.range(of: #"^\d+[hm]$"#, options: .regularExpression) != nil {
            out.append("(\(lower))")
        } else if upper.contains(lower) {
            out.append(lower.uppercased())
        } else {
            out.append(raw.prefix(1).uppercased() + raw.dropFirst())
        }
        i += 1
    }
    return out.joined(separator: " ")
}

nonisolated func fetchAntigravitySubscription() async throws -> ProviderStatus {
    let url = antigravitySnapshotURL()
    guard let snapshot = readJSONFile(url) else {
        throw ProviderError.http(0, "no Antigravity quota snapshot yet — run `sage hook install antigravity` and open `agy` once")
    }
    let updatedAt = snapshot["updatedAt"] as? String
    let iso = ISO8601DateFormatter()
    let isoFrac = ISO8601DateFormatter()
    isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let updatedDate = updatedAt.flatMap { isoFrac.date(from: $0) ?? iso.date(from: $0) }

    var windows: [UsageWindow] = []
    let quota = snapshot["quota"] as? [String: Any] ?? [:]
    for bucketId in quota.keys.sorted() {
        guard let entry = quota[bucketId] as? [String: Any] else { continue }
        if (entry["disabled"] as? Bool) == true { continue }

        var resetsAt = (entry["reset_time"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if resetsAt == nil, let secs = number(entry["reset_in_seconds"]), secs > 0, let updatedDate {
            resetsAt = iso.string(from: updatedDate.addingTimeInterval(secs))
        }
        let label = formatAntigravityBucketLabel(bucketId)
        if let frac = number(entry["remaining_fraction"]) {
            let clamped = min(1.0, max(0.0, frac))
            let usedPercent = ((1.0 - clamped) * 1000.0).rounded() / 10.0
            windows.append(UsageWindow(label: label, usedPercent: usedPercent, resetsAt: resetsAt))
        } else if let amount = number(entry["remaining_amount"]) {
            windows.append(UsageWindow(
                label: label,
                usedPercent: 0,
                resetsAt: resetsAt,
                category: "rate",
                limit: nil,
                remaining: amount,
                unit: "remaining"))
        }
    }

    return ProviderStatus(
        ok: true,
        usageAvailable: true,
        usage: nil,
        note: updatedAt.map { "from agy statusLine (\($0))" },
        error: nil,
        fetchedAt: nil,
        kind: "subscription",
        plan: snapshot["planTier"] as? String,
        windows: windows,
        credits: nil)
}

// MARK: - Window ordering (main quota first: weekly/monthly → session/rate-limit → other)

nonisolated func windowRank(_ label: String) -> Int {
    let l = label.lowercased()
    if l.contains("week") || l.contains("month") || l.contains("billing") { return 0 }
    if l.contains("session") || l.contains("rate limit") { return 1 }
    return 2
}

nonisolated func sortWindows(_ windows: [UsageWindow]?) -> [UsageWindow] {
    (windows ?? []).sorted { windowRank($0.label) < windowRank($1.label) }
}
