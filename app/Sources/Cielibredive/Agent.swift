import Foundation

/// Runs one goal: look, ask the model for one action, check it, do it, look again.
/// Everything here is on the main actor, so once `stop()` returns no further event is posted.
@MainActor
final class Agent: ObservableObject {
    enum Phase: Equatable { case idle, working, confirming, paused, asking, done, unverified, failed }

    typealias Think = (PlanRequest) async throws -> Plan

    static let limit = 30

    @Published private(set) var phase = Phase.idle
    /// One line on what is happening now.
    @Published private(set) var note = ""
    /// The result, question or request for approval.
    @Published private(set) var message = ""
    @Published private(set) var step = 0
    private let desk: Desk
    private let think: Think
    private let interrupt: () -> Void
    private let record: (Measure) -> Void
    private var run: Task<Void, Never>?
    private(set) var approvalID = UUID()
    private var decision: CheckedContinuation<Bool, Never>?
    private var goal = ""
    private var steps: [String] = []

    /// The first step of a sentence that is still being spoken.
    private struct Draft {
        let text: String
        let task: Task<(Observation, Plan)?, Never>
    }
    private var draft: Draft?
    private var revision = 0
    private var dispatching = false
    private var sent = false
    private var verification = Verification()
    /// Sentences heard during a run that the model has not seen yet. They join the task once it is accepted,
    /// and are judged on their own if the run ends first.
    private var waiting: [String] = []
    /// The run is ending because of `pause()`, so its goal and steps are kept. This is what the bar says then.
    private var pausing: String?
    /// The names the model was given when it asked for one that does not exist, and what it asked for.
    private var offered: Set<String> = [], missed: [String] = []
    /// How many of the offered names it may still open. Below zero it has already been told to stop.
    private var guesses = 1
    /// What was done since the app was opened. It is only in memory and gone when the app quits.
    private var earlier: [String] = []
    /// The newest words came from the microphone and the model has not yet taken them as meant for it.
    private var heard = false
    /// Whether the heard words begin like a request, and whether they ask not to look.
    private var explicitSpeech = false, refused = false
    /// What to go back to when they were not.
    private var before: (phase: Phase, message: String, goal: String, steps: [String]) = (.idle, "", "", [])

    init(desk: Desk, interrupt: @escaping () -> Void = {}, record: @escaping (Measure) -> Void = { _ in },
         think: @escaping Think) {
        self.desk = desk
        self.record = record
        self.interrupt = interrupt
        self.think = think
    }

    var busy: Bool { phase == .working || phase == .confirming }

    // MARK: Speech

    private static let stopWords: Set<String> = ["停", "停止", "停下", "停一下", "停下来", "别动", "取消", "stop", "cancel"]
    private static let pauseWords: Set<String> = ["暂停", "暂停一下", "先暂停", "等一下", "等等", "等一等", "pause", "wait", "holdon"]
    private static let resumeWords = ["继续", "接着做", "resume", "continue"]

    func hear(_ event: Ear.Event) {
        let phrase: Ear.Phrase, finished: Bool
        switch event {
        case .pause(let words): (phrase, finished) = (words, false)
        case .sentence(let words): (phrase, finished) = (words, true)
        }
        let words = [phrase.text, phrase.other].map(Ear.Phrase.plain)
        // The last part counts too: "打开备忘录，停".
        let ending = Ear.Phrase.plain(phrase.text.split { "，。,.!！?？".contains($0) }.last.map(String.init) ?? "")
        if !Self.stopWords.isDisjoint(with: words + [ending]) {
            discardDraft()
            if run == nil { clear() } else { stop() }
        } else if !Self.pauseWords.isDisjoint(with: words + [ending]) {
            discardDraft()
            pause()
        } else if phase == .paused {
            // The user may be talking to someone else now, so only a clear "go on" counts.
            guard finished else { return }
            if let start = Self.resumeWords.first(where: { start in words.contains { $0.hasPrefix(start) } }) {
                if words.contains(start) { resume() } else { submit(phrase.goal) }
            } else if Self.screenRequest(phrase.text) {
                message = "任务已暂停。说“继续”恢复，或说“取消”后下达新指令。"
            }
        } else if phase == .confirming {
            // Speech can refuse but never approve: the approval could come from a video or another person.
            revision += 1
            decide(false)
        } else if phase == .working && (dispatching || !finished) {
            pause("听到新指令，已停止。上一步可能已送达，请核对后继续。")
        } else if !finished {
            prepare(phrase)
        } else if phase == .working {
            revision += 1
            waiting.append(phrase.goal)
            if Self.forbids(phrase.goal, answering: true) { refused = true }
        } else if words[0].count > 1 || phase == .asking {
            submit(phrase.goal, heard: true)
        }
    }

