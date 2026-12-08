import Foundation

extension AntigravityUsageReader {
    // MARK: - Quota Summary (`agy usage --json` & `RetrieveUserQuotaSummary`)

    public static func parseCLIUsage(
        data: Data,
        now: Date,
        planName: String? = nil,
        footnote: String? = nil
    ) throws -> ProviderUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageReadError.malformedAntigravityResponse
        }
        if let status = root["status"] as? String,
           status.caseInsensitiveCompare("SUCCESS") != .orderedSame {
            throw UsageReadError.antigravityNotRunning
        }

        let summaryRoot = ((root["command"] as? [String: Any])?["data"] as? [String: Any])
            ?? (root["data"] as? [String: Any])
            ?? root
        return try parseQuotaSummaryObject(
            summaryRoot,
            now: now,
            planName: planName,
            footnote: footnote,
            sourceDescription: "Live local Antigravity CLI"
        )
    }

    static func parseCLICredits(data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let status = root["status"] as? String,
           status.caseInsensitiveCompare("SUCCESS") != .orderedSame {
            return nil
        }
        let container = ((root["command"] as? [String: Any])?["data"] as? [String: Any]) ?? root
        guard let amount = parseNonNegativeInt(container["remaining_credits"] ?? container["remainingCredits"]) else {
            return nil
        }
        return formatCreditsFootnote(amount)
    }

    public static func parseQuotaSummary(
        data: Data,
        now: Date,
        planName: String? = nil,
        footnote: String? = nil,
        sourceDescription: String = "Live local Antigravity status"
    ) throws -> ProviderUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageReadError.malformedAntigravityResponse
        }
        let summaryRoot = (root["response"] as? [String: Any])
            ?? (root["summary"] as? [String: Any])
            ?? ((root["command"] as? [String: Any])?["data"] as? [String: Any])
            ?? root
        return try parseQuotaSummaryObject(
            summaryRoot,
            now: now,
            planName: planName,
            footnote: footnote,
            sourceDescription: sourceDescription
        )
    }

    private struct RankedBucket {
        let rank: Int
        let order: Int
        let limit: UsageLimit
    }

    private static func parseQuotaSummaryObject(
        _ summary: [String: Any],
        now: Date,
        planName: String?,
        footnote: String?,
        sourceDescription: String
    ) throws -> ProviderUsage {
        let rawGroups = summary["groups"] as? [[String: Any]]
        let hasGroupedBuckets = rawGroups?.contains { ($0["buckets"] as? [[String: Any]])?.isEmpty == false } ?? false

        let groupSources: [(displayName: String?, buckets: [[String: Any]])]
        if hasGroupedBuckets, let rawGroups {
            groupSources = rawGroups.map { group in
                let name = (group["name"] as? String)
                    ?? (group["displayName"] as? String)
                    ?? (group["display_name"] as? String)
                return (name, (group["buckets"] as? [[String: Any]]) ?? [])
            }
        } else if let flatBuckets = summary["buckets"] as? [[String: Any]] {
            groupSources = [(nil, flatBuckets)]
        } else {
            throw UsageReadError.malformedAntigravityResponse
        }

        var limits: [UsageLimit] = []
        var seenIDs = Set<String>()

        for group in groupSources {
            var groupLimits: [RankedBucket] = []
            for (index, bucket) in group.buckets.enumerated() {
                guard let parsed = parseSummaryBucket(
                    bucket,
                    groupName: group.displayName,
                    order: index,
                    now: now
                ), seenIDs.insert(parsed.limit.id).inserted else { continue }
                groupLimits.append(parsed)
            }
            groupLimits.sort { $0.rank == $1.rank ? $0.order < $1.order : $0.rank < $1.rank }
            limits.append(contentsOf: groupLimits.map(\.limit))
        }

        let bankedResets = parseBankedResets(summary["banked_resets"] ?? summary["bankedResets"])
        guard !limits.isEmpty else {
            throw UsageReadError.malformedAntigravityResponse
        }

        return ProviderUsage(
            provider: .antigravity,
            limits: limits,
            updatedAt: now,
            sourceDescription: sourceDescription,
            bankedResets: bankedResets,
            planName: planName,
            footnote: footnote
        )
    }

    private static func parseSummaryBucket(
        _ bucket: [String: Any],
        groupName: String?,
        order: Int,
        now: Date
    ) -> RankedBucket? {
        if bucket["disabled"] as? Bool == true { return nil }

        let rawID = (bucket["id"] as? String)
            ?? (bucket["bucketId"] as? String)
            ?? (bucket["bucket_id"] as? String)
        guard let bucketID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bucketID.isEmpty else { return nil }

        let windowToken = (bucket["window"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let (durationMinutes, windowRank, windowLabel): (Int?, Int, String)
        switch windowToken {
        case "5h":
            (durationMinutes, windowRank, windowLabel) = (300, 0, "5-hour")
        case "weekly":
            (durationMinutes, windowRank, windowLabel) = (10_080, 1, "Weekly")
        default:
            let rawName = ((bucket["name"] as? String)
                ?? (bucket["displayName"] as? String)
                ?? (bucket["display_name"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            (durationMinutes, windowRank, windowLabel) = (nil, 2, rawName?.isEmpty == false ? rawName! : "Quota")
        }

        let rawReset = (bucket["reset_time"] as? String) ?? (bucket["resetTime"] as? String)
        let parsedReset = parseDate(rawReset).flatMap { $0.timeIntervalSince1970 > 86_400 ? $0 : nil }
        let hasDescription = bucket["description"] != nil && !(bucket["description"] is NSNull)

        let fraction: Double
        if let value = parseFiniteDouble(bucket["remaining_fraction"] ?? bucket["remainingFraction"]) {
            fraction = min(max(value, 0), 1)
        } else if bucket["remaining_amount"] != nil || bucket["remainingAmount"] != nil {
            // Count-only buckets lack a percentage denominator; omit rather than inventing 0%.
            return nil
        } else if parsedReset != nil {
            // Protobuf3 / Go `omitempty` omits 0.0 when a bucket is exhausted while retaining resetTime.
            fraction = 0
        } else {
            return nil
        }

        let resetsAt = normalizeSummaryResetDate(
            parsedReset,
            remainingFraction: fraction,
            hasDescription: hasDescription,
            durationMinutes: durationMinutes,
            now: now
        )
        let family = summaryFamilyLabel(bucketID: bucketID, groupName: groupName)
        let limit = UsageLimit(
            id: "antigravity-\(bucketID.lowercased())",
            label: "\(family) · \(windowLabel)",
            usedPercent: (1.0 - fraction) * 100.0,
            resetsAt: resetsAt,
            durationMinutes: durationMinutes,
            displayMode: .remaining
        )
        return RankedBucket(rank: windowRank, order: order, limit: limit)
    }

    private static func normalizeSummaryResetDate(
        _ parsedDate: Date?,
        remainingFraction: Double,
        hasDescription: Bool,
        durationMinutes: Int?,
        now: Date
    ) -> Date? {
        guard let date = parsedDate else { return nil }
        // Untouched summary buckets report a rolling full-window reset with no usage description.
        if remainingFraction == 1,
           !hasDescription,
           let durationMinutes {
            let fullWindowReset = now.addingTimeInterval(Double(durationMinutes) * 60)
            if abs(date.timeIntervalSince(fullWindowReset)) <= 60 {
                return nil
            }
        }
        return date
    }

    private static func summaryFamilyLabel(bucketID: String, groupName: String?) -> String {
        let lowerID = bucketID.lowercased()
        let trimmedGroup = groupName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if lowerID.hasPrefix("gemini-argon-") {
            return trimmedGroup?.isEmpty == false ? trimmedGroup! : "Gemini Argon"
        }
        if lowerID.hasPrefix("gemini-carbon-") {
            return trimmedGroup?.isEmpty == false ? trimmedGroup! : "Gemini Carbon"
        }
        if lowerID.hasPrefix("gemini-") { return "Gemini" }
        if lowerID.hasPrefix("3p-") { return "Claude & GPT" }
        if let trimmedGroup, !trimmedGroup.isEmpty {
            switch trimmedGroup.lowercased() {
            case "gemini models": return "Gemini"
            case "claude and gpt models": return "Claude & GPT"
            default: return trimmedGroup
            }
        }
        return bucketID
    }

    private static func parseBankedResets(_ raw: Any?) -> BankedResets? {
        guard let rows = raw as? [[String: Any]], !rows.isEmpty else { return nil }
        var totalCount = 0
        var credits: [BankedReset] = []
        var seen = Set<String>()

        for (index, row) in rows.enumerated() {
            let explicitCount = parseNonNegativeInt(row["remaining_count"] ?? row["remainingCount"])
            let claimable = row["claimable"] as? Bool ?? false
            let count = explicitCount ?? (claimable ? 1 : 0)
            guard count > 0 else { continue }

            let baseID = ((row["reset_id"] as? String) ?? (row["resetId"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let id = baseID?.isEmpty == false ? baseID! : "antigravity-reset-\(index)"
            guard seen.insert(id).inserted else { continue }

            totalCount += count
            let rawExpire = row["expire_time"] ?? row["expireTime"]
            let expiration: ResetExpiration
            if rawExpire is NSNull {
                expiration = .never
            } else if let expireString = rawExpire as? String,
                      let date = parseDate(expireString),
                      date.timeIntervalSince1970 > 86_400 {
                expiration = .date(date)
            } else {
                expiration = .unknown
            }

            let detailCount = min(count, 20)
            for offset in 0..<detailCount {
                let entryID = detailCount == 1 ? id : "\(id)#\(offset + 1)"
                credits.append(BankedReset(id: entryID, expiration: expiration))
            }
        }

        guard totalCount > 0 else { return nil }
        credits.sort { lhs, rhs in
            let left = if case .date(let date) = lhs.expiration { date } else { Date.distantFuture }
            let right = if case .date(let date) = rhs.expiration { date } else { Date.distantFuture }
            return left == right ? lhs.id < rhs.id : left < right
        }
        return BankedResets(availableCount: totalCount, credits: credits.isEmpty ? nil : credits)
    }

    // MARK: - Legacy `GetUserStatus` & Metadata

    static func parseUserStatusMetadata(data: Data) -> UserStatusMetadata? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let userStatus = (root["userStatus"] as? [String: Any])
                ?? (root["userTier"] != nil || root["planStatus"] != nil ? root : nil) else {
            return nil
        }
        let metadata = extractUserStatusMetadata(from: userStatus)
        return (metadata.planName != nil || metadata.footnote != nil) ? metadata : nil
    }

    public static func parse(data: Data, now: Date) throws -> ProviderUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageReadError.malformedAntigravityResponse
        }

        if root["command"] != nil {
            return try parseCLIUsage(data: data, now: now)
        }
        if root["response"] != nil || root["summary"] != nil || root["groups"] != nil || root["buckets"] != nil {
            return try parseQuotaSummary(data: data, now: now)
        }

        guard let userStatus = (root["userStatus"] as? [String: Any])
            ?? (root["cascadeModelConfigData"] != nil ? root : nil) else {
            throw UsageReadError.malformedAntigravityResponse
        }

        let metadata = extractUserStatusMetadata(from: userStatus)
        let cascade = userStatus["cascadeModelConfigData"] as? [String: Any]
        let configs = (cascade?["clientModelConfigs"] as? [[String: Any]]) ?? []
        let limits = groupQuotaLimits(configs: configs)

        guard !limits.isEmpty else {
            throw UsageReadError.malformedAntigravityResponse
        }

        return ProviderUsage(
            provider: .antigravity,
            limits: limits,
            updatedAt: now,
            sourceDescription: "Live local Antigravity status",
            planName: metadata.planName,
            footnote: metadata.footnote
        )
    }

    private static func extractUserStatusMetadata(from userStatus: [String: Any]) -> UserStatusMetadata {
        let userTier = userStatus["userTier"] as? [String: Any]
        let planInfo = (userStatus["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any]
        let planName = AccountPlan.antigravity(
            tierName: userTier?["name"] as? String,
            planName: planInfo?["planName"] as? String
        )
        return UserStatusMetadata(planName: planName, footnote: parseCreditsFootnote(from: userTier))
    }

    // MARK: - Legacy Quota Pool Grouping

    private enum MacroPool: Int, Comparable {
        case gemini = 0
        case claudeGPT = 1
        case other = 2

        static func < (lhs: MacroPool, rhs: MacroPool) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private struct RawModelQuota {
        let macro: MacroPool
        let subFamily: String
        let usedPercent: Double
        let resetsAt: Date?
    }

    private static func groupQuotaLimits(configs: [[String: Any]]) -> [UsageLimit] {
        var entries: [RawModelQuota] = []
        for config in configs {
            guard let rawLabel = config["label"] as? String,
                  let quotaInfo = config["quotaInfo"] as? [String: Any] else { continue }
            let resetDate = parseDate(quotaInfo["resetTime"] as? String)

            let usedPercent: Double
            if let value = parseFiniteDouble(quotaInfo["remainingFraction"]) {
                usedPercent = (1.0 - min(max(value, 0), 1)) * 100.0
            } else if resetDate != nil {
                // In Protobuf3 JSON, remainingFraction == 0.0 is omitted as default scalar value.
                usedPercent = 100.0
            } else {
                continue
            }

            let (macro, subFamily) = classifyModel(stripEffortSuffix(rawLabel))
            entries.append(RawModelQuota(macro: macro, subFamily: subFamily, usedPercent: usedPercent, resetsAt: resetDate))
        }

        guard !entries.isEmpty else { return [] }

        var limits: [UsageLimit] = []
        for macro in [MacroPool.gemini, .claudeGPT, .other] {
            let groupEntries = entries.filter { $0.macro == macro }
            guard !groupEntries.isEmpty else { continue }

            struct BucketKey: Hashable {
                let tenthPercentUsed: Int
                let resetMinuteBucket: Int?
            }

            var bucketOrder: [BucketKey] = []
            var buckets: [BucketKey: [RawModelQuota]] = [:]
            for item in groupEntries {
                let key = BucketKey(
                    tenthPercentUsed: Int((item.usedPercent * 10).rounded()),
                    resetMinuteBucket: item.resetsAt.map { Int(($0.timeIntervalSince1970 / 60).rounded()) }
                )
                if buckets[key] == nil { bucketOrder.append(key) }
                buckets[key, default: []].append(item)
            }

            for (index, key) in bucketOrder.enumerated() {
                guard let items = buckets[key], let representative = items.first else { continue }
                let distinctFamilies = orderedUnique(items.map(\.subFamily))
                let label = poolDisplayLabel(
                    macro: macro,
                    families: distinctFamilies,
                    singleBucketForMacro: bucketOrder.count == 1
                )
                let worstUsed = items.map(\.usedPercent).max() ?? representative.usedPercent
                let earliestReset = items.compactMap(\.resetsAt).min()
                let slug = label.lowercased()
                    .replacingOccurrences(of: " & ", with: "-")
                    .replacingOccurrences(of: " ", with: "-")
                limits.append(
                    UsageLimit(
                        id: "antigravity-\(slug)-\(index)",
                        label: label,
                        usedPercent: worstUsed,
                        resetsAt: earliestReset,
                        durationMinutes: 300,
                        displayMode: .remaining
                    )
                )
            }
        }
        return limits
    }

    private static func poolDisplayLabel(
        macro: MacroPool,
        families: [String],
        singleBucketForMacro: Bool
    ) -> String {
        switch macro {
        case .gemini:
            return singleBucketForMacro ? "Gemini" : families.joined(separator: " + ")
        case .claudeGPT:
            if singleBucketForMacro {
                let hasClaude = families.contains { $0.hasPrefix("Claude") }
                let hasGPT = families.contains { $0.hasPrefix("GPT") }
                if hasClaude && hasGPT { return "Claude & GPT" }
                if hasClaude { return "Claude" }
                if hasGPT { return "GPT" }
            }
            return families.joined(separator: " + ")
        case .other:
            return families.joined(separator: " + ")
        }
    }

    private static func stripEffortSuffix(_ label: String) -> String {
        var result = label.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" (High)", " (Medium)", " (Low)", " (Thinking)", " (Fast)"] where result.hasSuffix(suffix) {
            result = String(result.dropLast(suffix.count))
        }
        return result
    }

    private static func classifyModel(_ baseName: String) -> (MacroPool, String) {
        let lower = baseName.lowercased()
        if lower.contains("gemini") || lower.contains("orchestrator") {
            return (.gemini, (lower.contains("flash") || lower.contains("lite")) ? "Gemini Flash" : "Gemini Pro")
        }
        if lower.contains("claude") {
            if lower.contains("opus") { return (.claudeGPT, "Claude Opus") }
            if lower.contains("sonnet") { return (.claudeGPT, "Claude Sonnet") }
            if lower.contains("haiku") { return (.claudeGPT, "Claude Haiku") }
            return (.claudeGPT, "Claude")
        }
        if lower.contains("gpt") || lower.contains("o1") || lower.contains("o3") || lower.contains("o4") {
            return (.claudeGPT, "GPT")
        }
        return (.other, baseName)
    }

    private static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    // MARK: - Primitive Helpers

    private static func parseCreditsFootnote(from userTier: [String: Any]?) -> String? {
        guard let credits = userTier?["availableCredits"] as? [[String: Any]] else { return nil }
        for entry in credits {
            if let amount = parseNonNegativeInt(entry["creditAmount"]) {
                return formatCreditsFootnote(amount)
            }
        }
        return nil
    }

    static func formatCreditsFootnote(_ amount: Int) -> String {
        let formatted = NumberFormatter.localizedString(from: NSNumber(value: amount), number: .decimal)
        return "\(formatted) AI credits available"
    }

    static func parseFiniteDouble(_ value: Any?) -> Double? {
        if let number = value as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(),
           number.doubleValue.isFinite {
            return number.doubleValue
        }
        return nil
    }

    static func parseNonNegativeInt(_ value: Any?) -> Int? {
        if let str = value as? String,
           let parsed = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed >= 0 {
            return parsed
        }
        if let number = value as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(),
           number.doubleValue.isFinite,
           number.doubleValue >= 0 {
            return Int(number.doubleValue.rounded(.towardZero))
        }
        return nil
    }

    static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}
