import Foundation

struct MediaServiceObservation: Equatable, Sendable {
    var accountLabel: String?
    var plan: String?
    var creditsRemaining: Double?
    var creditsTotal: Double?
    var creditsUnit: String?
    var billing = MediaBilling()
    var details = MediaCreditDetails()
    var signedOut = false

    var hasUsageData: Bool {
        creditsRemaining != nil || creditsTotal != nil || plan != nil
            || billing != MediaBilling() || details != MediaCreditDetails()
    }

    /// Merge responses from one visit only. A partial response from a later visit
    /// must never make an old balance look fresh.
    mutating func merge(_ other: Self) {
        if let label = other.accountLabel, accountLabel == nil || label.contains("@") {
            accountLabel = label
        }
        plan = other.plan ?? plan
        creditsRemaining = other.creditsRemaining ?? creditsRemaining
        creditsTotal = other.creditsTotal ?? creditsTotal
        creditsUnit = other.creditsUnit ?? creditsUnit
        billing.merge(other.billing)
        details.planRemaining = other.details.planRemaining ?? details.planRemaining
        details.used = other.details.used ?? details.used
        details.totalGold = other.details.totalGold ?? details.totalGold
        details.usedGold = other.details.usedGold ?? details.usedGold
        details.purchased = other.details.purchased ?? details.purchased
        details.bonus = other.details.bonus ?? details.bonus
        details.bonusExpiresAt = other.details.bonusExpiresAt ?? details.bonusExpiresAt
        details.resetsAt = other.details.resetsAt ?? details.resetsAt
        details.additionalLimits = other.details.additionalLimits ?? details.additionalLimits
        signedOut = (signedOut || other.signedOut) && !hasUsageData
    }
}

/// Runway loads personal and workspace features concurrently. Only the billing
/// workspace's counters belong with its subscription, regardless of arrival order.
struct MediaServiceCapture {
    let provider: MediaServiceProvider
    private var common = MediaServiceObservation()
    private var personal = MediaServiceObservation()
    private var workspaces: [String: MediaServiceObservation] = [:]
    private var billingWorkspace: String?

    init(provider: MediaServiceProvider) { self.provider = provider }

    var observation: MediaServiceObservation {
        var result = common
        if provider == .runway {
            let workspace = billingWorkspace ?? (workspaces.count == 1 ? workspaces.keys.first : nil)
            if let workspace, let usage = workspaces[workspace] {
                result.merge(usage)
            } else if workspaces.isEmpty {
                result.merge(personal)
            }
            if let remaining = result.details.planRemaining {
                result.creditsRemaining = remaining + (result.details.purchased ?? 0)
            }
        }
        return result
    }

    @discardableResult
    mutating func record(url: String, status: Int, data: Data) -> Bool {
        guard let parsed = MediaServiceParser.parse(provider: provider, urlString: url, statusCode: status, data: data) else {
            return false
        }
        guard provider == .runway, let components = URLComponents(string: url),
              !components.path.hasSuffix("/profile") else {
            recordAccountResponse(parsed)
            return true
        }
        guard let id = components.queryItems?.first(where: { $0.name == "asTeamId" })?.value, !id.isEmpty else {
            personal.merge(parsed)
            return true
        }
        let isSubscription = components.path.hasSuffix("/billing/subscription")
        if isSubscription, !parsed.signedOut { billingWorkspace = id }
        let previousReset = workspaces[id]?.details.resetsAt
        workspaces[id, default: MediaServiceObservation()].merge(parsed)
        if isSubscription, let previousReset {
            // Prefer the precise planCreditsResetAt over usageRefreshAt rounded to midnight.
            workspaces[id]?.details.resetsAt = previousReset
        }
        return true
    }

    mutating func recordAccountResponse(_ response: MediaServiceObservation) {
        if let old = common.accountLabel, let new = response.accountLabel,
           old.contains("@"), new.contains("@"), old.caseInsensitiveCompare(new) != .orderedSame {
            self = MediaServiceCapture(provider: provider)
        }
        common.merge(response)
    }
}