    /// Speculation may observe and plan, never dispatch a partial utterance.
    private func prepare(_ phrase: Ear.Phrase) {
        let text = phrase.goal
        guard run == nil, phase != .asking, phase != .paused, text != draft?.text, text.count > 2 else { return }
        draft?.task.cancel()
        let previous = draft?.task
        draft = Draft(text: text, task: Task {
            _ = await previous?.value
            guard !Task.isCancelled, named(in: text) == nil,
                  let seen = try? await desk.observe(after: nil, closely: false),
                  let plan = try? await ask(request(seen, goal: text, steps: [], heard: true), early: true),
                  !Task.isCancelled else { return nil }
            return (seen, plan)
        })
    }

    func discardDraft() {
        draft?.task.cancel()
        draft = nil
    }

    /// The prepared first step if it was made for exactly this text. Waits, so two steps never run side by side.
    private func take(_ draft: Draft?) async -> (Observation, Plan)? {
        guard let draft else { return nil }
        if draft.text != goal || !steps.isEmpty { draft.task.cancel() }
        let result = await withTaskCancellationHandler { await draft.task.value } onCancel: { draft.task.cancel() }
        return draft.text == goal && steps.isEmpty && !draft.task.isCancelled ? result : nil
    }

    // MARK: Run

    /// The names in "打开备忘录和信息论", if opening them is all the user wants and each exists under exactly this name.
    private func named(in goal: String) -> [String]? {
        let request = #/(?i)^\s*(?:请|麻烦|帮我|给我|你|please\s)*(?:打开|open\s)(?:一下)?\s*(?:我?桌面上?的|my\s|the\s)?(.+?)(?:一下|吧|呗|谢谢)?\s*[。.!！]?\s*$/#
        guard let name = goal.firstMatch(of: request).map({ String($0.1) }) else { return nil }
        if desk.kind(of: name) != nil { return [name] }
        let names = name.split(separator: #/\s*(?:和|跟|以及|、|，|,|\sand\s)\s*/#).map(String.init)
        return names.count > 1 && names.allSatisfy { desk.kind(of: $0) != nil } ? names : nil
    }

    /// Does the whole goal without the model, or leaves it to the model from the first thing that does not work.
    private func openNamed() async throws -> (Phase, String)? {
        // Two hearings that differ need the model. So does half a name that the microphone may have cut off.
        let fresh = steps.isEmpty
        guard fresh, let names = named(in: goal) else { return nil }
        // An explicit folder suffix ends the name. A final "信息论文件夹。" need not wait for a longer alias.
        guard !(heard && desk.goesOn(after: goal) && !names.allSatisfy({ Desktop.folder($0) != nil })) else { return nil }
        heard = false
        for name in names where !steps.contains("open \(name)") {
            note = "打开\(name)"
            try Task.checkCancellation()
            dispatching = true
            sent = true
            let outcome = try await desk.open(name)
            dispatching = false
            try Task.checkCancellation()
            if case .several(let places) = outcome { return whichOf(places, for: name) }
            switch outcome {
            case .done, .proven, .doubtful: steps.append("open \(name)" + outcome.evidence)
            default: return nil
            }
            acted()
            guard case .proven = outcome else { return (.unverified, "无法核实目标是否已打开") }
        }
        finish(with: "opened \(names.joined(separator: ", "))")
        return (.done, "已打开\(names.joined(separator: "、"))")
    }

    private func whichOf(_ places: [String], for name: String) -> (Phase, String) {
        steps.append("open \(name) -> not done, several things have this name. Open the one the user means by its whole name here: "
            + places.map { "\"\($0)\"" }.joined(separator: ", "))
        return (.asking, "有几个“\(name)”：\(places.joined(separator: "、"))。要打开哪一个？")
    }

    private var began = ContinuousClock.now, first: Int?

    /// Every request has a record of its own, also one that nobody waits for any more: speech often goes on before the answer comes.
    private func ask(_ request: PlanRequest, early: Bool = false) async throws -> Plan {
        let start = ContinuousClock.now
        var measure = Measure(kind: .request, early: early, imageKB: (request.image.utf8.count + request.detail.utf8.count) * 3 / 4 / 1024)
        defer { record(measure) }
        do {
            let plan = try await think(request)
            (measure.think, measure.usage, measure.verb, measure.result) = (Metrics.milliseconds(since: start), plan.usage, plan.action.verb, "done")
            return plan
        } catch {
            measure.think = Metrics.milliseconds(since: start)
            measure.result = Task.isCancelled ? "cancelled" : (error as? Failure)?.code ?? "cancelled"
            throw error
        }
    }

    /// Remembers how long the user waited until something happened.
    private func acted() { first = first ?? Metrics.milliseconds(since: began) }

    /// A follow-up such as "now make it bold" needs the earlier goals, but not their individual steps.
    private func finish(with answer: String) {
        earlier = (earlier + ["\(goal.prefix(200)) -> \(answer.prefix(400))"]).suffix(6)
    }

    private static let memorable = ["记住", "记下", "记一下", "记得", "别忘", "remember", "keep in mind"]

    /// The user's own words in this task.
    private var said: String { ([goal] + steps.filter { step in Self.spoken.contains(where: step.hasPrefix) }).joined(separator: "\n").lowercased() }

    /// A memory guides every later task, so only the user's own words may ask for one, never the screen.
    private var mayRemember: Bool { Self.memorable.contains(where: said.contains) }

    /// The model may open one of the offered names for each thing the user named, and not try them all.
    /// What the user named exactly is always allowed.
    private func isGuess(_ action: Action) -> Bool {
        let name = Self.bare(action.text ?? "")
        return action.verb == "open" && offered.contains(name) && !Ear.Phrase.plain(said).contains(name)
    }

    private static func bare(_ name: String) -> String { Ear.Phrase.plain(Desktop.folder(name) ?? name) }

    /// The model may drop the word "folder", and then an app with this name would open.
    private func keepingFolder(_ action: Action, said: String) -> Action {
        guard action.verb == "open", let name = action.text, Desktop.folder(name) == nil else { return action }
        let said = Ear.Phrase.plain(said), names = ([name] + desk.names(of: name)).map(Ear.Phrase.plain).filter { !$0.isEmpty }
        guard names.contains(where: { name in ["文件夹", "的文件夹", "folder"].contains { said.contains(name + $0) } }) else { return action }
        var action = action
        action.text = name + "文件夹"
        return action
    }

    /// False if this name was missing before, so that only the user can help.
    private func miss(_ name: String, among names: [String]) -> Bool {
        offered = Set(names.flatMap { [$0, ($0 as NSString).deletingPathExtension] }.map(Ear.Phrase.plain))
        let name = Self.bare(name)
        // Another part of the same name is not another thing.
        guard !missed.contains(where: { $0.contains(name) || name.contains($0) }) else { return false }
        missed.append(name)
        if Ear.Phrase.plain(said).contains(name) { guesses = 1 }
        return true
    }

    func submit(_ text: String, heard: Bool = false) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, run == nil else { return }
        self.heard = heard
        explicitSpeech = heard && Self.screenRequest(text)
        refused = heard && Self.forbids(text, answering: phase == .asking || phase == .paused)
        // What was said since then counts anew, so "one more page" is not a repetition.
        verification = Verification()
        before = (phase, message, goal, steps)
        if phase == .asking, named(in: text) == nil {
            steps += ["asked the user: \(message)", "the user answered: \(text)"]
        } else if phase == .paused {
            steps += [Self.gap, "the user added: \(text)"]
        } else {
            (steps, offered) = ([], [])
            sent = false
            goal = text
        }
        start()
    }

