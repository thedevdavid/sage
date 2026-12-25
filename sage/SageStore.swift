//
//  SageStore.swift
//  sage
//
//  Local state: reads ~/.sage/config.json (written by the sage CLI),
//  fetches provider/subscription usage, and mirrors ~/.sage/cache.json
//  (strictly last successful fetch per source — errors are never cached).
//

import Foundation

@Observable
final class SageStore {
    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".sage")
    static var directory: URL { defaultDirectory }

    let directoryURL: URL
    var configURL: URL { directoryURL.appendingPathComponent("config.json") }
    var cacheURL: URL { directoryURL.appendingPathComponent("cache.json") }

    private(set) var config = SageConfig()
    private(set) var statuses: [ApiProvider: ProviderStatus] = [:]
    private(set) var subscriptionStatuses: [SubscriptionSource: ProviderStatus] = [:]
    private(set) var detectedSubscriptions: [SubscriptionSource] = []
    var isRefreshing = false

    // Strictly last successful fetches written to ~/.sage/cache.json.
    private var cachedApiSuccesses: [ApiProvider: ProviderStatus] = [:]
    private var cachedSubscriptionSuccesses: [SubscriptionSource: ProviderStatus] = [:]

    init(directory: URL = SageStore.defaultDirectory, autoLoad: Bool = true) {
        self.directoryURL = directory
        if autoLoad { load() }
    }

    var cycle: Cycle { CycleMath.current(resetDay: config.cycleResetDay) }

    static func discoverEffectiveProviders(
        configured: [String: ProviderKeys],
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [ApiProvider: ProviderKeys] {
        var merged: [ApiProvider: ProviderKeys] = [:]
        for provider in ApiProvider.allCases {
            if let existing = configured[provider.rawValue] {
                let cleaned = existing.trimmed()
                if !cleaned.isEmpty { merged[provider] = cleaned }
            }
        }

        func mergeFallback(_ provider: ApiProvider, _ fallback: ProviderKeys) {
            let cleaned = fallback.trimmed()
            guard !cleaned.isEmpty else { return }
            if let existing = merged[provider] {
                merged[provider] = existing.merged(over: cleaned)
            } else {
                merged[provider] = cleaned
            }
        }

        mergeFallback(.openai, ProviderKeys(apiKey: env["OPENAI_API_KEY"], adminKey: env["OPENAI_ADMIN_KEY"]))
        mergeFallback(.anthropic, ProviderKeys(apiKey: env["ANTHROPIC_API_KEY"], adminKey: env["ANTHROPIC_ADMIN_KEY"]))

        let envGeminiKey = (env["GEMINI_API_KEY"]?.isEmpty == false ? env["GEMINI_API_KEY"] : nil) ?? env["GOOGLE_API_KEY"]
        let gcpTable = env["SAGE_GEMINI_BILLING_TABLE"]
        let explicitServiceAccount = merged[.gemini]?.serviceAccountPath != nil

        var envGemini = ProviderKeys(apiKey: envGeminiKey)
        if explicitServiceAccount {
            // Explicit --service-account configs own their own project; never merge
            // ambient gcloud defaults over them.
            envGemini.billingTable = gcpTable
        } else if let saPath = envServiceAccountPath(env: env, home: home) {
            envGemini.projectId = readEnvGcpProject(env: env) ?? readCredentialProject(at: saPath, home: home)
            envGemini.billingTable = gcpTable
            envGemini.useAdc = true
        } else if hasGcloudCliOrAdcCredentials(env: env, home: home) {
            let gcpProject = gcloudDefaultProject(env: env, home: home)
            envGemini.projectId = gcpProject
            envGemini.billingTable = gcpTable
            if gcpProject != nil || gcpTable?.isEmpty == false {
                envGemini.useAdc = true
            }
        }
        mergeFallback(.gemini, envGemini)

        let envKimiKey = (env["MOONSHOT_API_KEY"]?.isEmpty == false ? env["MOONSHOT_API_KEY"] : nil) ?? env["KIMI_API_KEY"]
        mergeFallback(.kimi, ProviderKeys(apiKey: envKimiKey))

        return merged
    }

    var effectiveProviders: [ApiProvider: ProviderKeys] {
        Self.discoverEffectiveProviders(configured: config.providers)
    }

    var configuredProviders: [ApiProvider] {
        let providers = effectiveProviders
        return ApiProvider.allCases.filter { providers[$0] != nil }
    }

    func canRemove(_ provider: ApiProvider) -> Bool {
        config.providers[provider.rawValue] != nil
    }

    func load() {
        if let data = try? Data(contentsOf: configURL),
           let decoded = try? JSONDecoder().decode(SageConfig.self, from: data) {
            config = decoded
        }
        detectedSubscriptions = SubscriptionSource.allCases.filter { $0.isAvailable() }
        loadCacheFromDisk()
        statuses = cachedApiSuccesses
        subscriptionStatuses = cachedSubscriptionSuccesses
    }

    private func loadCacheFromDisk() {
        cachedApiSuccesses = [:]
        cachedSubscriptionSuccesses = [:]
        guard let data = try? Data(contentsOf: cacheURL) else { return }

        if let cache = try? JSONDecoder().decode(SageCache.self, from: data),
           cache.api != nil || cache.subscriptions != nil {
            for (rawKey, status) in cache.api ?? [:] {
                if let provider = ApiProvider(rawValue: rawKey), status.isCacheableSuccess {
                    cachedApiSuccesses[provider] = status.cleanedForCache()
                }
            }
            for (rawKey, status) in cache.subscriptions ?? [:] {
                if let source = SubscriptionSource(rawValue: rawKey), status.isCacheableSuccess {
                    var clean = status.cleanedForCache()
                    clean.windows = sortWindows(clean.windows)
                    cachedSubscriptionSuccesses[source] = clean
                }
            }
        } else if let flat = try? JSONDecoder().decode([String: ProviderStatus].self, from: data) {
            for (rawKey, status) in flat {
                if let provider = ApiProvider(rawValue: rawKey), status.isCacheableSuccess {
                    cachedApiSuccesses[provider] = status.cleanedForCache()
                }
            }
        }
    }

    func refresh(force: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        load()
        let currentCycle = cycle
        let iso = formatISO8601(Date())

        var newStatuses: [ApiProvider: ProviderStatus] = [:]
        let providers = effectiveProviders
        for provider in configuredProviders {
            guard let keys = providers[provider] else { continue }
            do {
                var status = try await provider.fetchStatus(keys: keys, cycle: currentCycle)
                status.fetchedAt = iso
                status.error = nil
                status.stale = nil
                cachedApiSuccesses[provider] = status
                newStatuses[provider] = status
            } catch {
                newStatuses[provider] = failureStatus(
                    for: error,
                    cached: cachedApiSuccesses[provider],
                    isSubscription: false)
            }
        }
        statuses = newStatuses

        var newSubscriptions: [SubscriptionSource: ProviderStatus] = [:]
        for source in detectedSubscriptions {
            if !force,
               let cached = cachedSubscriptionSuccesses[source],
               let fetchedAt = cached.fetchedAt,
               let date = parseISO8601(fetchedAt),
               Date().timeIntervalSince(date) < source.minInterval {
                newSubscriptions[source] = cached
                continue
            }
            do {
                var status = try await source.fetchStatus()
                status.fetchedAt = iso
                status.error = nil
                status.stale = nil
                status.windows = sortWindows(status.windows)
                cachedSubscriptionSuccesses[source] = status
                newSubscriptions[source] = status
            } catch {
                newSubscriptions[source] = failureStatus(
                    for: error,
                    cached: cachedSubscriptionSuccesses[source],
                    isSubscription: true)
            }
        }
        subscriptionStatuses = newSubscriptions

        saveCache()
    }

    func failureStatus(for error: Error, cached: ProviderStatus?, isSubscription: Bool) -> ProviderStatus {
        if !isAuthFailure(error), let cached, cached.isCacheableSuccess {
            return cached.markedStale(error: error.localizedDescription)
        }
        return ProviderStatus(
            ok: false,
            usageAvailable: false,
            usage: nil,
            note: nil,
            error: error.localizedDescription,
            stale: nil,
            fetchedAt: nil,
            kind: isSubscription ? "subscription" : nil,
            plan: nil,
            windows: isSubscription ? [] : nil,
            credits: nil)
    }

    /// Persists strictly the last successful fetches to cache.json.
    func recordResult(for provider: ApiProvider, result: Result<ProviderStatus, Error>, fetchedAt: String = formatISO8601(Date())) {
        switch result {
        case .success(var status):
            status.fetchedAt = fetchedAt
            status.error = nil
            status.stale = nil
            cachedApiSuccesses[provider] = status
            statuses[provider] = status
        case .failure(let error):
            statuses[provider] = failureStatus(for: error, cached: cachedApiSuccesses[provider], isSubscription: false)
        }
        saveCache()
    }

    func recordSubscriptionResult(for source: SubscriptionSource, result: Result<ProviderStatus, Error>, fetchedAt: String = formatISO8601(Date())) {
        switch result {
        case .success(var status):
            status.fetchedAt = fetchedAt
            status.error = nil
            status.stale = nil
            status.windows = sortWindows(status.windows)
            cachedSubscriptionSuccesses[source] = status
            subscriptionStatuses[source] = status
        case .failure(let error):
            subscriptionStatuses[source] = failureStatus(for: error, cached: cachedSubscriptionSuccesses[source], isSubscription: true)
        }
        saveCache()
    }

    private func saveCache() {
        let apiDict = Dictionary(uniqueKeysWithValues: cachedApiSuccesses.map { ($0.key.rawValue, $0.value.cleanedForCache()) })
        let subDict = Dictionary(uniqueKeysWithValues: cachedSubscriptionSuccesses.map { ($0.key.rawValue, $0.value.cleanedForCache()) })
        guard let data = try? JSONEncoder.pretty.encode(SageCache(api: apiDict, subscriptions: subDict)) else { return }
        try? writePrivateFile(data, to: cacheURL)
    }

    private func saveConfig() {
        guard let data = try? JSONEncoder.pretty.encode(config) else { return }
        try? writePrivateFile(data, to: configURL)
    }

    /// Validates input format, persists merged provider credentials, and validates
    /// this provider directly (never skipped even while a background refresh runs).
    func addProvider(_ provider: ApiProvider, keys: ProviderKeys) async -> String? {
        let scoped = keys.scoped(for: provider)
        guard scoped.canSave(for: provider) else {
            return "no credentials provided"
        }
        if provider == .gemini {
            if let table = scoped.billingTable {
                do { _ = try validBillingTable(table) }
                catch { return error.localizedDescription }
            }
            if let saPath = scoped.serviceAccountPath {
                let expanded = (saPath as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: expanded) else {
                    return "service account JSON file not found: \(expanded)"
                }
            }
        }

        load() // merge with anything the CLI wrote
        let merged = scoped.merged(over: config.providers[provider.rawValue])
        config.providers[provider.rawValue] = merged
        saveConfig()

        let effective = effectiveProviders[provider] ?? merged
        do {
            let status = try await provider.fetchStatus(keys: effective, cycle: cycle)
            recordResult(for: provider, result: .success(status))
            return nil
        } catch {
            recordResult(for: provider, result: .failure(error))
            return error.localizedDescription
        }
    }

    func removeProvider(_ provider: ApiProvider) {
        load()
        config.providers[provider.rawValue] = nil
        saveConfig()
        statuses[provider] = nil
        cachedApiSuccesses[provider] = nil
        saveCache()
    }

    func usageText(for provider: ApiProvider) -> String {
        guard let status = statuses[provider] else { return "no data yet" }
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
        if status.stale == true, status.ok, let note = status.note { return note }
        if let error = status.error { return "error: \(error)" }
        if let note = status.note { return note }
        return "no usage data"
    }

    func usageWarning(for provider: ApiProvider) -> String? {
        guard let status = statuses[provider],
              status.ok,
              status.error == nil,
              status.usageAvailable == false,
              let note = status.note,
              !note.isEmpty
        else { return nil }
        let renderedUsageMetrics = status.usage?.spent != nil
            || status.usage?.balance != nil
            || status.usage?.requests != nil
        return renderedUsageMetrics ? note : nil
    }

    func isStale(_ provider: ApiProvider) -> Bool {
        statuses[provider]?.stale == true
    }

    func hasError(_ provider: ApiProvider) -> Bool {
        statuses[provider]?.error != nil
    }
}

private extension JSONEncoder {
    static let pretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}
