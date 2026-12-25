//
//  test-swift.swift
//  sage
//
//  Lightweight native Swift invariant tests compiled directly against sage/*.swift
//  by `make check` / `scripts/check.sh`.
//

import Foundation

private var failures = 0
private var passed = 0

private func check(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if condition {
        passed += 1
    } else {
        failures += 1
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
    }
}

@main
struct SageSwiftTests {
    static func main() async {
        testCacheErrorIsolation()
        testNSNullSafetyInClaudeCredits()
        testBigQueryStrictParsing()
        testCycleMathMonthClamping()
        testResetDurationFormatting()
        testProviderAutoDiscoveryPrecedence()
        testProviderKeysAdminAndModeSwitch()
        testSortWindowsAliasDedup()
        await testAnthropicCostReportCentsAndPagination()
        await testOpenAICostsPagination()
        await testGCPMonitoringPagination()
        testNumberHelperZeroOneAndBool()
        await testAntigravityNullFractionAndZeroOne()
        testWritePrivateFileDirPermissions()
        await testGeminiMonitoringNetUsageFailure()
        await testGeminiMonitoringLimitFailure()
        testStrictHTTPJSONDecoding()

        if failures > 0 {
            fputs("Swift tests: \(passed) passed, \(failures) failed\n", stderr)
            exit(1)
        }
        print("Swift tests: \(passed) assertions passed, 0 failed")
    }

    static func testCacheErrorIsolation() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sage-swift-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SageStore(directory: dir, autoLoad: false)
        let okStatus = ProviderStatus(
            ok: true,
            usageAvailable: true,
            usage: UsageInfo(spent: 14.5, currency: "USD"),
            note: nil,
            error: nil,
            fetchedAt: "2026-11-29T12:00:00Z")
        store.recordResult(for: .openai, result: .success(okStatus), fetchedAt: "2026-11-29T12:00:00Z")

        // Transient offline failure keeps stale data in memory WITHOUT poisoning cache.json.
        store.recordResult(for: .openai, result: .failure(ProviderError.message("The Internet connection appears to be offline.")))
        check(store.statuses[.openai]?.stale == true, "offline failure should mark in-memory status stale")
        check(store.statuses[.openai]?.usage?.spent == 14.5, "offline failure should preserve cached spend in memory")

        let cacheData = try? Data(contentsOf: store.cacheURL)
        let cache = cacheData.flatMap { try? JSONDecoder().decode(SageCache.self, from: $0) }
        check(cache?.api?["openai"]?.ok == true, "cache.json must retain ok == true after failure")
        check(cache?.api?["openai"]?.error == nil, "cache.json must never persist error strings")
        check(cache?.api?["openai"]?.stale == nil, "cache.json must never persist stale flag")

        // Auth failure hides stale data in memory while leaving last good cache untouched.
        store.recordResult(for: .openai, result: .failure(ProviderError.http(401, "Invalid API key")))
        check(store.statuses[.openai]?.ok == false, "401 auth failure should set ok == false in memory")
        check(store.statuses[.openai]?.stale == nil, "401 auth failure should not mark status as stale")

