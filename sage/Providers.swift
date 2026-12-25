//
//  Providers.swift
//  sage
//
//  API-key provider fetchers (OpenAI, Anthropic, Google Gemini, Kimi/Moonshot).
//

import Foundation

// MARK: - Typed API response models

nonisolated struct FlexibleDouble: Decodable, Sendable {
    let value: Double

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self), d.isFinite {
            value = d
            return
        }
        if let s = try? c.decode(String.self),
           let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite {
            value = d
            return
        }
        throw DecodingError.typeMismatch(Double.self, .init(codingPath: decoder.codingPath, debugDescription: "expected numeric value"))
    }
}

nonisolated private let maxCostReportPages = 20

nonisolated private struct OpenAICostsResponse: Decodable, Sendable {
    nonisolated struct Bucket: Decodable, Sendable {
        nonisolated struct Result: Decodable, Sendable {
            nonisolated struct Amount: Decodable, Sendable {
                let value: FlexibleDouble?
                let currency: String?
            }
            let amount: Amount?
        }
        let results: [Result]?
    }
    let data: [Bucket]?
    let has_more: Bool?
    let next_page: String?
}

nonisolated private struct AnthropicCostReportResponse: Decodable, Sendable {
    nonisolated struct Bucket: Decodable, Sendable {
        nonisolated struct Result: Decodable, Sendable {
            let amount: FlexibleDouble?
            let cost_usd: FlexibleDouble?

            private enum CodingKeys: String, CodingKey {
                case amount
                case cost_usd
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                amount = try? c.decodeIfPresent(FlexibleDouble.self, forKey: .amount)
                cost_usd = try? c.decodeIfPresent(FlexibleDouble.self, forKey: .cost_usd)
            }

            var usdAmount: Double? {
                if let cents = amount?.value { return cents / 100.0 }
                return cost_usd?.value
            }
        }
        let results: [Result]?
    }
    let data: [Bucket]?
    let has_more: Bool?
    let next_page: String?
}

nonisolated private struct KimiBalanceResponse: Decodable, Sendable {
    nonisolated struct Payload: Decodable, Sendable {
        let available_balance: FlexibleDouble?
        let voucher_balance: FlexibleDouble?
        let cash_balance: FlexibleDouble?
        let currency: String?
    }
    let data: Payload?
    let available_balance: FlexibleDouble?
    let voucher_balance: FlexibleDouble?
    let cash_balance: FlexibleDouble?
    let currency: String?
}

nonisolated struct MonitoringTimeSeriesResponse: Decodable, Sendable {
    nonisolated struct Series: Decodable, Sendable {
        nonisolated struct Descriptor: Decodable, Sendable {
            let labels: [String: String]?
        }
        nonisolated struct Point: Decodable, Sendable {
            nonisolated struct Value: Decodable, Sendable {
                let int64Value: FlexibleDouble?
                let doubleValue: FlexibleDouble?
                var numeric: Double? { int64Value?.value ?? doubleValue?.value }
            }
            let value: Value?
        }
        let metric: Descriptor?
        let resource: Descriptor?
        let points: [Point]?
    }
    let timeSeries: [Series]?
    let nextPageToken: String?
}

// MARK: - OpenAI / Anthropic / Kimi

