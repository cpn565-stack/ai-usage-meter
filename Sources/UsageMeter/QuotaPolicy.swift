import Foundation

extension ProviderUsage {
    func isFresh(at now: Date, interval: PollInterval) -> Bool {
        guard error == nil, !needsLogin, let updatedAt, updatedAt <= now, !buckets.isEmpty else { return false }
        // 預留 timer tolerance 和網路延遲。手動更新不另排輪詢。
        let seconds = interval.seconds ?? 1_800
        return now.timeIntervalSince(updatedAt) <= seconds + 120
    }

    func needsUpdate(at now: Date, interval: PollInterval, shown: [UsageBucket]) -> Bool {
        !shown.isEmpty && (!isFresh(at: now, interval: interval)
            || shown.contains { ($0.resetsAt ?? .distantFuture) <= now })
    }
}

/// 排列只移動卡片，建議只標出一個可用的備用帳號。兩者皆不切換登入。
struct GeminiQuotaPolicy {
    let order: GeminiSortOrder
    let now: Date
    let interval: PollInterval
    let selectedKey: String?
    let mismatch: Bool

    func isSelected(_ usage: ProviderUsage) -> Bool {
        if let selectedKey { return selectedKey == usage.accountKey }
        return usage.isActiveAccount
    }

    // 比較各模型當下較緊的限制。隱藏某一列也不會令該項限制消失。
    func remaining(_ usage: ProviderUsage) -> Double? {
        guard usage.isFresh(at: now, interval: interval), let model = order.model else { return nil }
        let limits = usage.buckets.filter { $0.key == model + ".5h" || $0.key == model + ".week" }
        // Argon 有僅提供週額度的方案。僅有短窗的降級回應不能證明還有週額度。
        guard limits.contains(where: { $0.key == model + ".week" }),
              model == "argon" || limits.contains(where: { $0.key == model + ".5h" }),
              limits.allSatisfy({ ($0.resetsAt ?? .distantPast) > now && (0...100).contains($0.usedPercent) }),
              let used = limits.map(\.usedPercent).max() else { return nil }
        return 100 - used
    }

    func ordered(_ items: [ProviderUsage], visible: (ProviderUsage) -> [UsageBucket]) -> [ProviderUsage] {
        let ranked = items.map { item -> (usage: ProviderUsage, priority: Int, score: Double) in
            let priority = isSelected(item) ? 0 : (order != .weeklyReset && mismatch && item.isLiveAccount ? 1 : 2)
            let score: Double
            switch order {
            case .weeklyReset:
                // 只依 Gemini 週額度排序。未知排在有日期之前，重置越快越靠下。
                score = item.buckets.first { $0.key == "gemini.week" }?.resetsAt?.timeIntervalSince1970 ?? .infinity
            case .activeThenName:
                score = 0
            case .activeThenLowestUsage:
                let used = visible(item).map(\.usedPercent).max() ?? item.worstPercent
                score = item.error == nil ? -(used ?? .infinity) : -.infinity
            case .geminiRemaining, .argonRemaining, .partnerRemaining:
                score = remaining(item) ?? -.infinity
            }
            return (item, priority, score)
        }
        return ranked.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let cmp = (lhs.usage.accountLabel ?? "").localizedStandardCompare(rhs.usage.accountLabel ?? "")
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.usage.slotID < rhs.usage.slotID
        }.map(\.usage)
    }

    /// 週重置模式的 Gemini 推薦分數：只看 Gemini（忽略其他模型），以週剩餘額度為主，
    /// 搭配 24h 緩衝之到期緊迫度（effectiveRemaining / (hoursUntilReset + 24)）。
    /// 5h 僅在進入黃燈區（已用 > 70%）時降權；週或 5h 進入紅燈區（≥ 90%）則排除。
    func weeklyRecommendationScore(_ usage: ProviderUsage) -> (score: Double, reset: Date)? {
        guard usage.isFresh(at: now, interval: interval),
              let week = usage.buckets.first(where: { $0.key == "gemini.week" }),
              let short = usage.buckets.first(where: { $0.key == "gemini.5h" }),
              let weekReset = week.resetsAt, weekReset > now,
              let shortReset = short.resetsAt, shortReset > now,
              (0..<90).contains(week.usedPercent),
              (0..<90).contains(short.usedPercent) else { return nil }
        let weekRemaining = 100.0 - week.usedPercent
        let shortRemaining = 100.0 - short.usedPercent
        let throttle = min(1.0, shortRemaining / 30.0)
        let effectiveRemaining = weekRemaining * throttle
        let hoursUntilReset = max(0.0, weekReset.timeIntervalSince(now) / 3_600.0)
        return (effectiveRemaining / (hoursUntilReset + 24.0), weekReset)
    }

    /// 週重置模式依 Gemini 週額度與到期緊迫度評分（同分取較早重置）；
    /// 其他模型剩餘模式則取該模型剩餘最高者（同分保留顯示順序）。
    func suggestedSlot(in visible: [ProviderUsage]) -> String? {
        guard !mismatch else { return nil }
        if order == .weeklyReset {
            var best: (slotID: String, score: Double, reset: Date)?
            for item in visible where item.provider == .gemini && !isSelected(item) && !item.isLiveAccount {
                guard item.aiswProfileName?.isEmpty == false,
                      let candidate = weeklyRecommendationScore(item) else { continue }
                if let current = best {
                    let tied = abs(candidate.score - current.score) <= 1e-9
                    guard tied ? (candidate.reset < current.reset) : (candidate.score > current.score) else { continue }
                }
                best = (item.slotID, candidate.score, candidate.reset)
            }
            return best?.slotID
        }
        var best: (String, Double)?
        for item in visible where item.provider == .gemini && !isSelected(item) && !item.isLiveAccount {
            guard item.aiswProfileName?.isEmpty == false,
                  let remaining = remaining(item), remaining > (best?.1 ?? 0) else { continue }
            best = (item.slotID, remaining)
        }
        return best?.0
    }
}