    private static let gap = "the user paused here and may have changed the screen"

    /// Goes on with the same goal from whatever is on screen now.
    func resume() {
        guard run == nil, phase == .paused else { return }
        steps.append(Self.gap)
        heard = false
        start()
    }

    private func start() {
        revision += 1
        (desk as? Desktop)?.includeOtherApps = Self.requestsDisplay(goal) && (!heard || explicitSpeech)
        (phase, note, message, step, waiting, pausing, guesses, missed) = (.working, "正在看屏幕", "", 0, [], nil, 1, [])
        (began, first) = (.now, nil)
        let prepared = draft
        draft = nil
        run = Task {
            let opening = await take(prepared)
            var (end, text) = await finish(opening)
            dispatching = false
            (desk as? Desktop)?.includeOtherApps = false
            if Task.isCancelled { (end, text) = (.idle, sent ? "已停止，上一步可能已送达" : "已停止") }
            if let pausing, Task.isCancelled, end == .idle { (end, text) = (.paused, pausing) }
            record(Measure(kind: .task, result: "\(end)", first: first, total: Metrics.milliseconds(since: began)))
            let next = Task.isCancelled || end == .paused ? [] : waiting
            (run, waiting) = (nil, [])
            (phase, note, message) = (end, "", text)
            submit(next.joined(separator: "\n"), heard: true)
        }
    }