extension MediaServiceProvider {
    /// Match whole path components. Pricing catalogues, feeds, authentication and
    /// model responses can contain unrelated plans, balances and names.
    var usagePaths: [String] {
        switch self {
        case .higgsfield:
            return ["/workspaces/wallet", "/workspaces/subscription", "/user/profile", "/account"]
        case .runway:
            return ["/profile/features", "/features", "/billing/subscription", "/profile_for_members",
                    "/profile", "/organization", "/credits"]
        case .suno:
            return ["/billing/info", "/user/me", "/user/profile"]
        case .mureka:
            return ["/pgc/profile", "/pgc/user/profile", "/user/account", "/payment/subscription/status", "/payment/products"]
        }
    }
}

enum MediaServiceParser {
    private typealias Object = [String: Any]

    static func parse(provider: MediaServiceProvider, urlString: String, statusCode: Int, data: Data) -> MediaServiceObservation? {
        guard data.count <= 1_048_576,
              let url = URL(string: urlString), url.scheme == "https",
              let host = url.host, provider.matchesHost(host) else { return nil }

        let path = "/" + url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard provider.usagePaths.contains(where: path.hasSuffix) else { return nil }
        if statusCode == 401 || statusCode == 403 {
            return MediaServiceObservation(signedOut: true)
        }
        guard (200..<300).contains(statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? Object else { return nil }

        let body = json["data"] as? Object ?? json["result"] as? Object ?? json
        let observation = switch provider {
        case .suno: parseSuno(body, path: path)
        case .runway: parseRunway(body, path: path)
        case .higgsfield: parseHiggsfield(body, path: path)
        case .mureka: parseMureka(body, path: path)
        }
        guard observation.hasUsageData || observation.accountLabel != nil else { return nil }
        return observation
    }

    static func parseClerkUser(email: String?, name: String?) -> MediaServiceObservation? {
        let label = [email, name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.count <= 160 }
        guard let label else { return nil }
        return MediaServiceObservation(accountLabel: label)
    }

    private static func parseSuno(_ body: Object, path: String) -> MediaServiceObservation {
        var obs = MediaServiceObservation(accountLabel: string(body, keys: ["email", "display_name", "handle", "username"]))
        guard path.hasSuffix("/billing/info") else { return obs }

        let plan = body["plan"] as? Object ?? [:]
        obs.plan = cleanPlan(string(plan, keys: ["subscription_type", "name", "plan_key"])
            ?? string(body, keys: ["subscription_type", "plan_name", "plan", "tier"]))
        obs.creditsRemaining = number(body, keys: ["total_credits_left", "credits_left", "remaining_credits"])
        obs.creditsTotal = number(body, keys: ["monthly_limit", "monthly_credits", "total_credits"])
        obs.details.used = number(body, keys: ["monthly_usage"])
        obs.details.purchased = number(body, keys: ["credits"])
        if let total = obs.creditsTotal, let used = obs.details.used {
            obs.details.planRemaining = max(0, total - used)
        }
        // On annual plans period_end is the monthly credit reset, not the next payment.
        obs.details.resetsAt = date(body, keys: ["period_end", "next_reset_time", "credits_reset_at"])
        obs.billing.cycle = cycle(string(body, keys: ["period", "billing_period"]))
        obs.billing.startedAt = date(body, keys: ["subscription_anchor"])
        obs.billing.periodStart = date(body, keys: ["current_period_start"])
        obs.billing.periodEnd = date(body, keys: ["current_period_end"])
        obs.billing.price = number(body, keys: ["plan_currency_price"])
        obs.billing.currency = string(body, keys: ["plan_currency"])
        obs.billing.endsAt = date(body, keys: ["cancel_on", "cancel_at"])
        if obs.billing.endsAt != nil || body["cancel_at_period_end"] as? Bool == true {
            obs.billing.status = .cancelled
        } else if body["is_paused"] as? Bool == true {
            obs.billing.status = .paused
        } else if body["is_past_due"] as? Bool == true {
            obs.billing.status = .pastDue
        } else if body["is_active"] as? Bool != false {
            if body["is_active"] as? Bool == true { obs.billing.status = .active }
            obs.billing.renewsAt = date(body, keys: ["renews_on", "renews_at", "next_billing_date"])
        }

        var limits: [MediaCreditDetails.Limit] = []
        if let visuals = number(body, keys: ["visuals_credits_left"]) {
            limits.append(.init(name: "Visuals", remaining: visuals, total: number(plan, keys: ["visuals_credits"])))
        }
        if let spin = body["spin_credits"] as? Object,
           let used = number(spin, keys: ["credits_used"]), let total = number(spin, keys: ["credits_limit"]) {
            limits.append(.init(name: "Spin", remaining: max(0, total - used), total: total,
                                resetsAt: date(spin, keys: ["resets_at"])))
        }
        if let downloads = body["download_usage"] as? Object,
           let used = number(downloads, keys: ["current_period_downloads_used"]),
           let total = number(downloads, keys: ["current_period_downloads_limit"]) {
            limits.append(.init(name: "Downloads", remaining: max(0, total - used), total: total))
        }
        obs.details.additionalLimits = limits.isEmpty ? nil : limits
        return obs
    }

    private static func parseRunway(_ body: Object, path: String) -> MediaServiceObservation {
        let user = body["user"] as? Object ?? body
        var obs = MediaServiceObservation(accountLabel: string(user, keys: ["email", "username"]))
        if path.hasSuffix("/profile") { return obs }
        if path.hasSuffix("/profile_for_members") {
            // The unscoped personal profile must not contribute paid credits to another team.
            obs.details.purchased = number(user, keys: ["gpuCredits"])?.rounded(.down)
            return obs
        }
        let features = body["features"] as? Object ?? body
        if let permitted = features["permitted"] as? Object,
           let total = number(permitted, keys: ["numPlanCredits", "credits", "planCredits"]) {
            obs.creditsTotal = total
            if let used = features["used"] as? Object {
                let keys = ["numPlanCredits", "credits", "planCredits"]
                let spent = keys.contains(where: { used[$0] != nil }) ? number(used, keys: keys) : 0
                if let spent {
                    obs.details.used = spent
                    obs.details.planRemaining = max(0, total - spent)
                    obs.creditsRemaining = obs.details.planRemaining
                }
            }
        }
        obs.details.resetsAt = date(body, keys: ["planCreditsResetAt", "usageRefreshAt"])
        let sub = body["subscription"] as? Object ?? body
        let rawPlan = string(sub, keys: ["currentPlan", "planName", "tier", "plan"])
        obs.plan = cleanPlan(rawPlan)
        obs.billing.cycle = cycle(string(sub, keys: ["billingCycle", "interval"]) ?? rawPlan)
        obs.billing.startedAt = date(sub, keys: ["createdAt"])
        obs.billing.seats = number(sub, keys: ["purchasedSeats"])
        obs.billing.pricePerSeatUSD = number(sub, keys: ["pricePerSeatDollars"])
        obs.billing.periodStart = date(sub, keys: ["currentPeriodStart", "period_start"])
        obs.billing.periodEnd = date(sub, keys: ["currentPeriodEnd", "period_end", "planExpiration"])
        obs.billing.endsAt = date(sub, keys: ["cancelAt", "expiresAt"])
        obs.billing.status = status(sub)
        if obs.billing.status == .active || obs.billing.status == nil, obs.billing.endsAt == nil {
            obs.billing.renewsAt = date(sub, keys: ["nextChargeAt", "renewsAt", "renews_at"])
        }
        if obs.details.resetsAt == nil { obs.details.resetsAt = date(sub, keys: ["usageRefreshAt"]) }
        if obs.creditsRemaining == nil {
            obs.creditsRemaining = number(body, keys: ["creditBalance", "creditsBalance", "remainingCredits", "availableCredits", "credits"])
        }
        if obs.creditsTotal == nil {
            obs.creditsTotal = number(body, keys: ["monthlyCredits", "planCredits", "totalCredits", "creditLimit"])
        }
        if let teams = body["teams"] as? [Object] {
            let plans = teams.filter { string($0, keys: ["currentPlan", "plan"]) != nil }
            if plans.count == 1, let team = plans.first {
                obs.plan = obs.plan ?? cleanPlan(string(team, keys: ["currentPlan", "plan"]))
                obs.accountLabel = obs.accountLabel ?? string(team, keys: ["email", "teamName", "name"])
                obs.billing.periodEnd = obs.billing.periodEnd ?? date(team, keys: ["planExpiration", "currentPeriodEnd"])
            }
        }
        return obs
    }

    private static func parseHiggsfield(_ body: Object, path: String) -> MediaServiceObservation {
        var obs = MediaServiceObservation(accountLabel: string(body, keys: ["email", "full_name", "username"]))
        if path.hasSuffix("/workspaces/wallet") {
            // This wallet alone uses hundredths of a credit. Bonus credits are already included.
            obs.creditsTotal = number(body, keys: ["total_credits"]).map { $0 / 100 }
            let purchased = number(body, keys: ["credits_balance"])
            let onDemand = number(body, keys: ["on_demand_credits"])
            let extra = (purchased ?? 0) + (onDemand ?? 0)
            if let included = number(body, keys: ["subscription_balance"]) {
                obs.details.planRemaining = included / 100
                obs.creditsRemaining = (included + extra) / 100
            }
            if purchased != nil || onDemand != nil { obs.details.purchased = extra / 100 }
            obs.details.bonus = number(body, keys: ["bonus_credits"]).map { $0 / 100 }
            obs.details.bonusExpiresAt = date(body, keys: ["bonus_credits_expire_at"])
            obs.details.resetsAt = date(body, keys: ["next_credit_allocation_date"])
            return obs
        }
        guard !path.hasSuffix("/user/profile") else { return obs }
        let sub = body["subscription"] as? Object ?? body
        obs.plan = cleanPlan(string(sub, keys: ["plan_name", "plan_type", "plan", "tier", "subscription_type"]))
        obs.billing.cycle = cycle(string(sub, keys: ["billing_cycle", "billing_period"]))
        obs.billing.status = status(sub)
        obs.billing.periodStart = date(sub, keys: ["current_period_start", "period_start"])
        obs.billing.periodEnd = date(sub, keys: ["current_period_end", "period_end", "plan_ends_at"])
        obs.billing.endsAt = date(sub, keys: ["cancel_at", "expires_at"])
        if obs.billing.status == .active || obs.billing.status == nil, obs.billing.endsAt == nil {
            obs.billing.renewsAt = date(sub, keys: ["renews_at", "next_billing_date"])
        }
        if !path.hasSuffix("/workspaces/subscription") {
            obs.creditsRemaining = number(body, keys: ["available_credits", "remaining_credits", "subscription_credits",
                                                        "credits_left", "credits", "credit_balance", "balance"])
            obs.creditsTotal = number(body, keys: ["total_plan_credits", "monthly_credits", "plan_credits", "total_credits", "monthly_limit", "credit_limit"])
            obs.details.resetsAt = date(body, keys: ["next_credit_allocation_date", "credits_reset_at"])
        }
        return obs
    }

    private static func parseMureka(_ body: Object, path: String) -> MediaServiceObservation {
        let user = body["user"] as? Object ?? body
        var obs = MediaServiceObservation(accountLabel: string(user, keys: ["email", "nickname", "username"]))
        if path.hasSuffix("/payment/subscription/status") || path.hasSuffix("/payment/products") {
            let items = (body["items"] as? [Object] ?? body["list"] as? [Object] ?? []).filter {
                let product = $0["product"] as? Object ?? $0
                return number(product, keys: ["in_effect"]) == 1
            }
            guard items.count == 1, let item = items.first else { return obs }
            let product = item["product"] as? Object ?? item
            obs.plan = murekaPlan(string(product, keys: ["level_name"]))
            obs.billing.cycle = cycle(string(product, keys: ["period_name"]))
            obs.billing.periodStart = date(item, keys: ["period_start"])
            obs.billing.periodEnd = date(item, keys: ["sub_end"])
            obs.billing.startedAt = date(item, keys: ["sub_start"])
            if number(product, keys: ["sub_state"]) == 4 || number(item, keys: ["status"]) == 4 {
                obs.billing.status = .cancelled
                obs.billing.endsAt = obs.billing.periodEnd
            } else {
                obs.billing.renewsAt = date(product, keys: ["sub_renew_time"])
            }
            return obs
        }
        let wallet = body["credit_info"] as? Object ?? body
        obs.creditsRemaining = number(wallet, keys: ["gold", "remain_credits", "remaining_credits", "credits_remaining",
                                                       "left_credits", "credits", "credit", "points", "remain_points", "balance"])
        obs.creditsTotal = number(wallet, keys: ["monthly_reset_total", "total_credits", "monthly_credits", "credit_limit", "total_points", "monthly_limit"])
        if wallet["gold"] != nil || path.hasSuffix("/pgc/profile") { obs.creditsUnit = "Gold" }
        obs.details.totalGold = number(wallet, keys: ["all_gold"])
        obs.details.usedGold = number(wallet, keys: ["used_gold"])
        obs.details.planRemaining = number(wallet, keys: ["monthly_reset_gold"])
        obs.details.purchased = number(wallet, keys: ["purchased_gold"])
        obs.details.resetsAt = date(wallet, keys: ["next_reset_time", "monthly_reset_time", "gold_reset_at"])
        if let daily = number(wallet, keys: ["daily_reset_gold"]) {
            obs.details.additionalLimits = [.init(name: "Daily Gold", remaining: daily, total: number(wallet, keys: ["daily_reset_total"]))]
        }
        obs.plan = string(user, keys: ["vip_name"]) ?? murekaPlan(string(user, keys: ["vip_level_name"]))
            ?? cleanPlan(string(wallet, keys: ["plan_name", "vip_type", "member_level", "subscription_type", "tier", "plan"]))
        obs.billing.cycle = cycle(string(user, keys: ["vip_period_name"]) ?? string(wallet, keys: ["vip_type"]))
        obs.billing.periodEnd = date(user, keys: ["vip_end"]) ?? date(wallet, keys: ["period_end"])
        obs.billing.endsAt = date(wallet, keys: ["expire_time", "expires_at"])
        if user["cancel_at_period_end"] as? Bool == true {
            obs.billing.status = .cancelled
            obs.billing.endsAt = obs.billing.periodEnd
        } else {
            if user["is_vip"] as? Bool == true { obs.billing.status = .active }
            obs.billing.renewsAt = date(wallet, keys: ["renews_at", "sub_renew_time"])
        }
        return obs
    }

    private static func murekaPlan(_ level: String?) -> String? {
        switch level?.lowercased() {
        case "basic": return "Pro"
        case "pro": return "Premier"
        default: return cleanPlan(level)
        }
    }

    private static func status(_ data: Object) -> MediaBilling.Status? {
        if data["is_cancellation_requested"] as? Bool == true || data["is_cancel_inited"] as? Bool == true { return .cancelled }
        if data["is_paused"] as? Bool == true { return .paused }
        switch string(data, keys: ["status"])?.lowercased() {
        case "active", "trialing": return .active
        case "canceled", "cancelled": return .cancelled
        case "expired": return .expired
        case "paused": return .paused
        case "past_due": return .pastDue
        default: return nil
        }
    }

    private static func cycle(_ value: String?) -> String? {
        switch value?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).last {
        case "month", "monthly": return "Monthly"
        case "year", "yearly", "annual": return "Annual"
        case "quarter", "quarterly": return "Quarterly"
        case "week", "weekly": return "Weekly"
        default: return nil
        }
    }

