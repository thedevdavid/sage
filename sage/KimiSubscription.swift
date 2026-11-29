//
//  KimiSubscription.swift
//  sage
//
//  Kimi Code subscription tracking with lockfile-coordinated OAuth token
//  rotation matching cli/src/subscriptions/kimi-auth.js.
//

import Foundation
import Darwin

struct KimiCodeCredentials {
    let token: String
    let refreshToken: String?
    let expiresAt: Date?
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
            return KimiCodeCredentials(
                token: token,
                refreshToken: creds["refresh_token"] as? String,
                expiresAt: number(creds["expires_at"]).map { Date(timeIntervalSince1970: $0) },
                path: path)
        }
    }
    return nil
}

nonisolated func kimiCodeAvailable() -> Bool {
    kimiCodeCredentials() != nil
}

nonisolated private func kimiCodeIdentity() -> (version: String, deviceID: String?) {
    let install = readJSONFile(homeDir(".kimi-code", "updates", "install.json"))
    let version = ((install?["lastSuccess"] as? [String: Any])?["version"] as? String) ?? "unknown"
    let deviceID = try? String(contentsOf: homeDir(".kimi-code", "device_id"), encoding: .utf8)
    let trimmedDeviceID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (version, trimmedDeviceID.flatMap { $0.isEmpty ? nil : $0 })
}