    /// Shows a problem that did not come from a run, such as a missing microphone.
    func report(_ code: String) {
        guard run == nil else { return }
        (phase, message) = (.failed, Self.explain(code))
    }

    /// Puts away the last result or question.
    func clear() {
        guard run == nil else { return }
        (phase, message) = (.idle, "")
        desk.tidy()
    }

    /// Ends the run at once, like `stop()`, but keeps what is needed to go on.
    func pause(_ reason: String = "") {
        guard let run, !run.isCancelled else { return }
        pausing = reason
        stop()
    }

    func stop() {
        discardDraft()
        guard let run, !run.isCancelled else {
            // Stopping during or after a pause ends the task for good.
            pausing = nil
            if phase == .paused { clear() }
            return
        }
        revision += 1
        run.cancel()
        decide(false)
        interrupt()
    }

    func decide(_ allowed: Bool, id: UUID? = nil) {
        guard !allowed || id == approvalID else { return }
        decision?.resume(returning: allowed)
        decision = nil
    }

    private func confirm(_ question: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        approvalID = UUID()
        (phase, message) = (.confirming, question)
        let allowed = await withCheckedContinuation { decision = $0 }
        (phase, message) = (.working, "")
        return allowed && !Task.isCancelled
    }

    private func finish(_ first: (Observation, Plan)?) async -> (Phase, String) {
        do {
            try Task.checkCancellation()
            if waiting.isEmpty, let done = try await openNamed() { return done }
            return try await loop(first)
        } catch {
            if Task.isCancelled { return (.idle, "已停止") }
            return (.failed, Self.explain((error as? Failure)?.code ?? ""))
        }
    }

