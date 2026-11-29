//
//  SageStore.swift
//  sage
//
//  Local state: reads ~/.sage/config.json (written by the sage CLI),
//  fetches provider usage, and mirrors the CLI's ~/.sage/cache.json schema.
//

import Foundation
import Security

// MARK: - Config & cache models (must match the CLI's JSON schema)

struct SageConfig: Codable {
    var cycleResetDay: Int = 1
    var providers: [String: ProviderKeys] = [:]
}

struct ProviderKeys: Codable {
    var apiKey: String? = nil
    var adminKey: String? = nil
    var projectId: String? = nil
    var billingTable: String? = nil
    var serviceAccountPath: String? = nil
    var useAdc: Bool? = nil
}

struct UsageInfo: Codable {
    var spent: Double? = nil
    var balance: Double? = nil
    var voucherBalance: Double? = nil
    var cashBalance: Double? = nil
    var requests: Double? = nil
    var currency: String? = nil
}

struct UsageWindow: Codable {
    var label: String
    var usedPercent: Double?
    var resetsAt: String?
    var category: String? = nil
    var limit: Double? = nil
    var remaining: Double? = nil
    var unit: String? = nil
}

struct CreditsInfo: Codable {
    var balance: String?
    var used: String?
    var limit: String?
    var currency: String?

    nonisolated init(balance: String?, used: String?, limit: String?, currency: String?) {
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

struct ProviderStatus: Codable {
    var ok: Bool
    var usageAvailable: Bool? = nil
    var usage: UsageInfo? = nil
    var quotas: [UsageWindow]? = nil
    var note: String? = nil
    var error: String? = nil
    var fetchedAt: String? = nil
    // subscription-only fields
    var kind: String? = nil
    var plan: String? = nil
    var windows: [UsageWindow]? = nil
    var credits: CreditsInfo? = nil
}

struct SageCache: Codable {
    var api: [String: ProviderStatus]?
    var subscriptions: [String: ProviderStatus]?
}

// MARK: - Billing cycle (same math as the CLI)

struct Cycle {
    let start: Date
    let end: Date
}

enum CycleMath {
    static func current(resetDay: Int, now: Date = Date(), calendar: Calendar = .current) -> Cycle {
        func resetDate(year: Int, month: Int) -> Date {
            let range = calendar.range(of: .day, in: .month, for: calendar.date(from: DateComponents(year: year, month: month))!)!
            return calendar.date(from: DateComponents(year: year, month: month, day: min(resetDay, range.count)))!
        }
        let today = calendar.startOfDay(for: now)
        var comps = calendar.dateComponents([.year, .month], from: today)
        var start = resetDate(year: comps.year!, month: comps.month!)
        if today < start {
            let prev = calendar.date(byAdding: .month, value: -1, to: today)!
            comps = calendar.dateComponents([.year, .month], from: prev)
            start = resetDate(year: comps.year!, month: comps.month!)
        }
        let nextMonth = calendar.date(byAdding: .month, value: 1, to: start)!
        let nextComps = calendar.dateComponents([.year, .month], from: nextMonth)
        let end = resetDate(year: nextComps.year!, month: nextComps.month!)
        return Cycle(start: start, end: end)
    }
}

// MARK: - Provider fetching

enum ProviderError: LocalizedError {
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .http(let code, let message): "\(code): \(message)"
        }
    }
}

