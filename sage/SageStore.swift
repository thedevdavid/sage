//
//  SageStore.swift
//  sage
//
//  Local state: reads ~/.sage/config.json (written by the sage-usage CLI),
//  fetches provider usage, and mirrors the CLI's ~/.sage/cache.json schema.
//

import Foundation

// MARK: - Config & cache models (must match the CLI's JSON schema)

struct SageConfig: Codable {
    var cycleResetDay: Int = 1
    var providers: [String: ProviderKeys] = [:]
}

struct ProviderKeys: Codable {
    var apiKey: String?
    var adminKey: String?
}

struct UsageInfo: Codable {
    var spent: Double?
    var balance: Double?
    var voucherBalance: Double?
    var cashBalance: Double?
    var currency: String?
}

struct UsageWindow: Codable {
    var label: String
    var usedPercent: Double?
    var resetsAt: String?
}

struct CreditsInfo: Codable {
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

struct ProviderStatus: Codable {
    var ok: Bool
    var usageAvailable: Bool? = nil
    var usage: UsageInfo? = nil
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
    let daysInCycle: Int
    let dayOfCycle: Int
    var daysLeft: Int { daysInCycle - dayOfCycle }
    var progress: Double { Double(dayOfCycle) / Double(daysInCycle) }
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
        let daysInCycle = calendar.dateComponents([.day], from: start, to: end).day!
        let dayOfCycle = calendar.dateComponents([.day], from: start, to: today).day! + 1
        return Cycle(start: start, end: end, daysInCycle: daysInCycle, dayOfCycle: dayOfCycle)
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

nonisolated func httpJSON(_ url: URL, headers: [String: String], method: String = "GET", body: Data? = nil) async throws -> Any {
    var request = URLRequest(url: url, timeoutInterval: 10)
    request.httpMethod = method
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    if let body {
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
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

    static let providerOrder = ["openai", "anthropic", "kimi"]
    static let providerLabels = ["openai": "OpenAI", "anthropic": "Anthropic", "kimi": "Kimi"]

    static let subscriptionOrder = ["claude", "codex", "kimi-code", "cursor"]
    static let subscriptionLabels = ["claude": "Claude", "codex": "Codex (ChatGPT)", "kimi-code": "Kimi Code", "cursor": "Cursor"]
    // Anthropic rate-limits its usage endpoint hard; serve fresh cache instead.
    static let subscriptionMinInterval: [String: TimeInterval] = ["claude": 300, "codex": 60, "kimi-code": 60, "cursor": 60]

    private(set) var detectedSubscriptions: [String] = []

    var cycle: Cycle { CycleMath.current(resetDay: config.cycleResetDay) }

    var configuredProviders: [String] {
        Self.providerOrder.filter { config.providers[$0] != nil }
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

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        load()
        let currentCycle = cycle
        let iso = ISO8601DateFormatter().string(from: Date())

        var newStatuses = statuses
        for name in configuredProviders {
            guard let keys = config.providers[name] else { continue }
            do {
                var status: ProviderStatus
                switch name {
                case "openai": status = try await fetchOpenAI(keys, cycle: currentCycle)
                case "anthropic": status = try await fetchAnthropic(keys, cycle: currentCycle)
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
            if let cached = newSubscriptions[name], let fetchedAt = cached.fetchedAt,
               let date = Self.parseISO(fetchedAt),
               Date().timeIntervalSince(date) < (Self.subscriptionMinInterval[name] ?? 60) {
                continue
            }
            do {
                var status: ProviderStatus
                switch name {
                case "claude": status = try await fetchClaudeSubscription()
                case "codex": status = try await fetchCodexSubscription()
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

    /// Adds/updates a provider key, validates it, and refreshes usage.
    /// Returns nil on success, or the validation error message.
    func addProvider(_ name: String, apiKey: String, adminKey: String?) async -> String? {
        load() // merge with anything the CLI wrote
        config.providers[name] = ProviderKeys(apiKey: apiKey, adminKey: adminKey?.isEmpty == false ? adminKey : nil)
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
            return String(format: "$%.2f spent this cycle", spent)
        }
        if let balance = status.usage?.balance {
            return "\(balance) \(status.usage?.currency ?? "") balance"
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