    private func loop(_ first: (Observation, Plan)?) async throws -> (Phase, String) {
        var first = first
        var previous: Observation?
        var failures = 0, unchanged = 0
        /// Where the last action is in `steps`. The user may have added something after it.
        var acted: Int?
        /// What is known about the effect of the last action.
        var proven = false
        /// Whether we already warned the planner about an unsolicited save or repetition.
        var questioned = false, warned = false
        /// Whether the last click has no receipt. Then only a change on the screen shows that it arrived.
        var unconfirmed = false
        /// Last action with an observable change.
        var worked = ""
        /// The model asks for the same thing in vain for the third time.
        func stuck() -> Bool { steps.count > 2 && Set(steps.suffix(3)).count == 1 }
        /// How often it waited in a row.
        var waits = 0

        /// Reading closely is slow, so once per screen is enough.
        var closely = false, mayRead = true
        var reading: CGRect?

        for index in 1...Self.limit {
            step = index
            var measure = Measure(kind: .step, step: index), clock = ContinuousClock.now
            defer { record(measure) }
            func lap() -> Int {
                defer { clock = .now }
                return Metrics.milliseconds(since: clock)
            }
            let ticket = revision
            let prepared = waiting.isEmpty ? first : nil
            first = nil
            var seen: Observation
            if let prepared { seen = prepared.0 } else { seen = try await desk.observe(after: previous, closely: closely) }
            measure.look = prepared == nil ? lap() : nil
            measure.early = prepared != nil
            if let acted {
                measure.changed = seen.changed
                // Saving, for example, changes nothing that can be seen.
                let effect = previous.map(seen.difference) ?? "", still = !seen.changed && !proven && effect.isEmpty
                unchanged = still ? unchanged + 1 : 0
                if still {
                    steps[acted] += waits > 0 ? " -> nothing changed, so nothing is loading" : " -> nothing visible changed"
                }
                if !effect.isEmpty { steps[acted] += " -> " + effect }
                if still { worked = "" }
                if still, unconfirmed { return (.unverified, "无法确认点击是否生效，未重试。") }
                if unchanged == 4 { return (.asking, "连续几步都没有效果。要换个做法吗？") }
            }
            previous = seen
            (acted, unconfirmed) = (nil, false)

            try Task.checkCancellation()
            guard ticket == revision else { continue }
            if !waiting.isEmpty {
                verification = Verification()
                steps += waiting.map { Self.meanwhile + $0 }
                (waiting, guesses, missed) = ([], 1, [])
            }
            verification.begin(on: seen)
            let plan: Plan
            do {
                if let prepared { plan = prepared.1 } else {
                    var request = request(seen, goal: goal, steps: steps, heard: heard, closely: closely)
                    if !heard, closely, let reading { request.detail = seen.shot.part(reading).flatMap(Desktop.jpeg)?.base64EncodedString() ?? "" }
                    plan = try await ask(request)
                }
                measure.verb = plan.action.verb
                // Typed words and accepted tasks are always meant for the agent.
                if plan.action.verb == "none", !heard { throw Failure("grammar") }
                if plan.action.verb == "read", !mayRead { throw Failure("grammar") }
                closely = false
                failures = 0
            } catch let failure as Failure where !["credential", "balance", "launch"].contains(failure.code) && failures < 2 {
                measure.result = failure.code
                try Task.checkCancellation()
                failures += 1
                closely = false
                // The model is deterministic, so an invalid reply repeats unless the input changes.
                if ["grammar", "bounds", "incomplete"].contains(failure.code) {
                    steps.append("your last reply was rejected (\(failure.code)): follow the reply format exactly")
                } else {
                    try await Task.sleep(for: .milliseconds(500 * failures))
                }
                continue
            }
            try Task.checkCancellation()
            guard ticket == revision || plan.action.verb == "none" else {
                if explicitSpeech && !refused || seen.shot.image == nil { heard = false }
                continue
            }
            let action = keepingFolder(plan.action, said: said)
            // Until here the model has read only the words. It sees the screen if they begin like a request, or if it says in
            // the agreed form that they are one.
            if heard, action.verb != "none", seen.shot.image != nil {
                if refused { return (.asking, "没有看屏幕。需要时请重说，或在浮条输入。") }
                guard explicitSpeech || action == Self.isRequest else {
                    return (.asking, "请明确说出要执行的任务，或在浮条输入。")
                }
                heard = false
                continue
            }
            if action.verb != "none" { heard = false }
            if !plan.note.isEmpty { note = plan.note }
            switch action.verb {
            case "none":
                // Never silently discard a clearly addressed command. A real non-task remains a no-op.
                if explicitSpeech { return (.asking, "没有确认这条语音指令，未执行。请重说或在浮条输入。") }
                (goal, steps) = (before.goal, before.steps)
                return (before.phase, before.message)
            case "done":
                let revised = steps.contains { step in Self.spoken.contains(where: step.hasPrefix) }
                switch verification.result(goal: revised ? "" : goal, now: seen) {
                case .failed: return (.failed, "操作未执行，未能核实目标")
                case .unverified:
                    let reply = sent ? "" : (action.text ?? "")
                    return (.unverified, "未核实任务结果" + (reply.isEmpty ? "" : "\n模型回复：" + reply))
                case .verified:
                    finish(with: "locally verified")
                    return (.done, "已核实：" + goal)
                }
            case "label":
                let answer = (action.labels ?? []).map(\.text).joined(separator: "\n")

                seen.reading = reading
                // If its place on the screen is gone, the bar shows the text.
                return (.unverified, try await desk.perform(action, on: seen) == .done ? "已显示标注，内容未核实" : "未核实\n" + answer)
            case "read":
                (closely, mayRead, reading) = (true, false, seen.shot.rect(action))
                steps.append("read -> done, now reply label")
                continue
            case "ask": return (.asking, action.text ?? "")
            case "remember":
                guard mayRemember else {
                    steps.append("remember -> not done, only the user can ask for this")
                    continue
                }
                let text = action.text ?? ""
                guard await confirm("写入长期记忆？\n\(text.debugDescription)"), ticket == revision else {
                    try Task.checkCancellation()
                    return (.asking, "没有写入长期记忆。")
                }
                dispatching = true
                let saved = try await desk.perform(action, on: seen) == .done
                try Task.checkCancellation()
                dispatching = false
                steps.append("remember \(text) -> \(saved ? "done" : "not done, the memory is full")")
                if saved { finish(with: "remembered: \(text)") }
                return (saved ? .done : .failed, saved ? "已记住：\(text)" : "长期记忆写不进去了，可能已满。右键浮条可以整理。")
            case "wait":
                waits += 1
                if let desktop = desk as? Desktop {
                    _ = try await desktop.live.wait(after: seen.shot.revision, seconds: min(waits, 3))
                } else { try await Task.sleep(for: .seconds(min(waits, 3))) }
                (acted, proven) = (steps.count, false)
                steps.append("wait")
                continue
            default: break
            }

            let line = describe(action, seen)
            let again = verification.duplicate(action, goal: said)
            if action.verb == "press", Policy.saves(keys: Input.normalize(action.text ?? "")) {
                let saved = verification.savedCurrent(seen)
                if saved || !questioned && !Policy.askedToSave(said) {
                    questioned = true
                    steps.append("\(line) -> not done, " + (saved ? "it is already saved: do the rest of the goal or reply done"
                        : "the user did not ask to save. Repeat it only if the goal is impossible without it"))
                    continue
                }
            }
            // "One level up" still seems to be asked for when it was done, because the screen is new and the words are the same.
            if line == worked, !warned, action.verb != "scroll", again || !Policy.repeats(keys: Input.normalize(action.text ?? "")) {
                warned = true
                steps.append("\(line) -> not done again, delivery was attempted and the goal counts from the start. Reply done, or repeat it "
                    + "only if the user asked for it more than once")
                continue
            }
            if again { return (.unverified, "已尝试相对操作，未重复执行。请核对结果。") }
            if action.verb == "type", Policy.chats.contains(seen.shot.bundle) || Policy.consoles.contains(seen.shot.bundle) {
                guard action.text?.rangeOfCharacter(from: .newlines) == nil else { return (.asking, "多行输入可能直接提交，请手动处理。") }
            }
            let guess = isGuess(action)
            if guess, guesses <= 0 {
                if guesses < 0 { return (.asking, "还要打开“\(action.text ?? "")”吗？") }
                guesses = -1
                steps.append("\(line) -> not done, one was already opened for this name. If the user named another thing, reply open "
                    + "with the user's own word for it, otherwise reply done")
                continue
            }
            let question = await desk.approval(for: action, on: seen)
            try Task.checkCancellation()
            guard ticket == revision else { continue }
            // Changing a text as the user asked can be undone. Everything else that needs approval gets it by hand.
            if let question, question.risks != [.edit] || !Policy.asked(for: question.risks, in: said) {
                let outbound = question.risks.contains(where: \.once)
                var content = ""
                if outbound {
                    guard let recipient = seen.recipient,
                          action.verb == "press" || (action.verb == "click" && seen.control(action) != nil)
                    else { return (.asking, "无法核实收件人和完整内容，请手动发送。") }
                    content = "\n对象：\(recipient.debugDescription)\n全文：\(seen.draft.debugDescription)"
                }
                guard await confirm(question.text + "？" + content) else {
                    try Task.checkCancellation()
                    return (.asking, "没有执行。接下来怎么做？")
                }
                guard ticket == revision else { return (.asking, "目标已变更，原确认已失效。") }
                let current = try await desk.observe(after: nil, closely: false)
                guard current.agrees(with: seen), current.sameTarget(action, as: seen),
                      await desk.approval(for: action, on: current) == question else {
                    return (.asking, "目标或内容已变化，原确认已失效。")
                }
                seen = current
                seen.approved = true
            }
            try Task.checkCancellation()
            guard ticket == revision else { continue }
            dispatching = true
            sent = true
            _ = lap()
            let outcome: Outcome
            do { outcome = try await desk.perform(action, on: seen) } catch {
                steps.append("\(line) -> interrupted, maybe partly done")
                throw error
            }
            dispatching = false
            try Task.checkCancellation()
            verification.record(action, outcome, on: seen)
            (measure.act, measure.result) = (lap(), outcome.name)
            switch outcome {
            case .done, .proven, .written, .doubtful:
                self.acted()
                (acted, mayRead, waits, worked) = (steps.count, true, 0, line)
                proven = outcome.name == "proven"
                unconfirmed = action.verb == "click" && outcome.name == "doubtful"
                steps.append(line + outcome.evidence)
                if guess { guesses = 0 }

            case .unseen(let state):
                self.acted()
                steps.append("\(line) -> attempted, " + (state.isEmpty ? "which no screenshot shows" : state))
            case .stale: steps.append("\(line) -> not done, the target moved or is covered, or the user moved the mouse")
                if stuck() { return (.asking, "这一步一直做不了。要换个做法吗？") }
            case .several(let places): return whichOf(places, for: action.text ?? "")
            case .refused(let reason):
                steps.append("\(line) -> not done: \(reason)")
                if stuck() { return (.asking, "这一步一直做不了。要换个做法吗？") }
            case .missing(let names):
                let name = action.text ?? ""
                guard miss(name, among: names) else { return (.asking, "没有找到“\(name)”。要打开哪一个？") }
                steps.append("\(line) -> not done: nothing has exactly this name. These can be opened: "
                    + names.map { "\"\($0.prefix(80))\"" }.joined(separator: ", "))
            case .switched(let app): return (.paused, "\(app.isEmpty ? "其他 App" : app) 到了最前面，所以先暂停")
            }
        }
        return (.paused, "已经做了 \(Self.limit) 步还没完成，所以先暂停")
    }

