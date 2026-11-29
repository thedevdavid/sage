//
//  Subscriptions.swift
//  sage
//
//  Subscription fetchers (Codex, Cursor, Gemini CLI, Antigravity).
//

import Foundation

// MARK: - Codex (ChatGPT Plus/Pro)

nonisolated private let codexExpired = "Codex session expired — run any codex command once to refresh it"

nonisolated private func windowLabel(seconds: Any?) -> String {
    guard let s = number(seconds) else { return "Limit" }
    if s >= 604800 { return "Weekly" }
    if s >= 86400 { return "\(Int(s / 86400))d window" }
    if s >= 3600 { return "Session (\(Int(s / 3600))h)" }
    return "\(Int(s / 60))m window"
}

nonisolated private func codexTokens() -> [String: Any]? {
    let base = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? homeDir(".codex")
    guard let auth = readJSONFile(base.appendingPathComponent("auth.json")),
          let tokens = auth["tokens"] as? [String: Any], tokens["access_token"] != nil else { return nil }
    return tokens
}

nonisolated func codexAvailable() -> Bool {
    codexTokens() != nil
}

nonisolated private func codexWindow(_ w: [String: Any]?, label: String?) -> UsageWindow? {
    guard let w, let used = number(w["used_percent"]) else { return nil }
    return UsageWindow(label: label ?? windowLabel(seconds: w["limit_window_seconds"]),
                       usedPercent: used, resetsAt: isoFromUnix(w["reset_at"]))
}

nonisolated private func jwtExpiration(_ token: String) -> Date? {
    let parts = token.split(separator: ".")
    guard parts.count > 1 else { return nil }
    var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while base64.count % 4 != 0 { base64 += "=" }
    guard let data = Data(base64Encoded: base64),
          let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let exp = number(payload["exp"]) else { return nil }
    return Date(timeIntervalSince1970: exp)
}

nonisolated func fetchCodexSubscription() async throws -> ProviderStatus {
    guard let tokens = codexTokens(), let token = tokens["access_token"] as? String else {
        throw ProviderError.auth("no Codex credentials found")
    }
    if let exp = jwtExpiration(token), exp < Date() {
        throw ProviderError.auth(codexExpired)
    }
    var headers = ["Authorization": "Bearer \(token)",
                   "Accept": "application/json",
                   "User-Agent": "codex_cli_rs/0.50.0 (sage)"]
    if let accountId = tokens["account_id"] as? String { headers["ChatGPT-Account-Id"] = accountId }
    let data: [String: Any]
    do {
        data = try await httpJSONObject(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: headers)
    } catch ProviderError.http(401, _) {
        throw ProviderError.auth(codexExpired)
    }

    let rateLimit = data["rate_limit"] as? [String: Any]
    var windows: [UsageWindow] = []
    if let w = codexWindow(rateLimit?["primary_window"] as? [String: Any], label: nil) { windows.append(w) }
    if let w = codexWindow(rateLimit?["secondary_window"] as? [String: Any], label: nil) { windows.append(w) }
    for extra in data["additional_rate_limits"] as? [[String: Any]] ?? [] {
        let rl = extra["rate_limit"] as? [String: Any]
        if var w = codexWindow(rl?["secondary_window"] as? [String: Any] ?? rl?["primary_window"] as? [String: Any],
                               label: extra["limit_name"] as? String) {
            let model = extra["model_name"] as? String ?? (extra["model"] as? [String: Any])?["display_name"] as? String ?? extra["limit_name"] as? String
            w.category = model != nil ? .model : .rate
            windows.append(w)
        }
    }

    var credits: CreditsInfo?
    if let c = data["credits"] as? [String: Any], c["has_credits"] as? Bool == true {
        credits = CreditsInfo(balance: jsonString(c["balance"]),
                              used: nil, limit: nil, currency: "USD")
    }

    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription",
                          plan: (data["plan_type"] as? String)?.capitalized,
                          windows: windows, credits: credits)
}

// MARK: - Cursor (editor subscription)

nonisolated private func cursorDBPath() -> URL {
    homeDir("Library", "Application Support", "Cursor", "User", "globalStorage", "state.vscdb")
}

nonisolated private func cursorAuthValue(_ key: String) -> String? {
    guard let data = commandOutput("/usr/bin/sqlite3", arguments: [
        "-readonly", cursorDBPath().path, "SELECT value FROM ItemTable WHERE key='cursorAuth/\(key)';",
    ]) else { return nil }
    let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return output?.isEmpty == false ? output : nil
}

nonisolated func cursorAvailable() -> Bool {
    FileManager.default.fileExists(atPath: cursorDBPath().path) && cursorAuthValue("accessToken") != nil
}