nonisolated func fetchOpenAICosts(
    adminKey: String,
    cycle: Cycle,
    fetchPage: @Sendable (URL, [String: String]) async throws -> Data = { url, headers in
        try await httpData(url, headers: headers)
    }
) async throws -> (spent: Double, currency: String) {
    let start = Int(cycle.start.timeIntervalSince1970)
    let end = Int(cycle.end.timeIntervalSince1970)
    let headers = ["Authorization": "Bearer \(adminKey)"]
    var allResults: [OpenAICostsResponse.Bucket.Result] = []
    var seenPages: Set<String> = []
    var page: String?

    for _ in 0..<maxCostReportPages {
        var query = URLComponents()
        query.scheme = "https"
        query.host = "api.openai.com"
        query.path = "/v1/organization/costs"
        var items = [
            URLQueryItem(name: "start_time", value: String(start)),
            URLQueryItem(name: "end_time", value: String(end)),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31"),
        ]
        if let page {
            items.append(URLQueryItem(name: "page", value: page))
        }
        query.queryItems = items
        guard let url = query.url else {
            throw ProviderError.message("could not build OpenAI costs URL")
        }
        let data = try await fetchPage(url, headers)
        let response = try JSONDecoder().decode(OpenAICostsResponse.self, from: data)
        allResults.append(contentsOf: (response.data ?? []).flatMap { $0.results ?? [] })
        guard response.has_more == true, let nextPage = response.next_page, !nextPage.isEmpty else {
            break
        }
        if !seenPages.insert(nextPage).inserted { break }
        page = nextPage
    }

    let total = allResults.compactMap { $0.amount?.value?.value }.reduce(0, +)
    let spent = (total * 100).rounded() / 100
    let currency = allResults.compactMap { $0.amount?.currency }.first(where: { !$0.isEmpty }) ?? "USD"
    return (spent, currency)
}

nonisolated func fetchOpenAI(_ keys: ProviderKeys, cycle: Cycle) async throws -> ProviderStatus {
    guard keys.apiKey != nil || keys.adminKey != nil else {
        throw ProviderError.message("no OpenAI API or admin key configured")
    }
    if let apiKey = keys.apiKey {
        _ = try await httpData(URL(string: "https://api.openai.com/v1/models")!,
                               headers: ["Authorization": "Bearer \(apiKey)"])
    }
    guard let adminKey = keys.adminKey else {
        return ProviderStatus(ok: true, usageAvailable: false, usage: nil,
                              note: "key valid · admin key needed for spend", error: nil, fetchedAt: nil)
    }
    let result = try await fetchOpenAICosts(adminKey: adminKey, cycle: cycle)
    return ProviderStatus(ok: true, usageAvailable: true,
                          usage: UsageInfo(spent: result.spent, currency: result.currency),
                          note: nil, error: nil, fetchedAt: nil)
}

nonisolated func fetchAnthropicCostReport(
    adminKey: String,
    cycle: Cycle,
    fetchPage: @Sendable (URL, [String: String]) async throws -> Data = { url, headers in
        try await httpData(url, headers: headers)
    }
) async throws -> Double {
    let headers = ["x-api-key": adminKey, "anthropic-version": "2023-06-01"]
    let startingAt = formatISO8601(cycle.start)
    let endingAt = formatISO8601(cycle.end)
    var total = 0.0
    var seenPages: Set<String> = []
    var page: String?

    for _ in 0..<maxCostReportPages {
        var query = URLComponents()
        query.scheme = "https"
        query.host = "api.anthropic.com"
        query.path = "/v1/organizations/cost_report"
        var items = [
            URLQueryItem(name: "starting_at", value: startingAt),
            URLQueryItem(name: "ending_at", value: endingAt),
            URLQueryItem(name: "limit", value: "31"),
        ]
        if let page {
            items.append(URLQueryItem(name: "page", value: page))
        }
        query.queryItems = items
        guard let url = query.url else {
            throw ProviderError.message("could not build Anthropic cost report URL")
        }
        let data = try await fetchPage(url, headers)
        let response = try JSONDecoder().decode(AnthropicCostReportResponse.self, from: data)
        total += (response.data ?? []).flatMap { $0.results ?? [] }.compactMap { $0.usdAmount }.reduce(0, +)
        guard response.has_more == true, let nextPage = response.next_page, !nextPage.isEmpty else {
            break
        }
        if !seenPages.insert(nextPage).inserted { break }
        page = nextPage
    }

    return (total * 100).rounded() / 100
}

