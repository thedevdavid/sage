//
//  Subscriptions.swift
//  sage
//
//  Subscription usage (Claude Max, ChatGPT/Codex, Kimi Code), auto-detected
//  from the CLIs installed on this Mac. Read-only: we never refresh tokens.
//

import Foundation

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
    claudeCredentials() != nil
}

nonisolated func fetchClaudeSubscription() async throws -> ProviderStatus {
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
                   "User-Agent": "codex_cli_rs/0.50.0 (sage-usage)"]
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

nonisolated func kimiCodeCredentials() -> (token: String, expiresAt: Double?)? {
    if let env = ProcessInfo.processInfo.environment["KIMI_CODE_API_KEY"], !env.isEmpty { return (env, nil) }
    for dir in [".kimi-code", ".kimi"] {
        if let creds = readJSONFile(homeDir(dir, "credentials", "kimi-code.json")),
           let token = creds["access_token"] as? String {
            return (token, number(creds["expires_at"]))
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

nonisolated func kimiWindowLabel(_ window: [String: Any]?) -> String {
    guard let duration = number(window?["duration"]) else { return "Rate limit" }
    let unit = window?["timeUnit"] as? String ?? ""
    let minutes = unit.contains("SECOND") ? duration / 60 : duration
    if minutes >= 60 * 24 * 7 { return "Weekly rate limit" }
    if minutes >= 60 { return "\(Int(minutes / 60))h rate limit" }
    return "\(Int(minutes))m rate limit"
}

nonisolated func fetchKimiCodeSubscription() async throws -> ProviderStatus {
    guard let creds = kimiCodeCredentials() else {
        throw ProviderError.http(0, "no Kimi Code credentials found")
    }
    if let expiresAt = creds.expiresAt, expiresAt < Date().timeIntervalSince1970 {
        throw ProviderError.http(401, "Kimi Code session expired (tokens last ~1h) — run any kimi command once to refresh it")
    }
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

    // Membership tier (tolerate failure — usage matters more).
    var plan: String?
    if let me = try? await httpJSON(URL(string: "\(base)/me")!, headers: headers) as? [String: Any] {
        plan = me["user_level_name"] as? String
    }

    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription", plan: plan, windows: windows, credits: nil)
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
