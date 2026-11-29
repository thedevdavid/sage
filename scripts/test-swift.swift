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
    static func main() {
        testCacheErrorIsolation()
        testNSNullSafetyInClaudeCredits()
        testBigQueryStrictParsing()
        testCycleMathMonthClamping()
        testResetDurationFormatting()
        testProviderAutoDiscoveryPrecedence()
        testProviderKeysAdminAndModeSwitch()
        testSortWindowsAliasDedup()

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
}