nonisolated func fetchAnthropic(_ keys: ProviderKeys, cycle: Cycle) async throws -> ProviderStatus {
    guard keys.apiKey != nil || keys.adminKey != nil else {
        throw ProviderError.message("no Anthropic API or admin key configured")
    }
    func headers(_ key: String) -> [String: String] {
        ["x-api-key": key, "anthropic-version": "2023-06-01"]
    }
    if let apiKey = keys.apiKey {
        _ = try await httpData(URL(string: "https://api.anthropic.com/v1/models")!, headers: headers(apiKey))
    }
    guard let adminKey = keys.adminKey else {
        return ProviderStatus(ok: true, usageAvailable: false, usage: nil,
                              note: "key valid · admin key needed for spend", error: nil, fetchedAt: nil)
    }
    let spent = try await fetchAnthropicCostReport(adminKey: adminKey, cycle: cycle)
    return ProviderStatus(ok: true, usageAvailable: true,
                          usage: UsageInfo(spent: spent, currency: "USD"),
                          note: nil, error: nil, fetchedAt: nil)
}

nonisolated func fetchKimi(_ keys: ProviderKeys) async throws -> ProviderStatus {
    guard let apiKey = keys.apiKey, !apiKey.isEmpty else {
        throw ProviderError.message("no Kimi API key configured")
    }
    let response = try await httpDecodable(
        KimiBalanceResponse.self,
        url: URL(string: "https://api.moonshot.ai/v1/users/me/balance")!,
        headers: ["Authorization": "Bearer \(apiKey)"])
    let available = response.data?.available_balance?.value ?? response.available_balance?.value
    let voucher = response.data?.voucher_balance?.value ?? response.voucher_balance?.value
    let cash = response.data?.cash_balance?.value ?? response.cash_balance?.value
    let currency = response.data?.currency ?? response.currency ?? "CNY"
    return ProviderStatus(ok: true, usageAvailable: true,
                          usage: UsageInfo(balance: available,
                                           voucherBalance: voucher,
                                           cashBalance: cash,
                                           currency: currency),
                          note: "balance-based · no per-cycle spend API", error: nil, fetchedAt: nil)
}

// MARK: - Google Gemini

nonisolated func validBillingTable(_ table: String) throws -> (table: String, billingProject: String) {
    let trimmed = table.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_]+\.[A-Za-z0-9_-]+$"#
    guard trimmed.range(of: pattern, options: .regularExpression) != nil else {
        throw ProviderError.message("invalid BigQuery billing table \"\(table)\" — expected project.dataset.table")
    }
    let project = String(trimmed.split(separator: ".").first ?? "")
    return (trimmed, project)
}

