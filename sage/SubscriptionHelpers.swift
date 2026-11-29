//
//  SubscriptionHelpers.swift
//  sage
//
//  Shared subscription label extraction, bucket aliasing, and window sorting
//  matching cli/src/subscriptions/index.js.
//

import Foundation

nonisolated func modelLabel(_ value: [String: Any], fallback: String?) -> String? {
    if let scope = value["scope"] as? [String: Any],
       let model = scope["model"] as? [String: Any],
       let name = model["display_name"] as? String, !name.isEmpty { return name }
    if let model = value["model"] as? [String: Any],
       let name = model["display_name"] as? String, !name.isEmpty { return name }
    if let name = value["model_name"] as? String, !name.isEmpty { return name }
    if let name = value["model"] as? String, !name.isEmpty { return name }
    return fallback
}

nonisolated func canonicalBucketKey(_ label: String) -> String {
    switch label.lowercased() {
    case "session", "five_hour", "session (5h)": return "session"
    case "weekly", "weekly_all", "seven_day", "weekly (all models)": return "weekly"
    default: return label.lowercased()
    }
}

nonisolated func windowRank(_ label: String) -> Int {
    let l = label.lowercased()
    if l.contains("week") || l.contains("month") || l.contains("billing") { return 0 }
    if l.contains("session") || l.contains("rate limit") || l.range(of: #"^\d+h "#, options: .regularExpression) != nil {
        return 1
    }
    return 2
}

nonisolated func sortWindows(_ windows: [UsageWindow]?) -> [UsageWindow] {
    var seen = Set<String>()
    return (windows ?? [])
        .filter { window in
            let key = "\(window.category?.rawValue ?? ""):\(canonicalBucketKey(window.label))"
            return seen.insert(key).inserted
        }
        .sorted { windowRank($0.label) < windowRank($1.label) }
}