nonisolated func fetchCursorSubscription() async throws -> ProviderStatus {
    guard let token = cursorAuthValue("accessToken") else {
        throw ProviderError.auth("no Cursor credentials found")
    }
    let membership = cursorAuthValue("stripeMembershipType")
    let data: [String: Any]
    do {
        data = try await httpJSONObject(
            URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")!,
            headers: ["Authorization": "Bearer \(token)", "Accept": "application/json"],
            method: "POST",
            body: Data("{}".utf8))
    } catch ProviderError.http(401, _) {
        throw ProviderError.auth("Cursor session expired — open Cursor once to refresh it")
    }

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

private struct GeminiCliCredentials {
    let accessToken: String
    let expiresAt: Date?
}

nonisolated private func geminiCliDirs() -> [URL] {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"], !custom.isEmpty {
        return [URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)]
    }
    return [homeDir(".gemini"), homeDir(".config", "gemini")]
}

nonisolated private func geminiCliCredentials() -> GeminiCliCredentials? {
    if let envToken = ProcessInfo.processInfo.environment["GEMINI_CLI_OAUTH_TOKEN"], !envToken.isEmpty {
        return GeminiCliCredentials(accessToken: envToken, expiresAt: nil)
    }
    for dir in geminiCliDirs() {
        if let json = readJSONFile(dir.appendingPathComponent("oauth_creds.json")),
           let token = json["access_token"] as? String, !token.isEmpty {
            let rawExp = number(json["expiry_date"] ?? json["expires_at"])
            let expiresAt = rawExp.map { exp -> Date in
                let seconds = exp >= 1_000_000_000_000 ? exp / 1000 : exp
                return Date(timeIntervalSince1970: seconds)
            }
            return GeminiCliCredentials(accessToken: token, expiresAt: expiresAt)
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
        throw ProviderError.auth("no Gemini CLI credentials found")
    }
    if let expiresAt = creds.expiresAt, expiresAt < Date() {
        throw ProviderError.auth(expiredMessage)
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
        loadData = try await httpJSONObject(
            URL(string: "\(base)/v1internal:loadCodeAssist")!,
            headers: baseHeaders,
            method: "POST",
            body: try JSONSerialization.data(withJSONObject: loadBody))
    } catch ProviderError.http(401, _) {
        throw ProviderError.auth(expiredMessage)
    } catch ProviderError.http(403, _) {
        throw ProviderError.auth("Gemini CLI project access denied — set GOOGLE_CLOUD_PROJECT or run `gemini` once to refresh")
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

    let quotaData: [String: Any]
    do {
        quotaData = try await httpJSONObject(
            URL(string: "\(base)/v1internal:retrieveUserQuota")!,
            headers: quotaHeaders,
            method: "POST",
            body: try JSONSerialization.data(withJSONObject: quotaBodyObj))
    } catch ProviderError.http(401, _) {
        throw ProviderError.auth(expiredMessage)
    } catch ProviderError.http(403, _) {
        throw ProviderError.auth("Gemini CLI quota access denied — set GOOGLE_CLOUD_PROJECT or enable cloudaicompanion.googleapis.com")
    }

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
        byModel[model] = UsageWindow(label: model, usedPercent: usedPercent, resetsAt: resetsAt, category: .model)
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
        throw ProviderError.message("no Antigravity quota snapshot yet — run `sage hook install antigravity` and open `agy` once")
    }
    let updatedAt = snapshot["updatedAt"] as? String
    let updatedDate = updatedAt.flatMap(parseISO8601)

    var windows: [UsageWindow] = []
    let quota = snapshot["quota"] as? [String: Any] ?? [:]
    for bucketId in quota.keys.sorted() {
        guard let entry = quota[bucketId] as? [String: Any] else { continue }
        if (entry["disabled"] as? Bool) == true { continue }

        var resetsAt = (entry["reset_time"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if resetsAt == nil, let secs = number(entry["reset_in_seconds"]), secs > 0, let updatedDate {
            resetsAt = formatISO8601(updatedDate.addingTimeInterval(secs))
        }
        let label = formatAntigravityBucketLabel(bucketId)
        if let frac = number(entry["remaining_fraction"]) {
            let clamped = min(1.0, max(0.0, frac))
            let usedPercent = ((1.0 - clamped) * 1000.0).rounded() / 10.0
            windows.append(UsageWindow(label: label, usedPercent: usedPercent, resetsAt: resetsAt))
        } else if let amount = number(entry["remaining_amount"]) {
            windows.append(UsageWindow(
                label: label,
                usedPercent: nil,
                resetsAt: resetsAt,
                category: .rate,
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