    /// `SYSTEM` in planner.py explains this line to the model.
    // An ambient transcript or a model decision alone must not enable image sharing.
    static func requestsDisplay(_ goal: String) -> Bool {
        let text = goal.lowercased()
        guard !["不要", "别", "不用", "not ", "don't"].contains(where: text.contains) else { return false }
        return ["整个屏幕", "整个桌面", "所有窗口", "菜单栏", "程序坞", "whole screen", "entire screen",
                "all windows", "menu bar", "the dock"].contains(where: text.contains)
    }

    /// What the model replies to words that were only heard and are meant for the agent. `messages` in planner.py asks for it.
    private static let isRequest = Action(verb: "read")

    /// "Don't look" must not lead to a look, whatever the model makes of it. An answer may also begin with "don't move it".
    static func forbids(_ words: String, answering: Bool = false) -> Bool {
        let refusal = #"^\s*(请|先|你)*(不要|不用|不许|别|do not\b|don['’]?t\b)"# + (answering ? "[^，。,.]*(看|读|截|屏幕|look|read|screen)" : "")
        return words.range(of: refusal, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func screenRequest(_ words: String) -> Bool {
        let chinese = "^(请|麻烦|可以|你|能不能|我想|我需要|能否|请问)*(帮我|给我|打开|关闭|点击|双击|切换|查找|搜索|输入|复制|粘贴|保存|修改|删除|翻译|解释|讲讲|总结|分析|读一下|看一下|告诉我|滚动|选中|放大|缩小|调整|新建|创建|移动|拖动|发送|写一个|写一段|请看|请读|请讲|请把|请将|请用|请在|请你)"
        let english = #"^(please |can you |could you )?(open|close|click|type|read|explain|summarize|translate|show|find|search|save|edit|copy|paste|select|scroll|move|create|describe)\b"#
        let prefix = chinese + "|" + english
        return words.trimmingCharacters(in: .whitespacesAndNewlines).range(of: prefix, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let onlyHeard = "the newest words were only heard"
    private static let meanwhile = "heard meanwhile: "

    /// Steps that begin like this are the user's words. A question to the user belongs to its answer.
    private static let spoken = [meanwhile, "the user added: ", "the user answered: "]

    /// The last actions and the last things that were said. Neither can push the other out.
    private static func recent(_ steps: [String]) -> [String] {
        var said = 12, taken = 20
        return steps.reversed().filter { step in
            if (spoken + ["asked the user: "]).contains(where: step.hasPrefix) {
                said -= 1
                return said >= 0
            }
            taken -= 1
            return taken >= 0
        }.reversed()
    }

    /// So that the model does not go looking for what the user named.
    private var known: [String] { desk.mentioned(in: said).map { "this Mac has \"\($0)\", which open finds by this name" } }

    private func request(_ seen: Observation, goal: String, steps: [String], heard: Bool, closely: Bool = false) -> PlanRequest {
        if heard {
            return PlanRequest(goal: goal, earlier: [], steps: Self.recent(steps) + [Self.onlyHeard],
                               app: "", bundle: "", window: "", focus: "", selected: "", controls: [],
                               image: "", width: 0, height: 0, closely: false)
        }
        let image = seen.shot.image.flatMap(Desktop.jpeg)
        return PlanRequest(goal: goal, earlier: earlier, steps: known + Self.recent(steps), app: seen.shot.app, bundle: seen.shot.bundle, window: seen.window, focus: seen.focus, selected: seen.selected,
                           controls: seen.controls.map(\.line), image: image?.base64EncodedString() ?? "",
                           width: image == nil ? 0 : seen.shot.image?.width ?? 0,
                           height: image == nil ? 0 : seen.shot.image?.height ?? 0, closely: closely)
    }

    private func describe(_ action: Action, _ seen: Observation) -> String {
        let place = seen.control(action)?.line ?? action.x.flatMap { x in action.y.map { "\(x) \($0)" } }
        let end = action.x2.flatMap { x in action.y2.map { "to \(x) \($0)" } }
        return [action.verb == "system" ? "press" : action.verb, action.text, action.times.map(String.init), place, end].compactMap { $0 }.joined(separator: " ")
    }

    private static func explain(_ code: String) -> String {
        switch code {
        case "permission": return "需要在系统设置里允许“屏幕录制”和“辅助功能”"
        case "microphone_permission": return "需要在系统设置里允许 Cielibredive 使用麦克风。现在可以先打字"
        case "microphone": return "麦克风或语音识别用不了。现在可以先打字"
        case "credential": return "DeepSeek 密钥缺失或无效"
        case "balance": return "DeepSeek 余额不足"
        case "busy": return "DeepSeek 正忙，请稍后再试"
        case "network", "timeout", "http": return "连不上 DeepSeek，请检查网络"
        case "blocked": return "密码类 App 和密码框不会被截图或操作"
        case "no_app": return "没有找到要操作的 App"
        case "grammar", "bounds", "incomplete": return "模型多次给出无法执行的回复"
        case "launch": return "规划进程没有启动"
        default: return "出错了，请重试"
        }
    }
}
