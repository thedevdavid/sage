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

nonisolated func parseClaudeDesktopUsage(_ data: [String: Any], organization: [String: Any]?) -> ProviderStatus {
    var windows: [UsageWindow] = []
    for (key, label) in [("five_hour", "Session (5h)"), ("seven_day", "Weekly (all models)"),
                         ("seven_day_opus", "Weekly (Opus)"), ("seven_day_sonnet", "Weekly (Sonnet)")] {
        if let window = data[key] as? [String: Any], let used = number(window["utilization"]) {
            windows.append(UsageWindow(label: label, usedPercent: used, resetsAt: window["resets_at"] as? String))
        }
    }
    if windows.isEmpty {
        for limit in data["limits"] as? [[String: Any]] ?? [] {
            if let used = number(limit["percent"]) {
                windows.append(UsageWindow(label: limit["kind"] as? String ?? "Limit",
                                           usedPercent: used, resetsAt: limit["resets_at"] as? String))
            }
        }
    }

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

    var windows: [UsageWindow] = []
    for (key, label) in [("five_hour", "Session (5h)"), ("seven_day", "Weekly (all models)"),
                         ("seven_day_opus", "Weekly (Opus)"), ("seven_day_sonnet", "Weekly (Sonnet)")] {
        if let w = data[key] as? [String: Any], let used = number(w["utilization"]) {
            windows.append(UsageWindow(label: label, usedPercent: used, resetsAt: w["resets_at"] as? String))
        }
    }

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
        if let w = codexWindow(rl?["secondary_window"] as? [String: Any] ?? rl?["primary_window"] as? [String: Any],
                               label: extra["limit_name"] as? String) {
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

nonisolated func kimiCodeToken() -> String? {
    kimiCodeCredentials()?.token
}

nonisolated func kimiCodeAvailable() -> Bool {
    kimiCodeToken() != nil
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
    guard let duration = number(window?["duration"]) else { return "Rate limit" }
    let unit = window?["timeUnit"] as? String ?? ""
    let minutes = unit.contains("SECOND") ? duration / 60 : duration
    if minutes >= 60 * 24 * 7 { return "Weekly rate limit" }
    if minutes >= 60 { return "\(Int(minutes / 60))h rate limit" }
    return "\(Int(minutes))m rate limit"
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
        if let used = number(detail?["used"]), let limit = number(detail?["limit"]), limit > 0 {
            windows.append(UsageWindow(label: kimiWindowLabel(entry["window"] as? [String: Any]),
                                       usedPercent: (used / limit * 1000).rounded() / 10,
                                       resetsAt: (detail?["resetTime"] ?? detail?["reset_at"]) as? String))
        }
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