nonisolated func httpJSON(_ url: URL, headers: [String: String], method: String = "GET", body: Data? = nil,
                          contentType: String = "application/json") async throws -> Any {
    var request = URLRequest(url: url, timeoutInterval: 10)
    request.httpMethod = method
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    if let body {
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let json = try? JSONSerialization.jsonObject(with: data)
    guard (200..<300).contains(status) else {
        let message = ((json as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
            ?? HTTPURLResponse.localizedString(forStatusCode: status)
        throw ProviderError.http(status, message)
    }
    return json ?? [:]
}

// Sum numeric values out of time-bucketed cost responses
// (OpenAI /organization/costs, Anthropic /organizations/cost_report).
nonisolated func sumCostBuckets(_ json: Any, value: ([String: Any]) -> Double?) -> Double {
    var total = 0.0
    for bucket in (json as? [String: Any])?["data"] as? [[String: Any]] ?? [] {
        for result in bucket["results"] as? [[String: Any]] ?? [] {
            if let v = value(result) { total += v }
        }
    }
    return (total * 100).rounded() / 100
}

nonisolated func fetchOpenAI(_ keys: ProviderKeys, cycle: Cycle) async throws -> ProviderStatus {
    if let apiKey = keys.apiKey {
        _ = try await httpJSON(URL(string: "https://api.openai.com/v1/models")!,
                               headers: ["Authorization": "Bearer \(apiKey)"])
    }
    guard let adminKey = keys.adminKey else {
        return ProviderStatus(ok: true, usageAvailable: false, usage: nil,
                              note: "key valid · admin key needed for spend", error: nil, fetchedAt: nil)
    }
    let start = Int(cycle.start.timeIntervalSince1970)
    let end = Int(cycle.end.timeIntervalSince1970)
    let url = URL(string: "https://api.openai.com/v1/organization/costs?start_time=\(start)&end_time=\(end)&bucket_width=1d&limit=31")!
    let json = try await httpJSON(url, headers: ["Authorization": "Bearer \(adminKey)"])
    let spent = sumCostBuckets(json) { number(($0["amount"] as? [String: Any])?["value"]) }
    let currency = (((json as? [String: Any])?["data"] as? [[String: Any]])?.first?["results"] as? [[String: Any]])?
        .first.flatMap { ($0["amount"] as? [String: Any])?["currency"] as? String } ?? "USD"
    return ProviderStatus(ok: true, usageAvailable: true,
                          usage: UsageInfo(spent: spent, balance: nil, voucherBalance: nil, cashBalance: nil, currency: currency),
                          note: nil, error: nil, fetchedAt: nil)
}

nonisolated func fetchAnthropic(_ keys: ProviderKeys, cycle: Cycle) async throws -> ProviderStatus {
    func headers(_ key: String) -> [String: String] {
        ["x-api-key": key, "anthropic-version": "2023-06-01"]
    }
    if let apiKey = keys.apiKey {
        _ = try await httpJSON(URL(string: "https://api.anthropic.com/v1/models")!, headers: headers(apiKey))
    }
    guard let adminKey = keys.adminKey else {
        return ProviderStatus(ok: true, usageAvailable: false, usage: nil,
                              note: "key valid · admin key needed for spend", error: nil, fetchedAt: nil)
    }
    let formatter = ISO8601DateFormatter()
    var query = URLComponents(string: "https://api.anthropic.com/v1/organizations/cost_report")!
    query.queryItems = [
        URLQueryItem(name: "starting_at", value: formatter.string(from: cycle.start)),
        URLQueryItem(name: "ending_at", value: formatter.string(from: cycle.end)),
    ]
    let json = try await httpJSON(query.url!, headers: headers(adminKey))
    return ProviderStatus(ok: true, usageAvailable: true,
                          usage: UsageInfo(spent: sumCostBuckets(json) { number($0["cost_usd"]) },
                                           balance: nil, voucherBalance: nil, cashBalance: nil, currency: "USD"),
                          note: nil, error: nil, fetchedAt: nil)
}

nonisolated func fetchKimi(_ keys: ProviderKeys) async throws -> ProviderStatus {
    let json = try await httpJSON(URL(string: "https://api.moonshot.ai/v1/users/me/balance")!,
                                  headers: ["Authorization": "Bearer \(keys.apiKey ?? "")"])
    let dict = ((json as? [String: Any])?["data"] as? [String: Any]) ?? (json as? [String: Any]) ?? [:]
    return ProviderStatus(ok: true, usageAvailable: true,
                          usage: UsageInfo(spent: nil, balance: number(dict["available_balance"]),
                                           voucherBalance: number(dict["voucher_balance"]), cashBalance: number(dict["cash_balance"]),
                                           currency: dict["currency"] as? String ?? "CNY"),
                          note: "balance-based · no per-cycle spend API", error: nil, fetchedAt: nil)
}

// MARK: - Google Gemini API & GCP auth (zero external dependencies)

private struct GoogleAccessToken {
    let accessToken: String
    let quotaProjectId: String?
    let projectId: String?
}

nonisolated private func base64url(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

nonisolated private func formEncode(_ pairs: [(String, String)]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let body = pairs.map { key, value in
        let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
        let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(body.utf8)
}

nonisolated private func importPEMPrivateKey(_ pem: String) throws -> SecKey {
    var format = SecExternalFormat.formatPEMSequence
    var itemType = SecExternalItemType.itemTypePrivateKey
    var items: CFArray?
    let status = SecItemImport(Data(pem.utf8) as CFData, nil, &format, &itemType, [], nil, nil, &items)
    guard status == errSecSuccess, let list = items as? [Any], let first = list.first else {
        throw ProviderError.http(0, "could not parse Google service account private key")
    }
    return first as! SecKey
}

nonisolated private func createServiceAccountJWT(_ creds: [String: Any]) throws -> String {
    guard let email = creds["client_email"] as? String,
          let pem = creds["private_key"] as? String else {
        throw ProviderError.http(0, "service account JSON is missing client_email or private_key")
    }
    let now = Int(Date().timeIntervalSince1970)
    var header: [String: Any] = ["alg": "RS256", "typ": "JWT"]
    if let kid = creds["private_key_id"] as? String, !kid.isEmpty { header["kid"] = kid }
    let claims: [String: Any] = [
        "iss": email,
        "scope": "https://www.googleapis.com/auth/bigquery.readonly https://www.googleapis.com/auth/monitoring.read",
        "aud": "https://oauth2.googleapis.com/token",
        "iat": now,
        "exp": now + 3600,
    ]
    let headerData = try JSONSerialization.data(withJSONObject: header)
    let claimsData = try JSONSerialization.data(withJSONObject: claims)
    let unsigned = "\(base64url(headerData)).\(base64url(claimsData))"
    let key = try importPEMPrivateKey(pem)
    var signError: Unmanaged<CFError>?
    guard let sig = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(unsigned.utf8) as CFData, &signError) as Data? else {
        let msg = signError?.takeRetainedValue().localizedDescription ?? "RSA signing failed"
        throw ProviderError.http(0, msg)
    }
    return "\(unsigned).\(base64url(sig))"
}

nonisolated private func gcloudConfigDir() -> URL {
    if let custom = ProcessInfo.processInfo.environment["CLOUDSDK_CONFIG"], !custom.isEmpty {
        return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
    }
    return homeDir(".config", "gcloud")
}

nonisolated private func gcloudDefaultProject() -> String? {
    let env = ProcessInfo.processInfo.environment
    for key in ["GOOGLE_CLOUD_PROJECT", "GCLOUD_PROJECT", "CLOUDSDK_CORE_PROJECT"] {
        if let value = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
    }
    let dir = gcloudConfigDir()
    let active = (try? String(contentsOf: dir.appendingPathComponent("active_config"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let configName = (active?.isEmpty == false) ? active! : "default"
    guard let raw = try? String(contentsOf: dir.appendingPathComponent("configurations").appendingPathComponent("config_\(configName)"), encoding: .utf8) else {
        return nil
    }
    var inCore = false
    for line in raw.split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            inCore = trimmed.lowercased() == "[core]"
            continue
        }
        guard inCore, trimmed.hasPrefix("project") else { continue }
        let parts = trimmed.split(separator: "=", maxSplits: 1)
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "project" {
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
    }
    return nil
}

nonisolated private func hasGcloudCredentials() -> Bool {
    let env = ProcessInfo.processInfo.environment
    if let envPath = env["GOOGLE_APPLICATION_CREDENTIALS"], !envPath.isEmpty,
       FileManager.default.fileExists(atPath: (envPath as NSString).expandingTildeInPath) {
        return true
    }
    let dir = gcloudConfigDir()
    return FileManager.default.fileExists(atPath: dir.appendingPathComponent("application_default_credentials.json").path)
        || FileManager.default.fileExists(atPath: dir.appendingPathComponent("credentials.db").path)
}

nonisolated private func gcloudCliAccessToken() -> GoogleAccessToken? {
    let candidates = ["/opt/homebrew/bin/gcloud", "/usr/local/bin/gcloud", "/usr/bin/gcloud"]
    guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
          let data = commandOutput(executable, arguments: ["auth", "print-access-token"]),
          let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !token.isEmpty else { return nil }
    let project = gcloudDefaultProject()
    return GoogleAccessToken(accessToken: token, quotaProjectId: project, projectId: project)
}

nonisolated private func googleAccessToken(serviceAccountPath: String?, useAdc: Bool?) async throws -> GoogleAccessToken {
    let env = ProcessInfo.processInfo.environment
    let credURL: URL
    if let path = serviceAccountPath, !path.isEmpty {
        credURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: credURL.path) else {
            throw ProviderError.http(0, "Google credential file not found: \(credURL.path)")
        }
    } else if let envPath = env["GOOGLE_APPLICATION_CREDENTIALS"], !envPath.isEmpty {
        credURL = URL(fileURLWithPath: (envPath as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: credURL.path) else {
            throw ProviderError.http(0, "GOOGLE_APPLICATION_CREDENTIALS not found: \(credURL.path)")
        }
    } else {
        credURL = gcloudConfigDir().appendingPathComponent("application_default_credentials.json")
        if !FileManager.default.fileExists(atPath: credURL.path) {
            if let cliToken = gcloudCliAccessToken() {
                return cliToken
            }
            let hint = useAdc == true
                ? "Google ADC not found — run: gcloud auth application-default login"
                : "no Google Cloud credentials found — run `gcloud auth application-default login` or set a service account path"
            throw ProviderError.http(0, hint)
        }
    }

    guard let creds = readJSONFile(credURL) else {
        throw ProviderError.http(0, "invalid Google credential JSON file")
    }
    let type = creds["type"] as? String ?? ""
    let formBody: Data
    if type == "service_account" {
        let jwt = try createServiceAccountJWT(creds)
        formBody = formEncode([
            ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
            ("assertion", jwt),
        ])
    } else if type == "authorized_user" {
        guard let clientId = creds["client_id"] as? String,
              let clientSecret = creds["client_secret"] as? String,
              let refreshToken = creds["refresh_token"] as? String else {
            throw ProviderError.http(0, "ADC JSON is missing client_id, client_secret, or refresh_token")
        }
        formBody = formEncode([
            ("grant_type", "refresh_token"),
            ("client_id", clientId),
            ("client_secret", clientSecret),
            ("refresh_token", refreshToken),
        ])
    } else {
        throw ProviderError.http(0, "unsupported Google credential type \"\(type)\"")
    }

    let raw = try await httpJSON(
        URL(string: "https://oauth2.googleapis.com/token")!,
        headers: ["Accept": "application/json"],
        method: "POST",
        body: formBody,
        contentType: "application/x-www-form-urlencoded")
    guard let dict = raw as? [String: Any], let token = dict["access_token"] as? String, !token.isEmpty else {
        throw ProviderError.http(0, "Google OAuth token response did not include access_token")
    }
    let quotaProject = creds["quota_project_id"] as? String
    let project = (creds["project_id"] as? String) ?? quotaProject
    return GoogleAccessToken(accessToken: token, quotaProjectId: quotaProject, projectId: project)
}

nonisolated private func validBillingTable(_ table: String) throws -> (table: String, billingProject: String) {
    let trimmed = table.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_]+\.[A-Za-z0-9_-]+$"#
    guard trimmed.range(of: pattern, options: .regularExpression) != nil else {
        throw ProviderError.http(0, "invalid BigQuery billing table \"\(table)\" — expected project.dataset.table")
    }
    let project = String(trimmed.split(separator: ".").first ?? "")
    return (trimmed, project)
}

nonisolated private func monitoringPointNumber(_ point: [String: Any]) -> Double? {
    guard let value = point["value"] as? [String: Any] else { return nil }
    return number(value["int64Value"] ?? value["doubleValue"])
}

nonisolated private func inferGeminiQuotaUnit(_ metric: String, _ limitName: String) -> String {
    let combined = "\(metric) \(limitName)".lowercased()
    if combined.contains("token") && combined.contains("minute") { return "TPM" }
    if combined.contains("token") && combined.contains("day") { return "TPD" }
    if combined.contains("token") { return "tokens" }
    if combined.contains("day") { return "RPD" }
    if combined.contains("minute") { return "RPM" }
    return "requests"
}

nonisolated func fetchGemini(_ keys: ProviderKeys, cycle: Cycle) async throws -> ProviderStatus {
    if let apiKey = keys.apiKey, !apiKey.isEmpty {
        _ = try await httpJSON(URL(string: "https://generativelanguage.googleapis.com/v1/models")!,
                               headers: ["x-goog-api-key": apiKey])
    }

    let wantsGcp = (keys.billingTable?.isEmpty == false)
        || (keys.projectId?.isEmpty == false)
        || (keys.serviceAccountPath?.isEmpty == false)
        || (keys.useAdc == true)
    if !wantsGcp {
        guard keys.apiKey?.isEmpty == false else {
            throw ProviderError.http(0, "no Gemini API key or Google Cloud configuration found")
        }
        return ProviderStatus(ok: true, usageAvailable: false, usage: nil, quotas: [],
                              note: "key valid · add GCP project/ADC for quotas or BigQuery table for spend",
                              error: nil, fetchedAt: nil)
    }

    let token = try await googleAccessToken(serviceAccountPath: keys.serviceAccountPath, useAdc: keys.useAdc)
    let effectiveProject = (keys.projectId?.isEmpty == false ? keys.projectId : nil) ?? token.projectId
    guard keys.billingTable?.isEmpty == false || effectiveProject != nil else {
        throw ProviderError.http(0, "GCP project ID is required for Cloud Monitoring")
    }

    var gcpHeaders = ["Authorization": "Bearer \(token.accessToken)", "Accept": "application/json"]
    if let quotaProject = token.quotaProjectId ?? effectiveProject {
        gcpHeaders["x-goog-user-project"] = quotaProject
    }

    let iso = ISO8601DateFormatter()
    var spent: Double?
    var currency: String?
    var requests: Double?
    var quotas: [UsageWindow] = []

    if let rawTable = keys.billingTable, !rawTable.isEmpty {
        let validated = try validBillingTable(rawTable)
        var params: [[String: Any]] = [
            ["name": "serviceId", "parameterType": ["type": "STRING"], "parameterValue": ["value": "generativelanguage.googleapis.com"]],
            ["name": "cycleStart", "parameterType": ["type": "TIMESTAMP"], "parameterValue": ["value": iso.string(from: cycle.start)]],
            ["name": "cycleEnd", "parameterType": ["type": "TIMESTAMP"], "parameterValue": ["value": iso.string(from: cycle.end)]],
        ]
        var projectClause = ""
        if let filterProject = keys.projectId, !filterProject.isEmpty {
            projectClause = " AND project.id = @projectId"
            params.append(["name": "projectId", "parameterType": ["type": "STRING"], "parameterValue": ["value": filterProject]])
        }
        let sql = """
        SELECT
          SUM(cost) + SUM(IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) c), 0)) AS net_cost,
          ANY_VALUE(currency) AS currency
        FROM `\(validated.table)`
        WHERE (service.id = @serviceId OR service.description LIKE '%Generative Language%' OR service.description LIKE '%Gemini API%')
          AND usage_start_time >= @cycleStart
          AND usage_start_time < @cycleEnd\(projectClause)
        """
        let body = try JSONSerialization.data(withJSONObject: [
            "query": sql,
            "useLegacySql": false,
            "parameterMode": "NAMED",
            "queryParameters": params,
            "timeoutMs": 10_000,
        ])
        let bqURL = URL(string: "https://bigquery.googleapis.com/bigquery/v2/projects/\(validated.billingProject)/queries")!
        let bqJSON = try await httpJSON(bqURL, headers: gcpHeaders, method: "POST", body: body) as? [String: Any] ?? [:]
        if (bqJSON["jobComplete"] as? Bool) == false {
            throw ProviderError.http(0, "BigQuery billing query did not complete before timeout")
        }
        let cells = ((bqJSON["rows"] as? [[String: Any]])?.first?["f"] as? [[String: Any]]) ?? []
        let rawCost = cells.indices.contains(0) ? number(cells[0]["v"]) : 0
        spent = ((rawCost ?? 0) * 100).rounded() / 100
        currency = (cells.indices.contains(1) ? (cells[1]["v"] as? String) : nil) ?? "USD"
    }

    if let projectId = effectiveProject {
        let now = Date()
        let end = min(now, cycle.end)
        func monitoringURL(_ items: [(String, String)]) -> URL {
            var comps = URLComponents(string: "https://monitoring.googleapis.com/v3/projects/\(projectId)/timeSeries")!
            comps.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
            return comps.url!
        }
        let reqURL = monitoringURL([
            ("filter", #"metric.type="serviceruntime.googleapis.com/api/request_count" AND resource.labels.service="generativelanguage.googleapis.com""#),
            ("interval.startTime", iso.string(from: cycle.start)),
            ("interval.endTime", iso.string(from: max(end, cycle.start.addingTimeInterval(1)))),
            ("aggregation.alignmentPeriod", "86400s"),
            ("aggregation.perSeriesAligner", "ALIGN_SUM"),
            ("aggregation.crossSeriesReducer", "REDUCE_SUM"),
        ])
        let usageURL = monitoringURL([
            ("filter", #"metric.type="serviceruntime.googleapis.com/quota/rate/net_usage" AND resource.type="consumer_quota" AND resource.labels.service="generativelanguage.googleapis.com""#),
            ("interval.startTime", iso.string(from: now.addingTimeInterval(-600))),
            ("interval.endTime", iso.string(from: now)),
            ("aggregation.alignmentPeriod", "60s"),
            ("aggregation.perSeriesAligner", "ALIGN_MAX"),
        ])
        let limitURL = monitoringURL([
            ("filter", #"metric.type="serviceruntime.googleapis.com/quota/limit" AND resource.type="consumer_quota" AND resource.labels.service="generativelanguage.googleapis.com""#),
            ("interval.startTime", iso.string(from: now.addingTimeInterval(-86_400))),
            ("interval.endTime", iso.string(from: now)),
            ("aggregation.alignmentPeriod", "3600s"),
            ("aggregation.perSeriesAligner", "ALIGN_MAX"),
        ])

        let reqJSON = try await httpJSON(reqURL, headers: gcpHeaders) as? [String: Any] ?? [:]
        let usageJSON = (try? await httpJSON(usageURL, headers: gcpHeaders)) as? [String: Any]
        let limitJSON = (try? await httpJSON(limitURL, headers: gcpHeaders)) as? [String: Any]

        var totalReqs: Double?
        for series in reqJSON["timeSeries"] as? [[String: Any]] ?? [] {
            for point in series["points"] as? [[String: Any]] ?? [] {
                if let n = monitoringPointNumber(point) { totalReqs = (totalReqs ?? 0) + n }
            }
        }
        requests = totalReqs?.rounded()

        func seriesKey(_ series: [String: Any]) -> (key: String, metric: String, limitName: String, model: String) {
            let mLabels = (series["metric"] as? [String: Any])?["labels"] as? [String: Any] ?? [:]
            let rLabels = (series["resource"] as? [String: Any])?["labels"] as? [String: Any] ?? [:]
            let metric = mLabels["quota_metric"] as? String ?? ""
            let limitName = mLabels["limit_name"] as? String ?? ""
            let model = (mLabels["base_model"] as? String) ?? (rLabels["base_model"] as? String) ?? ""
            return ("\(metric)|\(limitName)|\(model)", metric, limitName, model)
        }

        var usageByKey: [String: Double] = [:]
        for series in usageJSON?["timeSeries"] as? [[String: Any]] ?? [] {
            let maxVal = (series["points"] as? [[String: Any]] ?? []).compactMap(monitoringPointNumber).max()
            if let maxVal {
                let k = seriesKey(series).key
                usageByKey[k] = max(usageByKey[k] ?? 0, maxVal)
            }
        }

        var limitsByKey: [String: (limit: Double, metric: String, limitName: String, model: String)] = [:]
        for series in limitJSON?["timeSeries"] as? [[String: Any]] ?? [] {
            let maxVal = (series["points"] as? [[String: Any]] ?? []).compactMap(monitoringPointNumber).max()
            guard let maxVal, maxVal > 0 else { continue }
            let info = seriesKey(series)
            if (limitsByKey[info.key]?.limit ?? 0) < maxVal {
                limitsByKey[info.key] = (maxVal, info.metric, info.limitName, info.model)
            }
        }

        for (key, entry) in limitsByKey {
            let used = usageByKey[key] ?? 0
            let unit = inferGeminiQuotaUnit(entry.metric, entry.limitName)
            let label: String
            if !entry.model.isEmpty {
                label = "\(entry.model) (\(unit))"
            } else {
                let short = entry.metric
                    .replacingOccurrences(of: "generativelanguage.googleapis.com/", with: "")
                    .replacingOccurrences(of: "generate_content_", with: "")
                    .replacingOccurrences(of: "_", with: " ")
                    .trimmingCharacters(in: .whitespaces)
                label = "\(short.isEmpty ? "Gemini API" : short.prefix(1).uppercased() + short.dropFirst()) (\(unit))"
            }
            let usedPercent = min(100, ((used / entry.limit) * 1000).rounded() / 10)
            quotas.append(UsageWindow(
                label: label,
                usedPercent: usedPercent,
                resetsAt: nil,
                category: "rate",
                limit: entry.limit,
                remaining: max(0, ((entry.limit - used) * 10).rounded() / 10),
                unit: unit))
        }
        quotas.sort { ($0.usedPercent ?? 0) == ($1.usedPercent ?? 0) ? $0.label < $1.label : ($0.usedPercent ?? 0) > ($1.usedPercent ?? 0) }
    }

    let usage: UsageInfo? = (spent != nil || requests != nil)
        ? UsageInfo(spent: spent, balance: nil, voucherBalance: nil, cashBalance: nil, requests: requests, currency: currency)
        : nil
    return ProviderStatus(
        ok: true,
        usageAvailable: usage != nil || !quotas.isEmpty,
        usage: usage,
        quotas: quotas,
        note: spent != nil ? nil : "Cloud Monitoring quotas/requests · add BigQuery billing table for cycle spend",
        error: nil,
        fetchedAt: nil)
}

// MARK: - Store

@Observable
final class SageStore {
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".sage")
    static let configURL = directory.appendingPathComponent("config.json")
    static let cacheURL = directory.appendingPathComponent("cache.json")

    private(set) var config = SageConfig()
    private(set) var statuses: [String: ProviderStatus] = [:]
    private(set) var subscriptionStatuses: [String: ProviderStatus] = [:]
    var isRefreshing = false

    init() {
        load()
    }

    static let providerOrder = ["openai", "anthropic", "gemini", "kimi"]
    static let providerLabels = ["openai": "OpenAI", "anthropic": "Anthropic", "gemini": "Gemini", "kimi": "Kimi"]

    static let subscriptionOrder = ["claude", "codex", "antigravity", "gemini-cli", "kimi-code", "cursor"]
    static let subscriptionLabels = ["claude": "Claude", "codex": "Codex (ChatGPT)", "antigravity": "Antigravity", "gemini-cli": "Gemini CLI", "kimi-code": "Kimi Code", "cursor": "Cursor"]
    // Anthropic and Gemini internal quota endpoints rate-limit; serve fresh cache instead.
    static let subscriptionMinInterval: [String: TimeInterval] = ["claude": 300, "codex": 60, "antigravity": 0, "gemini-cli": 300, "kimi-code": 60, "cursor": 60]

    private(set) var detectedSubscriptions: [String] = []

    var cycle: Cycle { CycleMath.current(resetDay: config.cycleResetDay) }

    var effectiveProviders: [String: ProviderKeys] {
        let env = ProcessInfo.processInfo.environment
        var merged = config.providers

        let mergeKey: (String, ProviderKeys) -> Void = { name, fallback in
            let existing = merged[name]
            merged[name] = ProviderKeys(
                apiKey: existing?.apiKey ?? fallback.apiKey,
                adminKey: existing?.adminKey ?? fallback.adminKey,
                projectId: existing?.projectId ?? fallback.projectId,
                billingTable: existing?.billingTable ?? fallback.billingTable,
                serviceAccountPath: existing?.serviceAccountPath ?? fallback.serviceAccountPath,
                useAdc: existing?.useAdc ?? fallback.useAdc)
        }

        if env["OPENAI_API_KEY"]?.isEmpty == false || env["OPENAI_ADMIN_KEY"]?.isEmpty == false {
            mergeKey("openai", ProviderKeys(apiKey: env["OPENAI_API_KEY"], adminKey: env["OPENAI_ADMIN_KEY"]))
        }
        if env["ANTHROPIC_API_KEY"]?.isEmpty == false || env["ANTHROPIC_ADMIN_KEY"]?.isEmpty == false {
            mergeKey("anthropic", ProviderKeys(apiKey: env["ANTHROPIC_API_KEY"], adminKey: env["ANTHROPIC_ADMIN_KEY"]))
        }
        let envGeminiKey = (env["GEMINI_API_KEY"]?.isEmpty == false ? env["GEMINI_API_KEY"] : nil)
            ?? (env["GOOGLE_API_KEY"]?.isEmpty == false ? env["GOOGLE_API_KEY"] : nil)
        let gcpCreds = hasGcloudCredentials()
        let gcpProject = gcpCreds ? gcloudDefaultProject() : nil
        let gcpTable = gcpCreds ? (env["SAGE_GEMINI_BILLING_TABLE"]?.isEmpty == false ? env["SAGE_GEMINI_BILLING_TABLE"] : nil) : nil
        if envGeminiKey != nil || gcpProject != nil || gcpTable != nil {
            mergeKey("gemini", ProviderKeys(
                apiKey: envGeminiKey,
                projectId: gcpProject,
                billingTable: gcpTable,
                useAdc: (gcpProject != nil || gcpTable != nil) ? true : nil))
        }
        let envKimiKey = (env["MOONSHOT_API_KEY"]?.isEmpty == false ? env["MOONSHOT_API_KEY"] : nil)
            ?? (env["KIMI_API_KEY"]?.isEmpty == false ? env["KIMI_API_KEY"] : nil)
        if envKimiKey != nil {
            mergeKey("kimi", ProviderKeys(apiKey: envKimiKey))
        }
        return merged
    }

    var configuredProviders: [String] {
        let providers = effectiveProviders
        return Self.providerOrder.filter { providers[$0] != nil }
    }

    func load() {
        if let data = try? Data(contentsOf: Self.configURL),
           let decoded = try? JSONDecoder().decode(SageConfig.self, from: data) {
            config = decoded
        }
        detectedSubscriptions = Self.subscriptionOrder.filter { name in
            switch name {
            case "claude": return claudeAvailable()
            case "codex": return codexAvailable()
            case "antigravity": return antigravityAvailable()
            case "gemini-cli": return geminiCliAvailable()
            case "cursor": return cursorAvailable()
            default: return kimiCodeAvailable()
            }
        }
        if let data = try? Data(contentsOf: Self.cacheURL) {
            if let cache = try? JSONDecoder().decode(SageCache.self, from: data),
               cache.api != nil || cache.subscriptions != nil {
                statuses = cache.api ?? [:]
                subscriptionStatuses = (cache.subscriptions ?? [:]).mapValues { status in
                    var sorted = status
                    sorted.windows = sortWindows(status.windows)
                    return sorted
                }
            } else if let flat = try? JSONDecoder().decode([String: ProviderStatus].self, from: data) {
                // pre-subscriptions flat cache shape
                statuses = flat
            }
        }
    }

    func refresh(force: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        load()
        let currentCycle = cycle
        let iso = ISO8601DateFormatter().string(from: Date())

        var newStatuses = statuses
        let providers = effectiveProviders
        for name in configuredProviders {
            guard let keys = providers[name] else { continue }
            do {
                var status: ProviderStatus
                switch name {
                case "openai": status = try await fetchOpenAI(keys, cycle: currentCycle)
                case "anthropic": status = try await fetchAnthropic(keys, cycle: currentCycle)
                case "gemini": status = try await fetchGemini(keys, cycle: currentCycle)
                default: status = try await fetchKimi(keys)
                }
                status.fetchedAt = iso
                newStatuses[name] = status
            } catch {
                // Keep cached values on failure; flag the error for display.
                var stale = newStatuses[name] ?? ProviderStatus(ok: false, usageAvailable: false, usage: nil, note: nil, error: nil, fetchedAt: nil)
                stale.error = error.localizedDescription
                newStatuses[name] = stale
            }
        }
        statuses = newStatuses

        var newSubscriptions = subscriptionStatuses
        for name in detectedSubscriptions {
            // Honor the per-source minimum fetch interval.
            if !force, let cached = newSubscriptions[name], let fetchedAt = cached.fetchedAt,
               let date = Self.parseISO(fetchedAt),
               Date().timeIntervalSince(date) < (Self.subscriptionMinInterval[name] ?? 60) {
                continue
            }
            do {
                var status: ProviderStatus
                switch name {
                case "claude": status = try await fetchClaudeSubscription()
                case "codex": status = try await fetchCodexSubscription()
                case "antigravity": status = try await fetchAntigravitySubscription()
                case "gemini-cli": status = try await fetchGeminiCliSubscription()
                case "cursor": status = try await fetchCursorSubscription()
                default: status = try await fetchKimiCodeSubscription()
                }
                status.fetchedAt = iso
                status.windows = sortWindows(status.windows)
                newSubscriptions[name] = status
            } catch {
                var stale = newSubscriptions[name] ?? ProviderStatus(ok: false, note: nil, error: nil, fetchedAt: nil)
                stale.error = error.localizedDescription
                newSubscriptions[name] = stale
            }
        }
        subscriptionStatuses = newSubscriptions

        saveCache()
    }

    private static func parseISO(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    private func saveCache() {
        guard let data = try? JSONEncoder.pretty.encode(SageCache(api: statuses, subscriptions: subscriptionStatuses)) else { return }
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try? data.write(to: Self.cacheURL, options: .atomic)
    }

    private func saveConfig() {
        guard let data = try? JSONEncoder.pretty.encode(config) else { return }
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try? data.write(to: Self.configURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.configURL.path)
    }

    /// Adds/updates a provider configuration, validates it, and refreshes usage.
    /// Returns nil on success, or the validation error message.
    func addProvider(
        _ name: String,
        apiKey: String,
        adminKey: String? = nil,
        projectId: String? = nil,
        billingTable: String? = nil,
        serviceAccountPath: String? = nil,
        useAdc: Bool = false
    ) async -> String? {
        load() // merge with anything the CLI wrote
        let trim: (String?) -> String? = { value in
            guard let t = value?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        config.providers[name] = ProviderKeys(
            apiKey: trim(apiKey),
            adminKey: trim(adminKey),
            projectId: trim(projectId),
            billingTable: trim(billingTable),
            serviceAccountPath: trim(serviceAccountPath),
            useAdc: useAdc ? true : nil)
        saveConfig()
        await refresh()
        return statuses[name]?.error
    }

    func removeProvider(_ name: String) {
        load()
        config.providers[name] = nil
        saveConfig()
        statuses[name] = nil
        saveCache()
    }

    func usageText(for name: String) -> String {
        guard let status = statuses[name] else { return "no data yet" }
        if let error = status.error, status.usage == nil, !status.ok { return "error: \(error)" }
        if let spent = status.usage?.spent {
            let currency = status.usage?.currency ?? "USD"
            let amount = currency == "USD"
                ? String(format: "$%.2f", spent)
                : String(format: "%.2f %@", spent, currency)
            if let reqs = status.usage?.requests {
                return "\(amount) spent this cycle · \(Int(reqs).formatted()) reqs"
            }
            return "\(amount) spent this cycle"
        }
        if let balance = status.usage?.balance {
            return "\(balance) \(status.usage?.currency ?? "") balance"
        }
        if let reqs = status.usage?.requests {
            return "\(Int(reqs).formatted()) reqs this cycle"
        }
        if let note = status.note { return note }
        return "no usage data"
    }

    func isStale(_ name: String) -> Bool {
        statuses[name]?.error != nil
    }

    static func resetText(_ resetsAt: String?) -> String? {
        guard let resetsAt, let date = parseISO(resetsAt) else { return nil }
        let diff = date.timeIntervalSince(Date())
        if diff <= 0 { return "soon" }
        let hours = Int(diff) / 3600
        let minutes = (Int(diff) % 3600) / 60
        if hours >= 48 { return date.formatted(.dateTime.month(.abbreviated).day()) }
        if hours >= 1 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }
}

private extension JSONEncoder {
    static let pretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}