nonisolated private func withKimiRefreshLock<T>(for credentialsPath: URL, _ work: () async throws -> T) async throws -> T {
    let credDir = credentialsPath.deletingLastPathComponent()
    let home = credDir.lastPathComponent == "credentials" ? credDir.deletingLastPathComponent() : credDir
    let lockDir = home.appendingPathComponent("oauth")
    let lockPath = lockDir.appendingPathComponent("kimi-code.lock")
    let fm = FileManager.default
    try fm.createDirectory(at: lockDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let deadline = Date().addingTimeInterval(5)
    while true {
        do {
            try fm.createDirectory(at: lockPath, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            break
        } catch let error as NSError where (error.code == NSFileWriteFileExistsError || error.code == Int(EEXIST)) && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        } catch {
            throw ProviderError.message("Kimi Code refresh is already in progress")
        }
    }
    defer { try? fm.removeItem(at: lockPath) }
    return try await work()
}

nonisolated private func refreshKimiCodeCredentials(_ credentials: KimiCodeCredentials) async throws -> KimiCodeCredentials {
    guard let path = credentials.path, credentials.refreshToken != nil else {
        throw ProviderError.auth("Kimi Code session expired — sign in to Kimi Code once to refresh it")
    }
    return try await withKimiRefreshLock(for: path) {
        let now = Date()
        var current = credentials
        // Re-read after acquiring the lock so we reuse a token freshly rotated by the CLI.
        if let latest = readJSONFile(path), let latestToken = latest["access_token"] as? String, !latestToken.isEmpty {
            let latestExp = number(latest["expires_at"]).map { Date(timeIntervalSince1970: $0) }
            if let latestExp, latestExp > now.addingTimeInterval(30) {
                return KimiCodeCredentials(
                    token: latestToken,
                    refreshToken: latest["refresh_token"] as? String ?? current.refreshToken,
                    expiresAt: latestExp,
                    path: path)
            }
            current = KimiCodeCredentials(
                token: latestToken,
                refreshToken: latest["refresh_token"] as? String ?? current.refreshToken,
                expiresAt: latestExp,
                path: path)
        }
        guard let refreshToken = current.refreshToken, !refreshToken.isEmpty else {
            throw ProviderError.auth("Kimi Code session expired — sign in to Kimi Code once to refresh it")
        }

        let env = ProcessInfo.processInfo.environment
        let oauthHost = (env["KIMI_CODE_OAUTH_HOST"]?.isEmpty == false ? env["KIMI_CODE_OAUTH_HOST"] : nil)
            ?? (env["KIMI_OAUTH_HOST"]?.isEmpty == false ? env["KIMI_OAUTH_HOST"] : nil)
            ?? "https://auth.kimi.com"
        let trimmedHost = oauthHost.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let tokenURL = URL(string: "\(trimmedHost)/api/oauth/token") else {
            throw ProviderError.message("invalid Kimi OAuth host")
        }

        let identity = kimiCodeIdentity()
        var headers = [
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
            ("client_id", "17e5f671-d194-4dfb-9706-5516cb48c098"),
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
        ])
        let response = try await httpJSONObject(tokenURL, headers: headers,
                                                method: "POST", body: body, contentType: "application/x-www-form-urlencoded")
        guard let accessToken = response["access_token"] as? String,
              !accessToken.isEmpty, let expiresIn = number(response["expires_in"]), expiresIn > 0 else {
            throw ProviderError.message("Kimi Code token refresh response was incomplete")
        }
        let nextRefreshToken = (response["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? refreshToken
        let nextExpiresAt = Date().addingTimeInterval(expiresIn)
        var updated = readJSONFile(path) ?? [:]
        updated["access_token"] = accessToken
        updated["refresh_token"] = nextRefreshToken
        updated["expires_at"] = Int(nextExpiresAt.timeIntervalSince1970)
        updated["expires_in"] = expiresIn
        updated["scope"] = response["scope"] ?? updated["scope"] ?? "kimi-code"
        updated["token_type"] = response["token_type"] ?? updated["token_type"] ?? "Bearer"
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
        try writePrivateFile(data, to: path)
        return KimiCodeCredentials(
            token: accessToken,
            refreshToken: nextRefreshToken,
            expiresAt: nextExpiresAt,
            path: path)
    }
}

nonisolated private func kimiWindowLabel(_ window: [String: Any]?) -> String {
    guard let duration = number(window?["duration"]) else { return "Limit" }
    let unit = window?["timeUnit"] as? String ?? ""
    let minutes = unit.contains("SECOND") ? duration / 60 : duration
    if minutes >= 60 * 24 * 7 { return "Weekly" }
    if minutes >= 60 { return "\(Int(minutes / 60))h" }
    return "\(Int(minutes))m"
}

nonisolated private func fetchKimiCodeUsage(_ creds: KimiCodeCredentials) async throws -> ProviderStatus {
    let headers = ["Authorization": "Bearer \(creds.token)", "Accept": "application/json"]
    let base = "https://api.kimi.com/coding/v1"

    let usage = try await httpJSONObject(URL(string: "\(base)/usages")!, headers: headers)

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
        let usedPercent = used.flatMap { u in limit.flatMap { l in l > 0 ? (u / l * 1000).rounded() / 10 : nil } }
        guard usedPercent != nil || limit != nil || remaining != nil else { continue }
        let model = modelLabel(entry, fallback: nil)
        windows.append(UsageWindow(label: model ?? kimiWindowLabel(entry["window"] as? [String: Any]),
                                   usedPercent: usedPercent,
                                   resetsAt: (detail?["resetTime"] ?? detail?["reset_at"]) as? String,
                                   category: model == nil ? .rate : .model,
                                   limit: limit, remaining: remaining,
                                   unit: detail?["unit"] as? String ?? "requests"))
    }
    if let parallel = usage["parallel"] as? [String: Any], let limit = number(parallel["limit"]) {
        let remaining = number(parallel["remaining"])
        let usedPercent = remaining.flatMap { r in limit > 0 ? ((limit - r) / limit * 1000).rounded() / 10 : nil }
        windows.append(UsageWindow(label: "Concurrency", usedPercent: usedPercent, resetsAt: nil,
                                   category: .rate, limit: limit, remaining: remaining,
                                   unit: "concurrent requests"))
    }

    var plan: String?
    if let me = try? await httpJSONObject(URL(string: "\(base)/me")!, headers: headers) {
        plan = me["user_level_name"] as? String
    }

    return ProviderStatus(ok: true, usageAvailable: true, usage: nil, note: nil, error: nil,
                          fetchedAt: nil, kind: "subscription", plan: plan, windows: windows, credits: nil)
}

nonisolated func fetchKimiCodeSubscription() async throws -> ProviderStatus {
    guard var creds = kimiCodeCredentials() else {
        throw ProviderError.auth("no Kimi Code credentials found")
    }
    if let expiresAt = creds.expiresAt, expiresAt < Date() {
        creds = try await refreshKimiCodeCredentials(creds)
    }
    do {
        return try await fetchKimiCodeUsage(creds)
    } catch ProviderError.http(401, _) {
        creds = try await refreshKimiCodeCredentials(creds)
        return try await fetchKimiCodeUsage(creds)
    }
}