        // Loading a poisoned cache file must discard entries with error != nil or ok == false.
        let poisoned = """
        {
          "api": {
            "openai": { "ok": true, "error": "poisoned", "fetchedAt": "2026-11-29T12:00:00Z" },
            "kimi": { "ok": true, "usage": { "balance": 12.0, "currency": "CNY" }, "fetchedAt": "2026-11-29T12:00:00Z" }
          },
          "subscriptions": {
            "claude": { "ok": false, "error": "expired", "fetchedAt": "2026-11-29T12:00:00Z" }
          }
        }
        """
        try? writePrivateFile(Data(poisoned.utf8), to: store.cacheURL)
        store.load()
        check(store.statuses[.openai] == nil, "poisoned cache entry with error must be ignored on load")
        check(store.statuses[.kimi]?.usage?.balance == 12.0, "valid cached entry must load cleanly")
        check(store.subscriptionStatuses[.claude] == nil, "poisoned ok:false subscription cache entry must be ignored")
    }

    static func testNSNullSafetyInClaudeCredits() {
        let payload: [String: Any] = [
            "extra_usage": [
                "is_enabled": true,
                "used_credits": NSNull(),
                "monthly_limit": NSNull(),
                "currency": "USD",
            ],
        ]
        let parsed = parseClaudeUsage(payload, plan: "Max")
        check(parsed.credits?.used == nil, "NSNull used_credits must decode as nil, never \"<null>\"")
        check(parsed.credits?.limit == nil, "NSNull monthly_limit must decode as nil, never \"<null>\"")
        check(jsonString(NSNull()) == nil, "jsonString(NSNull()) must return nil")
        check(jsonString(42.5) == "42.5", "jsonString(Double) must format numeric values")
    }

    static func testBigQueryStrictParsing() {
        let valid = try? parseBigQuerySpend(["jobComplete": true, "rows": [["f": [["v": "14.376"], ["v": "USD"]]]]])
        check(valid?.spent == 14.38 && valid?.currency == "USD", "BigQuery valid spend should round to cents")

        let empty = try? parseBigQuerySpend(["jobComplete": true, "rows": [["f": [["v": NSNull()], ["v": NSNull()]]]]])
        check(empty?.spent == 0 && empty?.currency == "USD", "BigQuery SQL NULL should evaluate to 0 USD")

        var threwOnMalformed = false
        do {
            _ = try parseBigQuerySpend(["jobComplete": true, "rows": [["f": [["v": "corrupted-value"]]]]])
        } catch {
            threwOnMalformed = true
        }
        check(threwOnMalformed, "BigQuery malformed non-null spend must throw instead of silently returning 0")
    }

    static func testCycleMathMonthClamping() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let march29 = cal.date(from: DateComponents(year: 2026, month: 3, day: 29, hour: 12))!
        let cycle = CycleMath.current(resetDay: 31, now: march29, calendar: cal)
        let startComps = cal.dateComponents([.year, .month, .day], from: cycle.start)
        let endComps = cal.dateComponents([.year, .month, .day], from: cycle.end)
        check(startComps.year == 2026 && startComps.month == 2 && startComps.day == 28,
              "resetDay 31 on 2026-03-29 must clamp cycle start to 2026-02-28")
        check(endComps.year == 2026 && endComps.month == 3 && endComps.day == 31,
              "resetDay 31 on 2026-03-29 must end on 2026-03-31")
        check(cycle.endDateString(calendar: cal) == "2026-03-31", "endDateString must match 2026-03-31")
    }

    static func testResetDurationFormatting() {
        let base = parseISO8601("2026-11-29T12:00:00Z")!
        let almostTwoHours = formatISO8601(base.addingTimeInterval(119 * 60 + 50))
        check(formatResetDuration(almostTwoHours, now: base) == "2h 0m", "1h 59m 50s must roll over to 2h 0m, never 1h 60m")
        let threeDaysFourHours = formatISO8601(base.addingTimeInterval((3 * 24 + 4) * 3600))
        check(formatResetDuration(threeDaysFourHours, now: base) == "3d 4h", "76h must format as 3d 4h")
    }

    static func testProviderAutoDiscoveryPrecedence() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("sage-gcp-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }

        let gcloudDir = home.appendingPathComponent(".config/gcloud/configurations")
        try? FileManager.default.createDirectory(at: gcloudDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: home.appendingPathComponent(".config/gcloud/credentials.db").path, contents: Data())
        try? "[core]\nproject = ambient-gcloud-proj\n".write(
            to: gcloudDir.appendingPathComponent("config_default"), atomically: true, encoding: .utf8)

        let saURL = home.appendingPathComponent("sa.json")
        try? "{\"type\":\"service_account\",\"project_id\":\"sa-own-proj\"}".write(to: saURL, atomically: true, encoding: .utf8)

        // Explicit serviceAccountPath must NOT inherit ambient gcloud projectId or useAdc.
        let explicit = SageStore.discoverEffectiveProviders(
            configured: ["gemini": ProviderKeys(serviceAccountPath: saURL.path)],
            env: [:],
            home: home)
        check(explicit[.gemini]?.serviceAccountPath == saURL.path, "explicit SA path must be preserved")
        check(explicit[.gemini]?.projectId == nil, "ambient gcloud project must NOT merge into explicit SA config")
        check(explicit[.gemini]?.useAdc == nil, "ambient useAdc must NOT merge into explicit SA config")

        // GOOGLE_APPLICATION_CREDENTIALS alone discovers Gemini from SA JSON without gcloud.
        let emptyHome = FileManager.default.temporaryDirectory.appendingPathComponent("sage-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: emptyHome) }
        let envSa = SageStore.discoverEffectiveProviders(
            configured: [:],
            env: ["GOOGLE_APPLICATION_CREDENTIALS": saURL.path],
            home: emptyHome)
        check(envSa[.gemini]?.projectId == "sa-own-proj", "GOOGLE_APPLICATION_CREDENTIALS alone should read project_id from SA JSON")
        check(envSa[.gemini]?.useAdc == true, "GOOGLE_APPLICATION_CREDENTIALS alone should enable GCP fetch")
    }

    static func testProviderKeysAdminAndModeSwitch() {
        check(ProviderKeys(adminKey: "sk-admin").canSave(for: .openai), "OpenAI must allow admin-key-only save")
        check(ProviderKeys(adminKey: "sk-ant-admin").canSave(for: .anthropic), "Anthropic must allow admin-key-only save")
        check(!ProviderKeys(adminKey: "sk-admin").canSave(for: .kimi), "Kimi must still require apiKey")

        let existing = ProviderKeys(serviceAccountPath: "/tmp/old-sa.json")
        let switchedToAdc = ProviderKeys(useAdc: true).merged(over: existing)
        check(switchedToAdc.useAdc == true && switchedToAdc.serviceAccountPath == nil,
              "switching to ADC must clear stale serviceAccountPath")
        let switchedBack = ProviderKeys(serviceAccountPath: "/tmp/new-sa.json").merged(over: switchedToAdc)
        check(switchedBack.serviceAccountPath == "/tmp/new-sa.json" && switchedBack.useAdc == nil,
              "switching to service account must clear stale useAdc")
    }

    static func testSortWindowsAliasDedup() {
        let sorted = sortWindows([
            UsageWindow(label: "Session (5h)", usedPercent: 5, resetsAt: nil),
            UsageWindow(label: "session", usedPercent: 5, resetsAt: nil),
            UsageWindow(label: "Weekly (all models)", usedPercent: 40, resetsAt: nil),
            UsageWindow(label: "weekly_all", usedPercent: 40, resetsAt: nil),
        ])
        check(sorted.map(\.label) == ["Weekly (all models)", "Session (5h)"],
              "sortWindows must deduplicate aliases and put Weekly before Session")
    }

    static func testAnthropicCostReportCentsAndPagination() async {
        let start = parseISO8601("2026-11-01T00:00:00Z")!
        let end = parseISO8601("2026-12-01T00:00:00Z")!
        let cycle = Cycle(start: start, end: end, daysInCycle: 30, dayOfCycle: 15)

        nonisolated final class Counter: @unchecked Sendable {
            nonisolated(unsafe) var urls: [URL] = []
        }
        let counter = Counter()

        let spent = try? await fetchAnthropicCostReport(adminKey: "sk-ant-admin-test", cycle: cycle) { url, _ in
            counter.urls.append(url)
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let page = comps?.queryItems?.first(where: { $0.name == "page" })?.value
            if page == nil {
                return Data("""
                {
                  "data": [
                    { "results": [{ "amount": "41280.000000" }, { "amount": "150.500000" }] }
                  ],
                  "has_more": true,
                  "next_page": "cursor_page_2"
                }
                """.utf8)
            }
            return Data("""
            {
              "data": [
                { "results": [{ "amount": "249.500000" }, { "amount": "", "cost_usd": "3.20" }] }
              ],
              "has_more": false,
              "next_page": null
            }
            """.utf8)
        }

        check(spent == 420.0, "Anthropic 2-page cost report should convert cents amount to USD and support cost_usd fallback (got \(String(describing: spent)))")
        check(counter.urls.count == 2, "Anthropic cost report should follow 2 pages")
        let firstItems = URLComponents(url: counter.urls[0], resolvingAgainstBaseURL: false)?.queryItems ?? []
        let secondItems = URLComponents(url: counter.urls[1], resolvingAgainstBaseURL: false)?.queryItems ?? []
        check(firstItems.first(where: { $0.name == "limit" })?.value == "31", "Anthropic cost report must pass limit=31")
        check(secondItems.first(where: { $0.name == "page" })?.value == "cursor_page_2", "Anthropic page 2 must pass page=cursor_page_2")
    }

    static func testOpenAICostsPagination() async {
        let start = parseISO8601("2026-11-01T00:00:00Z")!
        let end = parseISO8601("2026-12-01T00:00:00Z")!
        let cycle = Cycle(start: start, end: end, daysInCycle: 30, dayOfCycle: 15)

        let result = try? await fetchOpenAICosts(adminKey: "sk-admin-test", cycle: cycle) { url, _ in
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let page = comps?.queryItems?.first(where: { $0.name == "page" })?.value
            if page == nil {
                return Data("""
                {
                  "data": [{ "results": [{ "amount": { "value": 12.345, "currency": "USD" } }] }],
                  "has_more": true,
                  "next_page": "oai_page_2"
                }
                """.utf8)
            }
            return Data("""
            {
              "data": [{ "results": [{ "amount": { "value": 7.655, "currency": "USD" } }] }],
              "has_more": false
            }
            """.utf8)
        }

        check(result?.spent == 20.0 && result?.currency == "USD",
              "OpenAI 2-page cost report should sum both pages (got \(String(describing: result)))")
    }

    static func testGCPMonitoringPagination() async {
        nonisolated final class Counter: @unchecked Sendable {
            nonisolated(unsafe) var urls: [URL] = []
        }
        let counter = Counter()

        let series = try? await fetchAllMonitoringTimeSeries(
            projectId: "demo-proj",
            queryItems: [("filter", "metric.type=\"test\"")],
            headers: ["Authorization": "Bearer tok"]
        ) { url, _ in
            counter.urls.append(url)
            let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "pageToken" })?.value
            if token == nil {
                return Data("""
                {
                  "timeSeries": [{ "points": [{ "value": { "int64Value": "100" } }] }],
                  "nextPageToken": "gcp-page-2"
                }
                """.utf8)
            }
            return Data("""
            {
              "timeSeries": [{ "points": [{ "value": { "int64Value": "250" } }] }]
            }
            """.utf8)
        }

        check(series?.count == 2, "GCP Monitoring pagination should aggregate both pages")
        check(counter.urls.count == 2, "GCP Monitoring pagination should issue 2 requests")
        let p2Token = URLComponents(url: counter.urls[1], resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "pageToken" })?.value
        check(p2Token == "gcp-page-2", "GCP Monitoring page 2 must pass pageToken=gcp-page-2")
    }

    static func testNumberHelperZeroOneAndBool() {
        let raw = Data("{\"zero\": 0, \"one\": 1, \"t\": true, \"f\": false, \"n\": null}".utf8)
        let json = (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        check(number(json["zero"]) == 0.0, "number() must preserve JSON 0 (not misclassify NSNumber(0) as Bool)")
        check(number(json["one"]) == 1.0, "number() must preserve JSON 1 (not misclassify NSNumber(1) as Bool)")
        check(number(json["t"]) == nil, "number() must reject JSON true")
        check(number(json["f"]) == nil, "number() must reject JSON false")
        check(number(json["n"]) == nil, "number() must reject JSON null")
    }

    static func testAntigravityNullFractionAndZeroOne() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sage-agy-swift-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let snapURL = dir.appendingPathComponent("antigravity.json")
        let snapJSON = """
        {
          "planTier": "Pro",
          "updatedAt": "2026-11-29T12:00:00.000Z",
          "quota": {
            "ai-credits": { "remaining_fraction": null, "remaining_amount": 450, "reset_in_seconds": null },
            "exhausted-5h": { "remaining_fraction": 0 },
            "fresh-weekly": { "remaining_fraction": 1 }
          }
        }
        """
        try? Data(snapJSON.utf8).write(to: snapURL)
        setenv("SAGE_ANTIGRAVITY_SNAPSHOT", snapURL.path, 1)
        defer { unsetenv("SAGE_ANTIGRAVITY_SNAPSHOT") }

        let status = try? await fetchAntigravitySubscription()
        let byLabel = Dictionary(uniqueKeysWithValues: (status?.windows ?? []).map { ($0.label, $0) })
        check(byLabel["AI Credits"]?.usedPercent == nil && byLabel["AI Credits"]?.remaining == 450.0,
              "Antigravity Swift parser must preserve remaining_amount=450 when remaining_fraction is null")
        check(byLabel["Exhausted (5h)"]?.usedPercent == 100.0,
              "Antigravity Swift parser must preserve remaining_fraction=0 as 100% used")
        check(byLabel["Fresh Weekly"]?.usedPercent == 0.0,
              "Antigravity Swift parser must preserve remaining_fraction=1 as 0% used")
    }

    static func testWritePrivateFileDirPermissions() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("sage-priv-swift-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default

        let shared = base.appendingPathComponent("shared")
        try? fm.createDirectory(at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shared.path)
        try? writePrivateFile(Data("{\"ok\":true}".utf8), to: shared.appendingPathComponent("out.json"))
        let sharedPerms = (try? fm.attributesOfItem(atPath: shared.path)[.posixPermissions] as? Int) ?? 0
        check((sharedPerms & 0o777) == 0o755, "writePrivateFile must not mutate pre-existing non-.sage dir permissions")

        let sageDir = base.appendingPathComponent(".sage")
        try? fm.createDirectory(at: sageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sageDir.path)
        try? writePrivateFile(Data("{\"ok\":true}".utf8), to: sageDir.appendingPathComponent("config.json"))
        let sagePerms = (try? fm.attributesOfItem(atPath: sageDir.path)[.posixPermissions] as? Int) ?? 0
        check((sagePerms & 0o777) == 0o700, "writePrivateFile must enforce 0700 on .sage dir")
    }

    static func testGeminiMonitoringNetUsageFailure() async {
        let start = parseISO8601("2026-11-01T00:00:00Z")!
        let end = parseISO8601("2026-12-01T00:00:00Z")!
        let cycle = Cycle(start: start, end: end, daysInCycle: 30, dayOfCycle: 15)

        let result = try? await fetchGeminiMonitoring(
            projectId: "demo-proj",
            cycle: cycle,
            headers: ["Authorization": "Bearer tok"]
        ) { url, _ in
            let filter = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "filter" })?.value ?? ""
            if filter.contains("net_usage") {
                throw ProviderError.http(403, "monitoring permission denied")
            }
            if filter.contains("quota/limit") {
                return Data("""
                {
                  "timeSeries": [{
                    "metric": {
                      "labels": {
                        "quota_metric": "generativelanguage.googleapis.com/generate_content_requests",
                        "limit_name": "GenerateContentRequestsPerMinutePerProjectPerBaseModel",
                        "base_model": "gemini-4-hydrogen"
                      }
                    },
                    "points": [{ "value": { "int64Value": "60" } }]
                  }]
                }
                """.utf8)
            }
            return Data("{\"timeSeries\": []}".utf8)
        }

        check(result?.usageAvailable == false, "fetchGeminiMonitoring must mark usageAvailable=false when net_usage fails")
        check(result?.usageError?.contains("monitoring permission denied") == true, "fetchGeminiMonitoring must surface net_usage error")
        check(result?.limitError == nil, "fetchGeminiMonitoring should leave limitError nil when quota/limit succeeds")
        check(result?.quotas.count == 1, "fetchGeminiMonitoring should preserve quota limits without fabricated usage")
        check(result?.quotas.first?.usedPercent == nil && result?.quotas.first?.remaining == nil,
              "fetchGeminiMonitoring must not fabricate 0% used / 100% remaining when net_usage fails")
    }

    static func testGeminiMonitoringLimitFailure() async {
        let start = parseISO8601("2026-11-01T00:00:00Z")!
        let end = parseISO8601("2026-12-01T00:00:00Z")!
        let cycle = Cycle(start: start, end: end, daysInCycle: 30, dayOfCycle: 15)

        let result = try? await fetchGeminiMonitoring(
            projectId: "demo-proj",
            cycle: cycle,
            headers: ["Authorization": "Bearer tok"]
        ) { url, _ in
            let filter = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "filter" })?.value ?? ""
            if filter.contains("quota/limit") {
                throw ProviderError.http(403, "quota limit permission denied")
            }
            return Data("{\"timeSeries\": []}".utf8)
        }

        check(result?.usageAvailable == false, "fetchGeminiMonitoring must mark usageAvailable=false when quota/limit fails")
        check(result?.usageError == nil, "fetchGeminiMonitoring should leave usageError nil when net_usage succeeds")
        check(result?.limitError?.contains("quota limit permission denied") == true, "fetchGeminiMonitoring must surface quota/limit error")
        check(result?.quotas.isEmpty == true, "fetchGeminiMonitoring should return empty quotas when quota/limit fails")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sage-warn-swift-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SageStore(directory: dir, autoLoad: false)
        store.recordResult(for: .gemini, result: .success(ProviderStatus(
            ok: true,
            usageAvailable: false,
            usage: UsageInfo(requests: 1220),
            quotas: [],
            note: "quota limits unavailable: 403: quota limit permission denied",
            error: nil,
            fetchedAt: nil)))
        check(store.usageText(for: .gemini) == "1,220 reqs this cycle",
              "usageText should keep showing request count when requests succeeded")
        check(store.usageWarning(for: .gemini)?.contains("quota limits unavailable:") == true,
              "usageWarning must surface quota error note when usage metrics are present and usageAvailable=false")

        store.recordResult(for: .gemini, result: .success(ProviderStatus(
            ok: true,
            usageAvailable: true,
            usage: UsageInfo(requests: 1220),
            quotas: [],
            note: "Cloud Monitoring quotas/requests",
            error: nil,
            fetchedAt: nil)))
        check(store.usageWarning(for: .gemini) == nil,
              "usageWarning must be nil when usageAvailable=true")

        store.recordResult(for: .gemini, result: .success(ProviderStatus(
            ok: true,
            usageAvailable: false,
            usage: nil,
            quotas: [],
            note: "quota limits unavailable: 403",
            error: nil,
            fetchedAt: nil)))
        check(store.usageWarning(for: .gemini) == nil,
              "usageWarning must be nil when usage is nil (usageText already renders note)")
    }

    static func testStrictHTTPJSONDecoding() {
        var threwOnHTML = false
        do {
            _ = try decodeHTTPJSON(Data("<html><body>Sign in</body></html>".utf8))
        } catch {
            threwOnHTML = true
        }
        check(threwOnHTML, "decodeHTTPJSON must throw on non-empty non-JSON HTTP 200 bodies")

        var threwOnArray = false
        do {
            _ = try decodeHTTPJSONObject(Data("[1, 2, 3]".utf8))
        } catch {
            threwOnArray = true
        }
        check(threwOnArray, "decodeHTTPJSONObject must throw when JSON root is not an object")

        let emptyObj = try? decodeHTTPJSONObject(Data())
        check(emptyObj?.isEmpty == true, "decodeHTTPJSONObject should allow empty response bodies")
    }
}