    private static func number(_ dict: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            guard let raw = dict[key] else { continue }
            if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                let value = num.doubleValue
                if value.isFinite, value >= 0 { return value }
            } else if let str = raw as? String, let value = Double(str.trimmingCharacters(in: .whitespacesAndNewlines)),
                      value.isFinite, value >= 0 {
                return value
            }
        }
        return nil
    }

    private static func string(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            guard let raw = dict[key] as? String else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.count <= 160 { return trimmed }
        }
        return nil
    }

    private static func date(_ dict: [String: Any], keys: [String]) -> Date? {
        for key in keys {
            guard let raw = dict[key] else { continue }
            if let str = raw as? String, let seconds = ProcessSupport.parseISO8601Timestamp(str) {
                return Date(timeIntervalSince1970: Double(seconds))
            }
            guard let value = number(dict, keys: [key]), value > 1_000_000_000 else { continue }
            let seconds = value > 10_000_000_000 ? value / 1000.0 : value
            if seconds < 253_402_300_800 { return Date(timeIntervalSince1970: seconds) }
        }
        return nil
    }

    static func cleanPlan(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        // Normalize common billing slugs like "unlimited-monthly", "premier_year_v2", "tier_pro".
        let cleaned = lower
            .replacingOccurrences(of: #"^tier[_-]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[_-](monthly|yearly|annual|year|month|v[0-9]+)+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "[_-]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return trimmed }
        return cleaned.split(separator: " ").map { word in
            word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }
}