nonisolated func parseBigQuerySpend(_ bqJSON: [String: Any]) throws -> (spent: Double, currency: String) {
    if (bqJSON["jobComplete"] as? Bool) == false {
        throw ProviderError.message("BigQuery billing query did not complete before timeout")
    }
    let cells = ((bqJSON["rows"] as? [[String: Any]])?.first?["f"] as? [[String: Any]]) ?? []
    let spentValue: Double
    if cells.indices.contains(0), let raw = cells[0]["v"], !(raw is NSNull) {
        guard let parsed = number(raw) else {
            throw ProviderError.message("unexpected BigQuery spend value \"\(raw)\"")
        }
        spentValue = parsed
    } else {
        spentValue = 0
    }
    let spent = (spentValue * 100).rounded() / 100
    let currency: String
    if cells.indices.contains(1), let c = cells[1]["v"] as? String, !c.isEmpty {
        currency = c
    } else {
        currency = "USD"
    }
    return (spent, currency)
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

nonisolated private func buildGCPURL(host: String, path: String, queryItems: [(String, String)] = []) throws -> URL {
    var comps = URLComponents()
    comps.scheme = "https"
    comps.host = host
    comps.path = path
    if !queryItems.isEmpty {
        comps.queryItems = queryItems.map { URLQueryItem(name: $0.0, value: $0.1) }
    }
    guard let url = comps.url else {
        throw ProviderError.message("invalid Google Cloud URL path \"\(path)\"")
    }
    return url
}

nonisolated private func fetchGeminiBigQuerySpend(
    billingTable: String,
    filterProjectId: String?,
    cycle: Cycle,
    headers: [String: String]
) async throws -> (spent: Double, currency: String) {
    let validated = try validBillingTable(billingTable)
    var params: [[String: Any]] = [
        ["name": "serviceId", "parameterType": ["type": "STRING"], "parameterValue": ["value": "generativelanguage.googleapis.com"]],
        ["name": "cycleStart", "parameterType": ["type": "TIMESTAMP"], "parameterValue": ["value": formatISO8601(cycle.start)]],
        ["name": "cycleEnd", "parameterType": ["type": "TIMESTAMP"], "parameterValue": ["value": formatISO8601(cycle.end)]],
    ]
    var projectClause = ""
    if let filterProject = filterProjectId, !filterProject.isEmpty {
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
    let bqURL = try buildGCPURL(host: "bigquery.googleapis.com", path: "/bigquery/v2/projects/\(validated.billingProject)/queries")
    let bqJSON = try await httpJSONObject(bqURL, headers: headers, method: "POST", body: body)
    return try parseBigQuerySpend(bqJSON)
}

nonisolated func fetchAllMonitoringTimeSeries(
    projectId: String,
    queryItems: [(String, String)],
    headers: [String: String],
    fetchPage: @Sendable (URL, [String: String]) async throws -> Data = { url, headers in
        try await httpData(url, headers: headers)
    }
) async throws -> [MonitoringTimeSeriesResponse.Series] {
    let path = "/v3/projects/\(projectId)/timeSeries"
    var allSeries: [MonitoringTimeSeriesResponse.Series] = []
    var seenTokens: Set<String> = []
    var pageToken: String?

    for _ in 0..<maxCostReportPages {
        var items = queryItems
        if let pageToken {
            items.append(("pageToken", pageToken))
        }
        let url = try buildGCPURL(host: "monitoring.googleapis.com", path: path, queryItems: items)
        let data = try await fetchPage(url, headers)
        let response = try JSONDecoder().decode(MonitoringTimeSeriesResponse.self, from: data)
        if let series = response.timeSeries {
            allSeries.append(contentsOf: series)
        }
        guard let next = response.nextPageToken, !next.isEmpty else { break }
        if !seenTokens.insert(next).inserted { break }
        pageToken = next
    }

    return allSeries
}

nonisolated func fetchGeminiMonitoring(
    projectId: String,
    cycle: Cycle,
    headers: [String: String],
    fetchPage: @Sendable (URL, [String: String]) async throws -> Data = { url, headers in
        try await httpData(url, headers: headers)
    }
) async throws -> (requests: Double?, quotas: [UsageWindow], usageAvailable: Bool, usageError: String?, limitError: String?) {
    let now = Date()
    let end = min(now, cycle.end)
    let reqItems: [(String, String)] = [
        ("filter", #"metric.type="serviceruntime.googleapis.com/api/request_count" AND resource.labels.service="generativelanguage.googleapis.com""#),
        ("interval.startTime", formatISO8601(cycle.start)),
        ("interval.endTime", formatISO8601(max(end, cycle.start.addingTimeInterval(1)))),
        ("aggregation.alignmentPeriod", "86400s"),
        ("aggregation.perSeriesAligner", "ALIGN_SUM"),
        ("aggregation.crossSeriesReducer", "REDUCE_SUM"),
    ]
    let usageItems: [(String, String)] = [
        ("filter", #"metric.type="serviceruntime.googleapis.com/quota/rate/net_usage" AND resource.type="consumer_quota" AND resource.labels.service="generativelanguage.googleapis.com""#),
        ("interval.startTime", formatISO8601(now.addingTimeInterval(-600))),
        ("interval.endTime", formatISO8601(now)),
        ("aggregation.alignmentPeriod", "60s"),
        ("aggregation.perSeriesAligner", "ALIGN_MAX"),
    ]
    let limitItems: [(String, String)] = [
        ("filter", #"metric.type="serviceruntime.googleapis.com/quota/limit" AND resource.type="consumer_quota" AND resource.labels.service="generativelanguage.googleapis.com""#),
        ("interval.startTime", formatISO8601(now.addingTimeInterval(-86_400))),
        ("interval.endTime", formatISO8601(now)),
        ("aggregation.alignmentPeriod", "3600s"),
        ("aggregation.perSeriesAligner", "ALIGN_MAX"),
    ]

    let reqSeries = try await fetchAllMonitoringTimeSeries(projectId: projectId, queryItems: reqItems, headers: headers, fetchPage: fetchPage)
    var usageSeries: [MonitoringTimeSeriesResponse.Series]?
    var usageError: String?
    do {
        usageSeries = try await fetchAllMonitoringTimeSeries(projectId: projectId, queryItems: usageItems, headers: headers, fetchPage: fetchPage)
    } catch {
        usageError = error.localizedDescription
    }
    var limitSeries: [MonitoringTimeSeriesResponse.Series]?
    var limitError: String?
    do {
        limitSeries = try await fetchAllMonitoringTimeSeries(projectId: projectId, queryItems: limitItems, headers: headers, fetchPage: fetchPage)
    } catch {
        limitError = error.localizedDescription
    }
    let usageAvailable = usageSeries != nil && limitSeries != nil && usageError == nil && limitError == nil

    var totalReqs: Double?
    for series in reqSeries {
        for point in series.points ?? [] {
            if let n = point.value?.numeric { totalReqs = (totalReqs ?? 0) + n }
        }
    }

    func seriesKey(_ series: MonitoringTimeSeriesResponse.Series) -> (key: String, metric: String, limitName: String, model: String) {
        let mLabels = series.metric?.labels ?? [:]
        let rLabels = series.resource?.labels ?? [:]
        let metric = mLabels["quota_metric"] ?? ""
        let limitName = mLabels["limit_name"] ?? ""
        let model = mLabels["base_model"] ?? rLabels["base_model"] ?? ""
        return ("\(metric)|\(limitName)|\(model)", metric, limitName, model)
    }

    var usageByKey: [String: Double] = [:]
    for series in usageSeries ?? [] {
        if let maxVal = (series.points ?? []).compactMap({ $0.value?.numeric }).max() {
            let k = seriesKey(series).key
            usageByKey[k] = max(usageByKey[k] ?? 0, maxVal)
        }
    }

    var limitsByKey: [String: (limit: Double, metric: String, limitName: String, model: String)] = [:]
    for series in limitSeries ?? [] {
        guard let maxVal = (series.points ?? []).compactMap({ $0.value?.numeric }).max(),
              maxVal > 0 else { continue }
        let info = seriesKey(series)
        if (limitsByKey[info.key]?.limit ?? 0) < maxVal {
            limitsByKey[info.key] = (maxVal, info.metric, info.limitName, info.model)
        }
    }

    var quotas: [UsageWindow] = []
    for (key, entry) in limitsByKey {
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
        if !usageAvailable {
            quotas.append(UsageWindow(
                label: label,
                usedPercent: nil,
                resetsAt: nil,
                category: .rate,
                limit: entry.limit,
                remaining: nil,
                unit: unit))
            continue
        }
        let used = usageByKey[key] ?? 0
        let usedPercent = min(100, ((used / entry.limit) * 1000).rounded() / 10)
        quotas.append(UsageWindow(
            label: label,
            usedPercent: usedPercent,
            resetsAt: nil,
            category: .rate,
            limit: entry.limit,
            remaining: max(0, ((entry.limit - used) * 10).rounded() / 10),
            unit: unit))
    }
    quotas.sort { ($0.usedPercent ?? -1) == ($1.usedPercent ?? -1) ? $0.label < $1.label : ($0.usedPercent ?? -1) > ($1.usedPercent ?? -1) }
    return (totalReqs?.rounded(), quotas, usageAvailable, usageError, limitError)
}

nonisolated func fetchGemini(_ keys: ProviderKeys, cycle: Cycle) async throws -> ProviderStatus {
    if let apiKey = keys.apiKey, !apiKey.isEmpty {
        _ = try await httpData(URL(string: "https://generativelanguage.googleapis.com/v1/models")!,
                               headers: ["x-goog-api-key": apiKey])
    }

    let wantsGcp = (keys.billingTable?.isEmpty == false)
        || (keys.projectId?.isEmpty == false)
        || (keys.serviceAccountPath?.isEmpty == false)
        || (keys.useAdc == true)
    if !wantsGcp {
        guard keys.apiKey?.isEmpty == false else {
            throw ProviderError.message("no Gemini API key or Google Cloud configuration found")
        }
        return ProviderStatus(ok: true, usageAvailable: false, usage: nil, quotas: [],
                              note: "key valid · add GCP project/ADC for quotas or BigQuery table for spend",
                              error: nil, fetchedAt: nil)
    }

    let token = try await googleAccessToken(serviceAccountPath: keys.serviceAccountPath, useAdc: keys.useAdc)
    let effectiveProject = (keys.projectId?.isEmpty == false ? keys.projectId : nil) ?? token.projectId
    guard keys.billingTable?.isEmpty == false || effectiveProject != nil else {
        throw ProviderError.message("GCP project ID is required for Cloud Monitoring")
    }

    var gcpHeaders = ["Authorization": "Bearer \(token.accessToken)", "Accept": "application/json"]
    if let quotaProject = token.quotaProjectId ?? effectiveProject {
        gcpHeaders["x-goog-user-project"] = quotaProject
    }

    var spent: Double?
    var currency: String?
    if let rawTable = keys.billingTable, !rawTable.isEmpty {
        let result = try await fetchGeminiBigQuerySpend(
            billingTable: rawTable,
            filterProjectId: keys.projectId,
            cycle: cycle,
            headers: gcpHeaders)
        spent = result.spent
        currency = result.currency
    }

    var requests: Double?
    var quotas: [UsageWindow] = []
    var monitoringUsageAvailable = true
    var monitoringUsageError: String?
    var monitoringLimitError: String?
    if let projectId = effectiveProject {
        let monitoring = try await fetchGeminiMonitoring(projectId: projectId, cycle: cycle, headers: gcpHeaders)
        requests = monitoring.requests
        quotas = monitoring.quotas
        monitoringUsageAvailable = monitoring.usageAvailable
        monitoringUsageError = monitoring.usageError
        monitoringLimitError = monitoring.limitError
    }

    let usage: UsageInfo? = (spent != nil || requests != nil)
        ? UsageInfo(spent: spent, requests: requests, currency: currency)
        : nil
    let hasUsage = usage != nil || (monitoringUsageAvailable && !quotas.isEmpty)
    var notes: [String] = []
    if let monitoringUsageError {
        notes.append("quota usage unavailable: \(monitoringUsageError)")
    }
    if let monitoringLimitError {
        notes.append("quota limits unavailable: \(monitoringLimitError)")
    }
    if spent == nil {
        notes.append("Cloud Monitoring quotas/requests · add BigQuery billing table for cycle spend")
    }
    let hasMonitoringError = monitoringUsageError != nil || monitoringLimitError != nil
    return ProviderStatus(
        ok: true,
        usageAvailable: hasMonitoringError ? false : hasUsage,
        usage: usage,
        quotas: quotas,
        note: notes.isEmpty ? nil : notes.joined(separator: " · "),
        error: nil,
        fetchedAt: nil)
}
