// AskAiAllowance.swift -- task 20261209-ask-ai-free-usage-limit (step 6).
// Client side of the Ask AI free allowance. The server meters Ask AI per user
// and, for free users with the ask_ai_free_usage_limit flag on, rejects a
// message BEFORE it is saved with a coded error frame:
//   {role:"error", code:"ask_ai_limit", content, resource:"ask_ai", allowed:false,
//    unlimited:false, used, limit, remaining, resets_at:<ISO>, period:"day"|"month"}
// Two more gate codes also mean "not saved, keep the draft":
// ask_ai_input_too_long and ask_ai_usage_unavailable. Usage is shown as a
// percentage plus the local reset time, never raw tokens or a request count.
//
// The limit copy here must never contain "too many", "slow down" or "rate"
// (VerseAskCopy maps those to its generic rate-limit text).

import Foundation

enum AskAiAllowance {
    static let resource = "ask_ai"
    static let limitCode = "ask_ai_limit"
    static let inputTooLongCode = "ask_ai_input_too_long"
    static let unavailableCode = "ask_ai_usage_unavailable"
    /// Every code the server's pre-flight gate sends. The message was never saved.
    static let gateCodes: Set<String> = [limitCode, inputTooLongCode, unavailableCode]

    static let unavailableCopy = "Ask AI isn't available right now. Please try again in a moment."
    static let upgradeTitle = "Free Ask AI allowance used"
    static let upgradeCta = "Subscribe for unlimited Ask AI."

    private static func int(_ v: Any?) -> Int {
        if let n = v as? Int { return n }
        if let d = v as? Double, d.isFinite { return Int(d) }
        return 0
    }

    /// Upgrade-prompt info for an ask_ai_limit frame; nil for any other frame.
    static func blockedInfo(fromFrame json: [String: Any]) -> BlockedInfo? {
        guard json["role"] as? String == "error", json["code"] as? String == limitCode else { return nil }
        return blockedInfo(used: int(json["used"]), limit: int(json["limit"]),
                           resetsAt: json["resets_at"] as? String, period: json["period"] as? String)
    }

    static func blockedInfo(used: Int, limit: Int, resetsAt: String?, period: String?) -> BlockedInfo {
        BlockedInfo(resource: resource, used: used, limit: limit,
                    resetsAt: resetsAt.flatMap(parseFlexibleISO8601),
                    period: period == "month" ? "month" : "day")
    }

    /// The reset moment in the device's time: "12:00 AM" for the daily window,
    /// "January 1" for the monthly ceiling (plus the time when the device is
    /// in a different zone from the account, so the date isn't misleading).
    static func resetPhrase(_ date: Date?, period: String?,
                            timeZone: TimeZone = .current, locale: Locale = .current) -> String? {
        guard let date else { return nil }
        let time = DateFormatter()
        time.locale = locale
        time.timeZone = timeZone
        time.dateStyle = .none
        time.timeStyle = .short
        let clock = time.string(from: date)
        guard period == "month" else { return clock }
        let day = DateFormatter()
        day.locale = locale
        day.timeZone = timeZone
        day.setLocalizedDateFormatFromTemplate("MMMMd")
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let parts = cal.dateComponents([.hour, .minute], from: date)
        let midnight = parts.hour == 0 && parts.minute == 0
        return midnight ? day.string(from: date) : "\(day.string(from: date)) at \(clock)"
    }

    /// "You've used today's free Ask AI allowance. It resets at 12:00 AM."
    static func limitMessage(_ info: BlockedInfo,
                             timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let when = resetPhrase(info.resetsAt, period: info.period, timeZone: timeZone, locale: locale)
        if info.period == "month" {
            return when.map { "You've used this month's free Ask AI allowance. It resets on \($0)." }
                ?? "You've used this month's free Ask AI allowance."
        }
        return when.map { "You've used today's free Ask AI allowance. It resets at \($0)." }
            ?? "You've used today's free Ask AI allowance."
    }

    /// The Account usage line. nil (no row) for subscribers (unlimited), while
    /// enforcement is off for this user, for an older server with no `ask_ai`
    /// key, or when the server sent no percentage (never shows a made-up 0%).
    static func usageLine(_ u: FSAskAiUsage?,
                          timeZone: TimeZone = .current, locale: Locale = .current) -> AskAiUsageLine? {
        guard let u, u.unlimited != true, u.enforced != false, let pct = u.percent_used else { return nil }
        let percent = max(0, min(100, pct))
        let month = u.period == "month"
        let when = resetPhrase(u.resets_at.flatMap(parseFlexibleISO8601), period: u.period,
                               timeZone: timeZone, locale: locale)
        let what = month ? "of this month's Ask AI used" : "of today's Ask AI used"
        let reset = when.map { month ? ", resets on \($0)" : ", resets at \($0)" } ?? ""
        return AskAiUsageLine(percent: percent, text: "\(percent)% \(what)\(reset)", maxed: percent >= 100)
    }
}

struct AskAiUsageLine: Equatable {
    let percent: Int
    let text: String
    let maxed: Bool
}
