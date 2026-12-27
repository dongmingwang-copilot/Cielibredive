import Foundation

/// Local evidence only. Never parse the transcript (which includes untrusted text).
@MainActor struct Verification {
    enum Result: String { case verified, unverified, failed }
    private struct Target: Equatable {
        let pid: pid_t
        let title: String
        let document: URL?
        init(_ seen: Observation) {
            (pid, title, document) = (seen.shot.pid, seen.window, seen.document)
        }
    }
    private var initial: Target?
    private var typed: (target: Target, field: String, before: String, text: String)?
    private var saved: (pid_t, URL)?
    private var uncertain = false
    /// Whether an action was refused, and whether any was carried out.
    private var rejected = false, delivered = false
    private var relative = [String: Int]()

    mutating func begin(on seen: Observation) {
        if initial == nil { initial = Target(seen) }
    }

    /// Whether this "one level up" or "next page" was already done as often as the user's words can mean.
    func duplicate(_ action: Action, goal: String) -> Bool {
        guard let key = Self.relativeKey(action) else { return false }
        return relative[key, default: 0] >= Self.times(in: goal)
    }

    private static func times(in goal: String) -> Int {
        if goal.contains(#/(?i)到底|到头|一直|直到|最(?:后|前|末)一?[页段]|最[上下底顶]|开头|末尾|结尾|\b(?:until|end|top|bottom|last|first)\b/#) { return .max }
        let words = ["两": 2, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9, "十": 10, "twice": 2, "two": 2, "three": 3]
        let numbers = goal.matches(of: #/(?i)(\d{1,3}|[两二三四五六七八九十]|\b(?:two|three)\b)\s*(?:级|层|页|次|步|屏|levels?|pages?|times)|\btwice\b/#)
        return numbers.map { match in
            let number = String(match.1 ?? "twice").lowercased()
            return Int(number) ?? words[number] ?? 1
        }.max().map { max($0, 1) } ?? 1
    }

    private static func relativeKey(_ action: Action) -> String? {
        let key = Input.normalize(action.text ?? "")
        if action.verb == "system" { return "system:" + key }
        guard action.verb == "press", ["cmd+up", "cmd+[", "cmd+]", "pageup", "pagedown", "cmd+z"].contains(key) else { return nil }
        return key
    }

    mutating func record(_ action: Action, _ outcome: Outcome, on seen: Observation) {
        switch outcome {
        case .refused: rejected = true; return
        case .missing, .stale, .switched, .several: return
        case .unseen, .doubtful: uncertain = true
        case .done, .proven, .written: break
        }
        delivered = true
        if let key = Self.relativeKey(action) { relative[key, default: 0] += 1 }
        let target = Target(seen)
        saved = nil
        if action.verb == "type" {
            typed = nil
            if case .proven = outcome, let text = action.text, !text.isEmpty {
                typed = (target, seen.focus, seen.draft, text)
            }
        } else if case .written(let file) = outcome, file.isFileURL, file == seen.document {
            saved = (target.pid, file)
        } else {
            typed = nil
        }
    }

    func savedCurrent(_ now: Observation) -> Bool {
        saved?.0 == now.shot.pid && saved?.1 == now.document
    }

    func result(goal: String, now: Observation) -> Result {
        // A refusal on the way only made the model choose another way.
        if rejected, !delivered { return .failed }
        guard !uncertain, initial == Target(now) else { return .unverified }
        let persisted = savedCurrent(now)
        if goal.wholeMatch(of: #/(?i)(?:请|帮我)?(?:保存(?:一下)?(?:当前文档)?|save)(?:[。!！])?/#) != nil {
            return persisted ? .verified : .unverified
        }
        guard let match = goal.wholeMatch(of: #/(?:请|帮我)?(在文末|在文章最后)?(?:输入|写上|写一句|加一句)“([^”]+)”(，?(?:然后|并)?保存)?[。!！]?/#),
              let typed, typed.target == Target(now), typed.field == now.focus,
              typed.text == String(match.2), now.draft.count == typed.before.count + typed.text.count,
              let added = now.draft.range(of: typed.text, options: .backwards),
              now.draft.replacingCharacters(in: added, with: "") == typed.before,
              match.1 == nil || added.upperBound == now.draft.endIndex,
              match.3 == nil || persisted else { return .unverified }
        return .verified
    }
}
