import Foundation

struct MediaServiceObservation: Equatable, Sendable {
    var accountLabel: String?
    var plan: String?
    var creditsRemaining: Double?
    var creditsTotal: Double?
    var creditsUnit: String?
    var renewsAt: Date?
    var signedOut = false

    var hasUsageData: Bool { creditsRemaining != nil || plan != nil }

    mutating func merge(_ other: MediaServiceObservation) {
        if let v = other.accountLabel, !v.isEmpty { accountLabel = v }
        if let v = other.plan, !v.isEmpty { plan = v }
        if let v = other.creditsRemaining { creditsRemaining = v }
        if let v = other.creditsTotal { creditsTotal = v }
        if let v = other.creditsUnit, !v.isEmpty { creditsUnit = v }
        if let v = other.renewsAt { renewsAt = v }
        if other.signedOut { signedOut = true }
    }
}

enum MediaServiceParser {
    private static let maxPayloadBytes = 1_048_576
    private static let authPathKeywords = ["billing", "credit", "profile", "account", "user", "me", "subscription", "features", "organization", "workspace", "member"]

    static func parse(provider: MediaServiceProvider, urlString: String, statusCode: Int, data: Data) -> MediaServiceObservation? {
        guard data.count <= maxPayloadBytes,
              let url = URL(string: urlString),
              let host = url.host,
              provider.matchesHost(host) else { return nil }

        let lowerPath = url.path.lowercased()
        if statusCode == 401 || statusCode == 403 {
            if authPathKeywords.contains(where: lowerPath.contains) {
                return MediaServiceObservation(signedOut: true)
            }
            return nil
        }
        guard (200..<300).contains(statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        let observation: MediaServiceObservation? = switch provider {
        case .suno: parseSuno(json)
        case .runway: parseRunway(json)
        case .higgsfield: parseHiggsfield(json)
        case .mureka: parseMureka(json)
        }
        guard let observation, observation.hasUsageData || observation.accountLabel != nil else { return nil }
        return observation
    }

    static func parseClerkUser(email: String?, name: String?) -> MediaServiceObservation? {
        let label = [email, name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let label else { return nil }
        return MediaServiceObservation(accountLabel: label)
    }

    // MARK: - Provider Parsers

    private static func parseSuno(_ json: [String: Any]) -> MediaServiceObservation? {
        var obs = MediaServiceObservation()
        let objects = candidateObjects(from: json)
        for dict in objects {
            if obs.creditsRemaining == nil {
                obs.creditsRemaining = number(dict, keys: ["total_credits_left", "credits_left", "remaining_credits", "credits"])
            }
            if obs.creditsTotal == nil {
                obs.creditsTotal = number(dict, keys: ["monthly_limit", "monthly_credits", "total_credits"])
            }
            if obs.plan == nil {
                if let planObj = dict["plan"] as? [String: Any] {
                    obs.plan = cleanPlan(string(planObj, keys: ["subscription_type", "name", "title", "id"]))
                } else {
                    obs.plan = cleanPlan(string(dict, keys: ["subscription_type", "plan_name", "plan", "tier"]))
                }
            }
            if obs.renewsAt == nil {
                obs.renewsAt = date(dict, keys: ["period_end", "renews_at", "current_period_end", "next_billing_date"])
            }
            if obs.accountLabel == nil {
                obs.accountLabel = string(dict, keys: ["email", "display_name", "handle", "username"])
            }
        }
        return obs
    }

    private static func parseRunway(_ json: [String: Any]) -> MediaServiceObservation? {
        var obs = MediaServiceObservation()
        let objects = candidateObjects(from: json)

        // /v1/features shape: { permitted: { numPlanCredits }, used: { numPlanCredits }, teams: [...] }
        for dict in objects {
            if let permitted = dict["permitted"] as? [String: Any],
               let total = number(permitted, keys: ["numPlanCredits", "credits", "planCredits"]) {
                obs.creditsTotal = total
                if let used = dict["used"] as? [String: Any],
                   let spent = number(used, keys: ["numPlanCredits", "credits", "planCredits"]) {
                    obs.creditsRemaining = max(0, total - spent)
                }
            }
            if let teams = dict["teams"] as? [[String: Any]], !teams.isEmpty {
                let active = teams.first(where: { string($0, keys: ["currentPlan", "plan"]) != nil }) ?? teams[0]
                if obs.plan == nil {
                    obs.plan = cleanPlan(string(active, keys: ["currentPlan", "plan", "tier"]))
                }
                if obs.accountLabel == nil {
                    obs.accountLabel = string(active, keys: ["email", "teamName", "name"])
                }
                if obs.renewsAt == nil {
                    obs.renewsAt = date(active, keys: ["planExpiration", "renewsAt", "currentPeriodEnd"])
                }
            }
            if obs.creditsRemaining == nil {
                obs.creditsRemaining = number(dict, keys: ["creditBalance", "creditsBalance", "remainingCredits", "availableCredits", "credits"])
            }
            if obs.creditsTotal == nil {
                obs.creditsTotal = number(dict, keys: ["monthlyCredits", "planCredits", "totalCredits", "creditLimit"])
            }
            if obs.plan == nil {
                obs.plan = cleanPlan(string(dict, keys: ["currentPlan", "planName", "tier", "plan"]))
            }
            if obs.renewsAt == nil {
                obs.renewsAt = date(dict, keys: ["planExpiration", "renewsAt", "renews_at", "currentPeriodEnd", "period_end"])
            }
            if obs.accountLabel == nil {
                obs.accountLabel = string(dict, keys: ["email", "username", "name"])
            }
        }
        return obs
    }

    private static func parseHiggsfield(_ json: [String: Any]) -> MediaServiceObservation? {
        var obs = MediaServiceObservation()
        let objects = candidateObjects(from: json)
        for dict in objects {
            if obs.creditsRemaining == nil {
                obs.creditsRemaining = number(dict, keys: [
                    "available_credits", "remaining_credits", "subscription_credits",
                    "credits_left", "credits", "credit_balance", "balance"
                ])
            }
            if obs.creditsTotal == nil {
                obs.creditsTotal = number(dict, keys: [
                    "monthly_credits", "plan_credits", "total_credits", "monthly_limit", "credit_limit"
                ])
            }
            if obs.plan == nil {
                if let sub = dict["subscription"] as? [String: Any] {
                    obs.plan = cleanPlan(string(sub, keys: ["plan", "tier", "name", "type", "subscription_type"]))
                }
                if obs.plan == nil {
                    obs.plan = cleanPlan(string(dict, keys: ["plan_name", "subscription_type", "tier", "plan"]))
                }
            }
            if obs.renewsAt == nil {
                obs.renewsAt = date(dict, keys: ["renews_at", "period_end", "current_period_end", "next_billing_date", "expires_at"])
            }
            if obs.accountLabel == nil {
                obs.accountLabel = string(dict, keys: ["email", "full_name", "name", "username"])
            }
        }
        return obs
    }

    private static func parseMureka(_ json: [String: Any]) -> MediaServiceObservation? {
        var obs = MediaServiceObservation()
        let objects = candidateObjects(from: json)
        for dict in objects {
            if obs.creditsRemaining == nil {
                obs.creditsRemaining = number(dict, keys: [
                    "remain_credits", "remaining_credits", "credits_remaining", "left_credits",
                    "credits", "credit", "points", "remain_points", "balance"
                ])
            }
            if obs.creditsTotal == nil {
                obs.creditsTotal = number(dict, keys: [
                    "total_credits", "monthly_credits", "credit_limit", "total_points", "monthly_limit"
                ])
            }
            if obs.plan == nil {
                obs.plan = cleanPlan(string(dict, keys: [
                    "plan_name", "vip_type", "member_level", "subscription_type", "tier", "plan"
                ]))
            }
            if obs.renewsAt == nil {
                obs.renewsAt = date(dict, keys: [
                    "expire_time", "next_reset_time", "renews_at", "period_end", "expires_at"
                ])
            }
            if obs.accountLabel == nil {
                obs.accountLabel = string(dict, keys: ["email", "nickname", "username", "name"])
            }
        }
        return obs
    }

    // MARK: - JSON Helpers

    private static let nestedKeys = [
        "data", "result", "user", "account", "billing", "subscription",
        "workspace", "organization", "credit_info", "credits_info", "member", "profile", "plan"
    ]

    private static func candidateObjects(from root: [String: Any]) -> [[String: Any]] {
        var result: [[String: Any]] = [root]
        var queue: [([String: Any], Int)] = [(root, 0)]
        var head = 0
        while head < queue.count, result.count < 24 {
            let (current, depth) = queue[head]
            head += 1
            guard depth < 3 else { continue }
            for key in nestedKeys {
                if let nested = current[key] as? [String: Any] {
                    result.append(nested)
                    queue.append((nested, depth + 1))
                }
            }
        }
        return result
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
            if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                let value = num.doubleValue
                guard value.isFinite, value > 1_000_000_000 else { continue }
                let seconds = value > 10_000_000_000 ? value / 1000.0 : value
                return Date(timeIntervalSince1970: seconds)
            }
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
