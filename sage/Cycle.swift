//
//  Cycle.swift
//  sage
//
//  Billing-cycle date math, shared ISO-8601 parsing, and reset-duration formatting
//  matching cli/src/cycle.js and cli/src/format.js.
//

import Foundation

struct Cycle: Equatable {
    let start: Date
    let end: Date
    let daysInCycle: Int
    let dayOfCycle: Int

    var daysLeft: Int { max(0, daysInCycle - dayOfCycle) }

    func endDateString(calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: end)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    var endDateString: String { endDateString(calendar: .current) }
}

enum CycleMath {
    static func current(resetDay: Int, now: Date = Date(), calendar: Calendar = .current) -> Cycle {
        let clampedDay = min(31, max(1, resetDay))

        func firstOfMonth(year: Int, month: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: 1))!
        }

        func resetDate(year: Int, month: Int) -> Date {
            let monthStart = firstOfMonth(year: year, month: month)
            let days = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 28
            return calendar.date(from: DateComponents(year: year, month: month, day: min(clampedDay, days)))!
        }

        let today = calendar.startOfDay(for: now)
        var comps = calendar.dateComponents([.year, .month], from: today)
        var start = resetDate(year: comps.year!, month: comps.month!)
        if today < start {
            // Anchor month subtraction on the 1st of the month so day-31 never overflows.
            let prevFirst = calendar.date(byAdding: .month, value: -1, to: firstOfMonth(year: comps.year!, month: comps.month!))!
            comps = calendar.dateComponents([.year, .month], from: prevFirst)
            start = resetDate(year: comps.year!, month: comps.month!)
        }
        let startComps = calendar.dateComponents([.year, .month], from: start)
        let nextFirst = calendar.date(byAdding: .month, value: 1, to: firstOfMonth(year: startComps.year!, month: startComps.month!))!
        let nextComps = calendar.dateComponents([.year, .month], from: nextFirst)
        let end = resetDate(year: nextComps.year!, month: nextComps.month!)
        let daysInCycle = max(1, calendar.dateComponents([.day], from: start, to: end).day ?? 30)
        let dayOfCycle = max(1, (calendar.dateComponents([.day], from: start, to: today).day ?? 0) + 1)
        return Cycle(start: start, end: end, daysInCycle: daysInCycle, dayOfCycle: dayOfCycle)
    }
}

nonisolated func parseISO8601(_ string: String) -> Date? {
    let withFractional = ISO8601DateFormatter()
    withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFractional.date(from: string) { return date }
    return ISO8601DateFormatter().date(from: string)
}

nonisolated func formatISO8601(_ date: Date) -> String {
    ISO8601DateFormatter().string(from: date)
}

nonisolated func isoFromUnix(_ value: Any?) -> String? {
    guard let raw = number(value) else { return nil }
    return formatISO8601(Date(timeIntervalSince1970: raw))
}

nonisolated func formatResetDuration(_ resetsAt: String?, now: Date = Date()) -> String? {
    guard let resetsAt, let date = parseISO8601(resetsAt) else { return nil }
    let diff = date.timeIntervalSince(now)
    if diff <= 0 { return "soon" }
    let totalMinutes = Int((diff / 60).rounded())
    if totalMinutes <= 0 { return "soon" }
    let totalHours = totalMinutes / 60
    let minutes = totalMinutes % 60
    if totalHours >= 24 * 7 {
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
    if totalHours >= 24 {
        let days = totalHours / 24
        let hours = totalHours % 24
        return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
    }
    if totalHours >= 1 { return "\(totalHours)h \(minutes)m" }
    return "\(minutes)m"
}
