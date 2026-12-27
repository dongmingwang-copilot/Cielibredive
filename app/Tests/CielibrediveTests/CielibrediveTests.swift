import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import Speech
import Testing
@testable import Cielibredive

@MainActor
private final class FakeDesk: Desk {
    var image: CGImage?
    var performed: [String] = []
    var outcomes: [Outcome] = []
    var ask: String?, risks: Set<Policy.Risk> = [.final]
    var recipient: String?
    var document: URL?
    var changed = true, tidied = 0
    /// The window's title at each look. The last one stays.
    var titles: [String] = []
    var onPerform: () -> Void = {}

    func tidy() { tidied += 1 }
    var apps: Set<String> = [], items: Set<String> = [], unfinished: Set<String> = []
    var words: [String: [String]] = [:]
    func names(of name: String) -> [String] { words[name] ?? [] }
    func mentioned(in said: String) -> [String] { items.filter(said.contains).sorted() }
    func kind(of name: String) -> Kind? { apps.contains(name) ? .app : items.contains(name) ? .item : nil }
    func goesOn(after heard: String) -> Bool { unfinished.contains(heard) }
    var userIsActive = false, draft = "", wrote = false
    func wroteDocument(since start: Date) -> Bool { wrote }
    func open(_ name: String) async throws -> Outcome {
        if apps.contains(name), outcomes.isEmpty { outcomes = [.proven("foreground match")] }
        return try await act(name)
    }

    func observe(after previous: Observation?, closely: Bool) async throws -> Observation {
        let shot = Shot(pid: 1, app: "Fake", bundle: "fake", windows: [], bounds: .zero, image: image, thumbnail: [])
        let rows = recipient.map { [Control(element: AXUIElementCreateApplication(1), role: "AXRow", name: $0,
                                             state: "selected", frame: .zero, isSelected: true)] } ?? []
        return Observation(shot: shot, window: titles.count > 1 ? titles.removeFirst() : titles.first ?? "", focus: "", draft: draft, controls: rows, changed: changed, document: document)
    }

    func approval(for action: Action, on seen: Observation) async -> Question? { ask.flatMap { Question($0, risks) } }

    func perform(_ action: Action, on seen: Observation) async throws -> Outcome {
        try await act(action.text ?? action.verb)
    }

    private func act(_ what: String) async throws -> Outcome {
        onPerform()
        try Task.checkCancellation()
        performed.append(what)
        return outcomes.isEmpty ? .done : outcomes.removeFirst()
    }
}

@MainActor
@Suite struct AgentTests {
    func press(_ key: String) -> Plan { Plan(note: "", action: Action(verb: "press", text: key)) }
    func done(_ text: String = "ok") -> Plan { Plan(note: "", action: Action(verb: "done", text: text)) }

    func until(_ agent: Agent, _ phases: Agent.Phase...) async {
        for _ in 0..<400 where !phases.contains(agent.phase) { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(phases.contains(agent.phase))
    }

    @Test func runsStepsUntilDone() async {
        let desk = FakeDesk()
        var seen: [[String]] = [], plans = [press("a"), press("b"), done("完成")]
        let agent = Agent(desk: desk) { seen.append($0.steps); return plans.removeFirst() }
        agent.submit(" go ")
        await until(agent, .unverified)
        #expect(desk.performed == ["a", "b"] && agent.message == "未核实任务结果")
        #expect(seen == [[], ["press a"], ["press a", "press b"]])
    }

    @Test func ignoresASecondGoalWhileBusy() async {
        let desk = FakeDesk()
        var goals: [String] = []
        let agent = Agent(desk: desk) { goals.append($0.goal); return self.done() }
        agent.submit("one"); agent.submit("two")
        await until(agent, .unverified)
        #expect(goals == ["one"])
    }

    @Test func missingRecipientNeverSends() async {
        let desk = FakeDesk()
        desk.ask = "发送"
        desk.risks = [.send]
        desk.draft = "晚点到"
        let agent = Agent(desk: desk) { _ in self.press("return") }
        agent.submit("把它发给张三")
        await until(agent, .asking)
        #expect(desk.performed.isEmpty)
    }

    @Test func approvalIsRequiredAndUsedOnce() async {
        let desk = FakeDesk()
        desk.ask = "点击“发送”"
        // The target moved, so even an attempt that sent nothing needs a new approval: it may be another target now.
        desk.outcomes = [.stale, .done]
        var plans = [press("a"), press("a"), press("b")]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("go")
        await until(agent, .confirming)
        #expect(desk.performed.isEmpty)
        let firstApproval = agent.approvalID
        for count in 1...2 {
            if count == 2 {
                agent.decide(true, id: firstApproval)
                await settle()
                #expect(desk.performed.count == 1 && agent.phase == .confirming)
            }
            agent.decide(true, id: agent.approvalID)
            for _ in 0..<400 where desk.performed.count < count { await settle(5) }
            await until(agent, .confirming)
            #expect(desk.performed.count == count)
        }
        agent.decide(false)
        await until(agent, .asking)
        #expect(desk.performed == ["a", "a"])
    }

    @Test func stopSendsNothingMore() async {
        let desk = FakeDesk()
        var interrupted = 0
        let agent = Agent(desk: desk, interrupt: { interrupted += 1 }) { _ in self.press("a") }
        desk.onPerform = { [weak agent] in agent?.stop() }
        agent.submit("go")
        await until(agent, .idle)
        #expect(desk.performed.isEmpty && interrupted == 1)
    }

    @Test func stopWhileThinkingOrConfirming() async {
        let desk = FakeDesk()
        let thinking = Agent(desk: desk) { _ in
            try await Task.sleep(for: .seconds(5))
            return self.press("late")
        }
        thinking.submit("go")
        try? await Task.sleep(for: .milliseconds(20))
        thinking.stop()
        await until(thinking, .idle)

        desk.ask = "x"
        let confirming = Agent(desk: desk) { _ in self.press("a") }
        confirming.submit("go")
        await until(confirming, .confirming)
        confirming.stop()
        confirming.decide(true, id: confirming.approvalID)
        await until(confirming, .idle)
        #expect(desk.performed.isEmpty)
    }

    @Test func pausesWhenTheUserSwitchesApps() async {
        let desk = FakeDesk()
        desk.outcomes = [.switched("Mail")]
        var goals: [String] = [], plans = [press("a"), done()]
        let agent = Agent(desk: desk) { goals.append($0.goal); return plans.removeFirst() }
        agent.submit("write a note")
        await until(agent, .paused)
        #expect(agent.message.contains("Mail"))
        agent.submit("继续")
        await until(agent, .unverified)
        #expect(goals == ["write a note", "write a note"])
    }

    @Test func stopsWhenNothingChanges() async {
        let desk = FakeDesk()
        desk.changed = false
        let agent = Agent(desk: desk) { _ in self.press("a") }
        agent.submit("go")
        await until(agent, .asking)
        #expect(desk.performed.count == 4)
    }

    @Test func endsAtTheStepLimit() async {
        let desk = FakeDesk()
        let agent = Agent(desk: desk) { _ in self.press("down") }
        agent.submit("go")
        await until(agent, .paused)
        #expect(desk.performed.count == Agent.limit)
    }

    @Test(arguments: [("grammar", 3), ("credential", 1), ("balance", 1)])
    func boundsRetries(code: String, calls: Int) async {
        let desk = FakeDesk()
        var count = 0
        let agent = Agent(desk: desk) { _ in count += 1; throw Failure(code) }
        agent.submit("go")
        await until(agent, .failed)
        #expect(count == calls && desk.performed.isEmpty && !agent.message.isEmpty)
    }
}

extension AgentTests {
    private func settle(_ time: Int = 60) async { try? await Task.sleep(for: .milliseconds(time)) }

    @Test func aPreparedPlanIsUsedOnceForTheSameWords() async {
        let desk = FakeDesk()
        var goals: [String] = [], plans = [press("a"), done()]
        let agent = Agent(desk: desk) { goals.append($0.goal); return plans.removeFirst() }
        agent.hear(.pause("新建备忘录"))
        await settle()
        #expect(goals == ["新建备忘录"] && desk.performed.isEmpty && agent.phase == .idle)
        agent.hear(.sentence("新建备忘录"))
        await until(agent, .unverified)
        #expect(goals.count == 2 && desk.performed == ["a"])
    }

    @Test func aPlanForUnfinishedWordsIsDropped() async {
        let desk = FakeDesk()
        let agent = Agent(desk: desk) { $0.goal == "删除这个文件" ? self.press("wrong") : self.done() }
        agent.hear(.pause("删除这个文件"))
        await settle()
        agent.hear(.sentence("删除这个文件的备注"))
        await until(agent, .unverified)
        #expect(desk.performed.isEmpty)
    }

    private var heard: String { "the newest words were only heard" }

    @Test func unfinishedSpeechCannotOpenApps() async {
        let desk = FakeDesk()
        desk.apps = ["Notes"]
        var steps: [[String]] = []
        let agent = Agent(desk: desk) {
            steps.append($0.steps)
            return steps.count == 1 ? Plan(note: "", action: Action(verb: "open", text: "Notes")) : self.done()
        }
        agent.hear(.pause("打开备忘录"))
        await settle()
        #expect(desk.performed.isEmpty && agent.phase == .idle)
        agent.hear(.sentence("打开备忘录写一句你好"))
        await until(agent, .unverified)
        #expect(steps == [[heard], [heard]] && desk.performed.isEmpty)
    }

    @Test func addedWordsReplaceThePlanBeingMade() async {
        let desk = FakeDesk()
        var steps: [[String]] = []
        let agent = Agent(desk: desk) {
            steps.append($0.steps)
            if steps.count == 1 { try await Task.sleep(for: .milliseconds(50)); return self.press("old") }
            return self.done()
        }
        agent.hear(.sentence("写一封信"))
        try? await Task.sleep(for: .milliseconds(20))
        agent.hear(.sentence("用英文写"))
        await until(agent, .unverified)
        #expect(desk.performed.isEmpty && steps.last == ["heard meanwhile: 用英文写"])
    }

    @Test func aSystemKeyIsPressedOnceHoweverOftenTheModelAsks() async {
        let desk = FakeDesk()
        (desk.changed, desk.outcomes) = (false, [.unseen(), .unseen()])
        func key(_ name: String, _ times: Int) -> Plan { Plan(note: "", action: Action(verb: "system", text: name, times: times)) }
        let agent = Agent(desk: desk) { _ in key("brightness-down", 2) }
        agent.submit("暗一点")
        await until(agent, .unverified)
        #expect(desk.performed == ["brightness-down"] && agent.message.contains("未"))

        // The rest of the goal still gets done, and so does another key.
        desk.performed = []
        var steps: [String] = [], plans = [key("brightness-down", 2), key("mute", 1), done("完成")]
        desk.outcomes = [.unseen(), .unseen()]
        let second = Agent(desk: desk) { steps = $0.steps; return plans.removeFirst() }
        second.submit("暗一点，然后静音")
        await until(second, .unverified)
        #expect(desk.performed == ["brightness-down", "mute"] && second.phase == .unverified)
        #expect(steps.first == "press brightness-down 2 -> attempted, which no screenshot shows")
    }

    @Test func explainsAfterReadingCloselyOnce() async {
        let desk = FakeDesk()
        let read = Plan(note: "", action: Action(verb: "read"))
        let label = Plan(note: "", action: Action(verb: "label", labels: [Label(text: "结论一", x: 1, y: 1), Label(text: "结论二", x: 2, y: 2)]))
        var requests: [PlanRequest] = [], plans: [Plan?] = [read, nil, read, label, done()]
        let agent = Agent(desk: desk) {
            requests.append($0)
            guard let plan = plans.removeFirst() else { throw Failure("timeout") }
            return plan
        }
        agent.submit("讲解这张图")
        await until(agent, .unverified)
        // Reading failed once. It is not tried again, and the answer still comes.
        #expect(requests.map(\.closely) == [false, true, false, false] && desk.performed == ["label"] && agent.message.contains("未核实"))
        agent.submit("第二点再说说")
        await until(agent, .working)
        await until(agent, .unverified)
        #expect(requests.last?.earlier.isEmpty == true)
        let tidied = desk.tidied
        agent.clear()
        #expect(desk.tidied == tidied + 1)
    }

    @Test func anExplanationWithoutAPlaceIsShownInTheBar() async {
        let desk = FakeDesk()
        desk.outcomes = [.switched("Other")]
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: Action(verb: "label", labels: [Label(text: "结论", x: 1, y: 1)])) }
        agent.submit("讲解")
        await until(agent, .unverified)
        #expect(agent.message.hasSuffix("结论"))
    }

    func open(_ name: String) -> Plan { Plan(note: "", action: Action(verb: "open", text: name)) }

    @Test(arguments: [
        ("打开信息论的文件夹", ["信息论的文件夹"]), ("请打开一下备忘录。", ["备忘录"]), ("打开桌面上的Paper吧", ["Paper"]), ("open Notes", ["Notes"]),
        ("打开信息论的文件夹和备忘录", ["信息论的文件夹", "备忘录"]), ("打开Paper、备忘录", ["Paper", "备忘录"]), ("打开A和B", ["A和B"]), ("打开下载", ["下载"]),
    ])
    func whatExistsOpensWithoutTheModel(goal: String, names: [String]) async {
        let desk = FakeDesk()
        desk.outcomes = names.map { _ in .proven("its window is open") }
        (desk.apps, desk.items) = (["备忘录", "Notes"], ["信息论的文件夹", "Paper", "A和B", "下载"])
        var asked = 0
        let agent = Agent(desk: desk) { _ in asked += 1; return self.done() }
        agent.submit(goal)
        await until(agent, .done)
        #expect(desk.performed == names && asked == 0 && agent.message == "已打开" + names.joined(separator: "、"))
    }

    @Test(arguments: ["打开信息", "打开备忘录写一句你好", "不要打开备忘录", "打开备忘录和相册", "怎么打开备忘录", "打开备忘录 (a second recognizer heard: 打开被忘录)", "打开"])
    func everythingElseIsLeftToTheModel(goal: String) async {
        let desk = FakeDesk()
        desk.apps = ["备忘录"]
        var asked = 0
        let agent = Agent(desk: desk) { _ in asked += 1; return self.done() }
        agent.submit(goal)
        await until(agent, .unverified)
        #expect(desk.performed.isEmpty && asked == 1)
    }

    @Test func aHeardNameThatMayGoOnIsLeftToTheModel() async {
        let desk = FakeDesk()
        (desk.apps, desk.unfinished) = (["信息", "备忘录"], ["打开信息"])
        var asked = 0
        let agent = Agent(desk: desk) { _ in asked += 1; return self.done() }
        agent.hear(.pause("打开信息"))
        await settle()
        agent.hear(.sentence("打开信息"))
        await until(agent, .unverified)
        #expect(desk.performed.isEmpty && asked == 1)
        // Typed words are never cut off.
        agent.submit("打开信息")
        await until(agent, .done)
        #expect(desk.performed == ["信息"] && asked == 1)
        // An app opens after the sentence and only once. The next task knows nothing of it.
        for _ in 0..<2 {
            desk.performed = []
            agent.hear(.pause("打开备忘录"))
            await settle()
            #expect(desk.performed.isEmpty)
            agent.hear(.sentence("打开备忘录"))
            await until(agent, .done)
            #expect(desk.performed == ["备忘录"] && asked == 1)
        }
    }

    @Test func aNewExactSpokenFolderOpensEvenAfterAnUnrelatedQuestion() async {
        let desk = FakeDesk()
        desk.items = ["信息论文件夹"]
        desk.outcomes = [.proven("its window is open")]
        desk.unfinished = ["打开信息论文件夹。"]
        var calls = 0
        let agent = Agent(desk: desk) { _ in
            calls += 1
            return Plan(note: "", action: Action(verb: "ask", text: "哪个文件夹？"))
        }
        agent.submit("找一下这个文件")
        await until(agent, .asking)
        agent.hear(.sentence("打开信息论文件夹。"))
        await until(agent, .done)
        #expect(desk.performed == ["信息论文件夹"] && calls == 1)
    }

    @Test func aClearSpokenRequestThatIsNotClassifiedIsVisible() async throws {
        let desk = FakeDesk()
        desk.image = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: Action(verb: "none")) }
        agent.hear(.sentence("你帮我讲讲这个公式"))
        await until(agent, .asking)
        #expect(desk.performed.isEmpty && agent.message.contains("未执行"))
    }

    @Test func whatFailsToOpenGoesToTheModel() async {
        let desk = FakeDesk()
        desk.items = ["Paper"]
        desk.outcomes = [.refused("no app opens this file")]
        var asked = 0
        let agent = Agent(desk: desk) { _ in asked += 1; return self.done() }
        agent.submit("打开Paper")
        await until(agent, .unverified)
        #expect(asked == 1)
    }

    @Test func asksWhichOfSeveralThingsIsMeant() async {
        let desk = FakeDesk()
        desk.items = ["Paper"]
        desk.outcomes = [.several(["桌面/Paper", "桌面/Paper.pdf"])]
        var seen: [String] = []
        let agent = Agent(desk: desk) { request in
            seen = request.steps
            return seen.last?.hasPrefix("open 桌面") == true ? self.done() : Plan(note: "", action: Action(verb: "open", text: "桌面/Paper.pdf"))
        }
        agent.submit("打开Paper")
        await until(agent, .asking)
        #expect(agent.message == "有几个“Paper”：桌面/Paper、桌面/Paper.pdf。要打开哪一个？" && seen.isEmpty)
        agent.submit("那个 PDF")
        await until(agent, .unverified)
        #expect(desk.performed.last == "桌面/Paper.pdf" && seen.contains { $0.contains("\"桌面/Paper.pdf\"") })
    }

    @Test func aMissingWindowIsUnverified() async {
        let desk = FakeDesk()
        desk.items = ["Paper"]
        desk.outcomes = [.doubtful("no window tells that this is open")]
        var seen: [String] = []
        let agent = Agent(desk: desk) { seen = $0.steps; return self.done("没有打开") }
        agent.submit("打开Paper")
        await until(agent, .unverified)
        #expect(seen.isEmpty && agent.message.contains("无法核实"))
    }

    @Test func nothingOpensEarlyWhileTheUserIsTyping() async {
        let desk = FakeDesk()
        (desk.apps, desk.userIsActive) = (["备忘录"], true)
        let agent = Agent(desk: desk) { _ in self.done() }
        agent.hear(.pause("打开备忘录"))
        await settle()
        #expect(desk.performed.isEmpty)
        agent.hear(.sentence("打开备忘录"))
        await until(agent, .done)
        #expect(desk.performed == ["备忘录"])
    }

    @Test(arguments: ["内容", "对象", "窗口", "允许", "取消", "原样"])
    func approvalBindsFullBodyAndRecipient(change: String) async {
        let desk = FakeDesk()
        desk.ask = "发送"
        desk.risks = [.send]
        desk.draft = String(repeating: "字", count: 240) + "最后"
        desk.titles = ["张三"]
        desk.recipient = "张三"
        let agent = Agent(desk: desk) { _ in desk.performed.isEmpty ? self.press("return") : self.done() }
        agent.submit("把它发给张三")
        await until(agent, .confirming)
        #expect(agent.message.contains("张三") && agent.message.contains("最后"))
        switch change {
        case "内容": desk.draft += "!"
        case "对象": desk.recipient = "李四"
        case "窗口": desk.titles = ["李四"]
        case "允许": agent.hear(.sentence("允许"))
        case "取消": agent.stop()
        default: break
        }
        agent.decide(true, id: agent.approvalID)
        await until(agent, change == "取消" ? .idle : change == "原样" ? .unverified : .asking)
        #expect(desk.performed == (change == "原样" ? ["return"] : []))
    }

    @Test func unrelatedWriteCannotProveSave() async {
        let desk = FakeDesk()
        desk.wrote = true
        var plans = [press("cmd+s"), done("已保存")]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("保存一下")
        await until(agent, .unverified)
        #expect(!agent.message.contains("已保存") && plans.isEmpty)
    }

    @Test func savesOnlyWhatTheUserAskedToSaveAndOnlyOnce() async {
        let desk = FakeDesk(), save = press("cmd+s"), file = URL(fileURLWithPath: "/synthetic/a.txt")
        let saved = Outcome.written(file)
        desk.document = file
        func run(_ goal: String, _ plans: [Plan], _ outcomes: [Outcome]) async -> [String] {
            var plans = plans, steps: [String] = []
            (desk.outcomes, desk.performed) = (outcomes, [])
            let agent = Agent(desk: desk) { steps = $0.steps; return plans.removeFirst() }
            agent.submit(goal)
            await until(agent, goal == "保存一下" ? .done : .unverified)
            return steps
        }
        var steps = await run("最后加一句你好", [press("a"), save, done()], [])
        #expect(desk.performed == ["a"] && steps.last?.contains("the user did not ask to save") == true)
        // It insists, because running the file needs it.
        _ = await run("改好并运行", [save, save, done()], [saved])
        #expect(desk.performed == ["cmd+s"])
        steps = await run("保存一下", [save, save, done()], [saved])
        #expect(desk.performed == ["cmd+s"] && steps.last?.contains("it is already saved") == true)
    }

    @Test func aStepTellsWhereItLed() async {
        let desk = FakeDesk()
        desk.titles = ["图片", "资料", "资料"]
        var plans = [press("cmd+up"), Plan(note: "", action: Action(verb: "wait")), done()], steps: [String] = []
        let agent = Agent(desk: desk) { request in
            steps = request.steps
            if steps.count == 1 { desk.changed = false }
            return plans.removeFirst()
        }
        agent.submit("回到上一级")
        await until(agent, .unverified)
        #expect(steps == ["press cmd+up -> the window changed from \"图片\" to \"资料\"", "wait -> nothing changed, so nothing is loading"], "\(steps)")
        #expect(agent.message == "未核实任务结果")
    }

    /// All that the model is told, until the agent rests.
    fileprivate func told(_ goal: String, _ plans: [Plan], on desk: FakeDesk) async -> (steps: [String], agent: Agent) {
        var plans = plans, steps: [String] = []
        let agent = Agent(desk: desk) { steps = $0.steps; return plans.removeFirst() }
        agent.submit(goal)
        await until(agent, .unverified, .asking, .failed)
        return (steps, agent)
    }

    @Test func whatWorkedIsNotDoneTwiceByMistake() async {
        var desk = FakeDesk()
        let up = press("cmd+up")
        #expect(await told("回到上一级", [up, up, done()], on: desk).agent.phase == .unverified && desk.performed == ["cmd+up"])
        // An explicit count allows two. Missing feedback never implies permission to repeat.
        desk = FakeDesk()
        _ = await told("往上两级", [up, up, up, done()], on: desk)
        #expect(desk.performed == ["cmd+up", "cmd+up"])
        desk = FakeDesk()
        _ = await told("往下", [press("down"), press("down"), done()], on: desk)
        #expect(desk.performed == ["down", "down"])
        desk = FakeDesk()
        desk.changed = false
        _ = await told("回到上一级", [up, up, done()], on: desk)
        #expect(desk.performed == ["cmd+up"])
    }

    @Test func givesUpWhatIsRefusedThreeTimes() async {
        for outcome in [Outcome.refused("no"), .stale] {
            let desk = FakeDesk()
            desk.outcomes = Array(repeating: outcome, count: 9)
            let end = await told("go", Array(repeating: press("a"), count: 9), on: desk)
            #expect(end.agent.phase == .asking && desk.performed.count == 3)
        }
    }

    @Test func readAfterEditIsNeverCompletion() async {
        let read = Plan(note: "", action: Action(verb: "read", x: 1, y: 1, x2: 9, y2: 9))
        let end = await told("最后加一句你好", [press("a"), read, done()], on: FakeDesk())
        #expect(end.agent.phase == .unverified && end.steps.last == "read -> done, now reply label")
        for (goal, plans) in [("翻页，然后讲解这张图", [press("a"), read, done()]), ("这张图", [read, done()])] {
            #expect(await told(goal, plans, on: FakeDesk()).steps.last == "read -> done, now reply label", "\(goal)")
        }
    }

    @Test func theUserHearsOfADoubtfulLastStep() async {
        let desk = FakeDesk()
        var plans = [press("a"), done("好了"), press("a"), press("b"), done("好了")], steps: [String] = []
        desk.outcomes = [.doubtful("the field reads \"x\""), .doubtful("the field reads \"x\""), .proven("the field contains it")]
        let agent = Agent(desk: desk) { steps = $0.steps; return plans.removeFirst() }
        agent.submit("go")
        await until(agent, .unverified)
        #expect(steps.last?.hasSuffix(" -> the field reads \"x\"") == true && agent.message == "未核实任务结果")
        // What the app itself shows needs no change on the screen.
        desk.changed = false
        agent.submit("again")
        await until(agent, .unverified)
        #expect(steps.last?.hasSuffix(" -> the field contains it") == true && agent.message.contains("未"))
    }

    @Test func everyRequestIsCounted() async {
        let desk = FakeDesk()
        var measures: [Measure] = []
        let usage = Usage(first_ms: 1, model_ms: 2, input_tokens: 3, output_tokens: 4, cached_tokens: 0)
        let agent = Agent(desk: desk, record: { measures.append($0) }) { _ in
            try await Task.sleep(for: .milliseconds(20))
            return Plan(note: "", action: Action(verb: "done", text: "ok"), usage: usage)
        }
        agent.hear(.pause("讲讲这"))
        agent.hear(.pause("讲讲这一页"))
        await settle()
        agent.hear(.sentence("讲讲这一页"))
        await until(agent, .unverified)
        let requests = measures.filter { $0.kind == .request }
        // The first was given up. The second was used, and its cost is known.
        #expect(requests.allSatisfy { $0.early == true } && requests.last?.usage == usage && requests.last?.result == "done")
        #expect(measures.contains { $0.kind == .step && $0.early == true && $0.look == nil } && measures.last?.kind == .task)
    }

    @Test func sendingWaitsForManualApproval() async {
        let desk = FakeDesk()
        desk.ask = "发送"
        desk.risks = [.send]
        desk.draft = "晚点到"
        desk.titles = ["张三"]
        desk.recipient = "张三"
        let agent = Agent(desk: desk) { _ in self.press("return") }
        agent.hear(.sentence("给张三发晚点到"))
        await until(agent, .confirming)
        await settle()
        #expect(agent.phase == .confirming && desk.performed.isEmpty)
        agent.stop()
        await until(agent, .idle)
    }

    @Test func theUsersHandPausesTheTask() async {
        let desk = FakeDesk()
        var plans = [press("a"), done()], measures: [Measure] = []
        let agent = Agent(desk: desk, record: { measures.append($0) }) { _ in
            if plans.count == 2 { try await Task.sleep(for: .milliseconds(100)) }
            return plans.removeFirst()
        }
        agent.submit("go")
        await settle()
        agent.pause("你接手了")
        await until(agent, .paused)
        #expect(agent.message == "你接手了" && desk.performed.isEmpty)
        agent.hear(.sentence("继续"))
        await until(agent, .unverified)
        #expect(measures.contains { $0.kind == .task && $0.result == "paused" && $0.first == nil } && measures.last?.result == "unverified")
    }

    @Test func halfANameOpensNoFolder() async {
        let desk = FakeDesk()
        desk.apps = ["Notes", "Mail"]
        var names = ["Personal Info", "Information Theory"]
        let agent = Agent(desk: desk) { request in
            request.steps.contains { $0.hasPrefix("open") } ? self.done() : self.open(names.removeFirst())
        }
        agent.hear(.pause("打开信息"))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(desk.performed.isEmpty)
        agent.hear(.pause("打开信息论的文件夹"))
        agent.hear(.sentence("打开信息论的文件夹"))
        await until(agent, .unverified)
        #expect(desk.performed == ["Information Theory"])
    }

    @Test func noAppOpensBeforeTheSentenceEnds() async {
        let desk = FakeDesk()
        desk.apps = ["Notes", "Mail"]
        var names = ["Notes", "Mail"]
        let agent = Agent(desk: desk) { _ in self.open(names.removeFirst()) }
        agent.hear(.pause("打开备忘录"))
        try? await Task.sleep(for: .milliseconds(50))
        agent.hear(.pause("打开备忘录和邮件"))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(desk.performed.isEmpty)
    }

    @Test func aMissingNameOpensOneThingAtMost() async {
        let desk = FakeDesk()
        desk.outcomes = [.missing(["Personal Info", "Information Theory", "Paper", "作业.pdf"])]
        var plans = [open("信息"), open("Personal Info"), open("information theory"), open("作业"), open("Information Theory"), done()]
        var last: [String] = []
        let agent = Agent(desk: desk) { last = $0.steps; return plans.removeFirst() }
        agent.submit("打开信息的文件夹")
        await until(agent, .asking)
        #expect(desk.performed == ["信息文件夹", "Personal Info"] && agent.message == "还要打开“作业”吗？")
        #expect(last.last?.contains("not done, one was already opened") == true)
        // The answer is a new choice.
        agent.submit("信息论那个")
        await until(agent, .unverified)
        #expect(desk.performed == ["信息文件夹", "Personal Info", "Information Theory"])
    }

    /// As the real model did it: it goes to the second listed name without trying the user's word first.
    @Test func aSecondNamedThingOpensAfterTheHint() async {
        let desk = FakeDesk(), names = ["Information Theory", "Principle of Communication", "Personal Info"]
        desk.outcomes = [.missing(names), .done, .missing(names)]
        var plans = [open("信息论 Information Theory"), open("Information Theory"), open("Principle of Communication"), open("通信原理"),
                     open("Principle of Communication"), done()]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("打开信息论和通信原理")
        await until(agent, .unverified)
        #expect(desk.performed == ["信息论 Information Theory", "Information Theory", "通信原理", "Principle of Communication"])
    }

    @Test func missingTheSameNameAgainAsksTheUser() async {
        let desk = FakeDesk(), names = ["Information Theory", "Personal Info"]
        desk.outcomes = [.missing(names), .done, .missing(names)]
        var plans = [open("信息"), open("Personal Info"), open("信息论")]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("打开信息论的文件夹")
        await until(agent, .asking)
        #expect(desk.performed == ["信息", "Personal Info", "信息论文件夹"] && agent.message == "没有找到“信息论文件夹”。要打开哪一个？")
    }

    /// As the real model did it: it drops the word "folder", which would open the app Messages.
    @Test func aFolderNeverBecomesAnApp() async {
        let desk = FakeDesk()
        desk.outcomes = [.missing(["Personal Info"]), .missing(["Personal Info"])]
        var plans = [open("信息的文件夹"), open("信息")]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("打开信息的文件夹")
        await until(agent, .asking)
        #expect(desk.performed == ["信息的文件夹", "信息文件夹"])

        // Nor under its other name.
        desk.performed = []
        desk.words = ["Messages": ["信息", "Messages"]]
        plans = [open("Messages"), done()]
        let third = Agent(desk: desk) { _ in plans.removeFirst() }
        third.submit("打开信息的文件夹")
        await until(third, .unverified)
        #expect(desk.performed == ["Messages文件夹"])

        // Also before the sentence ends, and only for the thing that was called a folder.
        desk.performed = []
        desk.apps = ["信息", "备忘录"]
        plans = [open("信息"), open("备忘录"), done()]
        let second = Agent(desk: desk) { _ in plans.removeFirst() }
        second.hear(.pause("打开信息的文件夹和备忘录"))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(desk.performed.isEmpty)
        second.hear(.sentence("打开信息的文件夹和备忘录"))
        await until(second, .unverified)
        #expect(desk.performed == ["信息文件夹", "备忘录"])
    }

    @Test func aGuessCannotHideBehindTheWordFolder() async {
        let desk = FakeDesk()
        desk.outcomes = [.missing(["Personal Info", "Information Theory"])]
        var plans = [open("信息文件夹"), open("Personal Info"), open("Information Theory folder"), open("Information Theory的文件夹")]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("打开信息的文件夹")
        await until(agent, .asking)
        #expect(desk.performed == ["信息文件夹", "Personal Info"])
    }

    @Test func severalNamedThingsAllOpen() async {
        let desk = FakeDesk()
        desk.outcomes = [.missing(["Information Theory", "Principle of Communication", "Paper"]), .done, .done, .missing(["Information Theory", "Principle of Communication", "Paper"])]
        var plans = [open("信息论"), open("Information Theory"), open("Paper"), open("通信原理"), open("Principle of Communication"), done()]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("打开信息论、Paper 和通信原理")
        await until(agent, .unverified)
        #expect(desk.performed == ["信息论", "Information Theory", "Paper", "通信原理", "Principle of Communication"])
    }

    @Test func hearsThatAListedNameMayGoOn() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!Memory.words.goesOn(after: "打开信息", in: folder))
        for line in ["信息 Messages", "信息论 Information Theory", "QQ", "QQ音乐 QQMusic", "备忘录 Notes", "Safari浏览器 Safari"] { #expect(Memory.words.add(line, in: folder)) }
        #expect(Memory.words.names(of: "信息论", in: folder).contains("Information Theory"))
        #expect(Memory.words.names(of: "信息论 information theory", in: folder).contains("Information Theory"))
        #expect(Memory.words.names(of: "Messages", in: folder).contains("信息") && !Memory.words.names(of: "信息", in: folder).contains("信息论"))
        #expect(Memory.words.names(of: "Personal Info", in: folder).isEmpty && Memory.words.names(of: "", in: folder).isEmpty)
        for heard in ["打开信息", "打开QQ。", "open info"] { #expect(Memory.words.goesOn(after: heard, in: folder), "\(heard)") }
        for heard in ["打开信息论", "打开 Safari", "打开QQ音乐", "打开备忘录", "open notes", ""] { #expect(!Memory.words.goesOn(after: heard, in: folder), "\(heard)") }
    }

    @Test func onlyTheUserCanAskForAMemory() async {
        let desk = FakeDesk()
        let remember = Plan(note: "", action: Action(verb: "remember", text: "投稿截止 3 月"))
        var plans = [remember, done("好了"), remember]
        let agent = Agent(desk: desk) { _ in plans.removeFirst() }
        agent.submit("看看这个网页")
        await until(agent, .unverified)
        #expect(desk.performed.isEmpty)
        agent.submit("记住投稿截止是 3 月")
        await until(agent, .confirming)
        #expect(desk.performed.isEmpty && agent.message.contains("投稿截止 3 月"))
        agent.decide(true, id: agent.approvalID)
        await until(agent, .done)
        #expect(desk.performed == ["投稿截止 3 月"] && agent.message == "已记住：投稿截止 3 月")
    }

    @Test func memoryKeepsWhatIsThere() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "memory.txt")
        #expect(Memory.memory.add("第一件\n事", in: folder) && Memory.memory.add("第二件", in: folder) && Memory.memory.add("第二件", in: folder))
        #expect(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").dropFirst() == ["第一件 事", "第二件"])
        #expect(!Memory.memory.add("# 注释", in: folder) && !Memory.memory.add(String(repeating: "长", count: 6000), in: folder))
        try Data([0xff, 0xfe, 0xff]).write(to: file)
        #expect(!Memory.memory.add("第三件", in: folder))
        #expect(try Data(contentsOf: file) == Data([0xff, 0xfe, 0xff]))
    }

    @Test func correctionDuringDispatchCancelsBeforePosting() async {
        let desk = FakeDesk()
        desk.changed = false
        var steps: [[String]] = []
        let agent = Agent(desk: desk) { steps.append($0.steps); return steps.count == 1 ? self.press("a") : self.done() }
        // The words arrive while the first action is being carried out.
        desk.onPerform = { [weak agent] in agent?.hear(.sentence("用英文写")) }
        agent.hear(.sentence("写一封信"))
        await until(agent, .paused)
        #expect(steps.count == 1 && desk.performed.isEmpty)
    }

    @Test func speechStopsAndRefusesButNeverApproves() async {
        let desk = FakeDesk()
        (desk.ask, desk.risks) = ("点击“确认付款”", [.final])
        let agent = Agent(desk: desk) { _ in self.press("a") }
        agent.hear(.sentence("帮我付款"))
        await until(agent, .confirming)
        for words in ["允许", "好的", "确认"] { agent.hear(.sentence(Ear.Phrase(words))) }
        await settle()
        #expect(agent.phase == .asking)
        #expect(desk.performed.isEmpty)
        await until(agent, .asking)
        agent.hear(.sentence("再试一次"))
        await until(agent, .confirming)
        agent.hear(.pause("停"))
        await until(agent, .idle)
        #expect(desk.performed.isEmpty)
    }

    @Test func bothHearingsReachTheModelAndEitherCanStop() async {
        #expect(Ear.Phrase("打开备忘录。", other: "打开备忘录").goal == "打开备忘录。")
        var goals: [String] = []
        let agent = Agent(desk: FakeDesk()) { goals.append($0.goal); return self.press("a") }
        agent.hear(.sentence(Ear.Phrase("打开 sfari", other: "打开Safari")))
        await settle()
        agent.hear(.pause(Ear.Phrase("听", other: "停")))
        await until(agent, .idle)
        #expect(goals.first?.contains("sfari") == true && goals.first?.contains("打开Safari") == true)
    }

    @Test func pausingKeepsTheTaskAndGoesOnFromTheScreen() async {
        let desk = FakeDesk()
        var requests: [PlanRequest] = []
        let agent = Agent(desk: desk) {
            requests.append($0)
            if requests.count == 2 { try await Task.sleep(for: .seconds(5)) }
            return requests.count < 3 ? self.press("a") : self.done()
        }
        agent.hear(.sentence("写一封信"))
        for _ in 0..<400 where requests.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        agent.hear(.pause("暂停"))
        await until(agent, .paused)
        // Other talk is not for the agent now, and the repeated word does no harm.
        for words in ["暂停", "晚上吃什么", "允许"] { agent.hear(.sentence(Ear.Phrase(words))) }
        await settle()
        #expect(agent.phase == .paused && requests.count == 2 && desk.performed == ["a"])
        agent.hear(.sentence("继续，用英文写"))
        await until(agent, .unverified)
        #expect(requests.last?.goal == "写一封信" && desk.performed == ["a"])
        #expect(requests.last?.steps.first == "press a" && requests.last?.steps.last == "the user added: 继续，用英文写")
    }

    @Test func anInterruptedActionIsNotForgotten() async {
        let desk = FakeDesk()
        var steps: [[String]] = []
        let agent = Agent(desk: desk) { steps.append($0.steps); return steps.count == 1 ? self.press("a") : self.done() }
        desk.onPerform = { [weak agent] in agent?.pause() }
        agent.submit("go")
        await until(agent, .paused)
        #expect(desk.performed.isEmpty)
        agent.resume()
        await until(agent, .unverified)
        #expect(steps.last?.first == "press a -> interrupted, maybe partly done")
    }

    @Test func stopEndsAPausedTask() async {
        let desk = FakeDesk()
        desk.ask = "点击“发送”"
        let agent = Agent(desk: desk) { _ in self.press("a") }
        agent.submit("go")
        await until(agent, .confirming)
        agent.pause()
        await until(agent, .paused)
        agent.resume()
        await until(agent, .confirming)
        agent.pause()
        agent.stop()
        await until(agent, .idle)
        agent.submit("go")
        await until(agent, .confirming)
        agent.pause()
        await until(agent, .paused)
        agent.stop()
        agent.resume()
        await settle()
        #expect(agent.phase == .idle && desk.performed.isEmpty)
    }

    @Test func talkThatIsNotARequestDoesNothing() async {
        let desk = FakeDesk()
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: Action(verb: "none")) }
        agent.hear(.sentence("晚上吃什么"))
        await until(agent, .idle)
        await settle()
        #expect(agent.phase == .idle && agent.message.isEmpty && desk.performed.isEmpty)
    }

    @Test func otherTalkLeavesTheQuestionOpen() async {
        var requests: [PlanRequest] = []
        let replies = [Action(verb: "ask", text: "哪个文件夹？"), Action(verb: "none"), Action(verb: "done", text: "好了"), Action(verb: "none")]
        let agent = Agent(desk: FakeDesk()) { requests.append($0); return Plan(note: "", action: replies[requests.count - 1]) }
        agent.hear(.sentence("把报告移过去"))
        await until(agent, .asking)
        agent.hear(.sentence("晚上吃什么"))
        await until(agent, .working)
        await until(agent, .asking)
        #expect(agent.message == "哪个文件夹？")
        agent.hear(.sentence("下载"))
        await until(agent, .unverified)
        // The unrelated talk has left no trace.
        #expect(requests.count == 3 && requests[2].goal == "把报告移过去")
        #expect(requests.last?.steps == ["asked the user: 哪个文件夹？", "the user answered: 下载", heard])
        // Nor does it wipe a result.
        agent.hear(.sentence("明天见"))
        await until(agent, .working)
        await until(agent, .unverified)
        #expect(agent.message.contains("未"))
    }

    @Test func aRequestSpokenWhileOtherTalkIsJudgedIsNotLost() async {
        var requests: [PlanRequest] = []
        let agent = Agent(desk: FakeDesk()) {
            requests.append($0)
            if requests.count == 1 { try await Task.sleep(for: .milliseconds(50)); return Plan(note: "", action: Action(verb: "none")) }
            return self.done()
        }
        agent.hear(.sentence("晚上吃什么"))
        try? await Task.sleep(for: .milliseconds(20))
        agent.hear(.sentence("打开备忘录"))
        await until(agent, .unverified)
        #expect(requests.count == 2 && requests.last?.goal == "打开备忘录" && requests.last?.steps == [heard])
    }

    @Test func steadyCorrectionsInvalidateEveryPriorAction() async {
        let desk = FakeDesk()
        var last: [String] = [], count = 0
        weak var speaker: Agent?
        let agent = Agent(desk: desk) {
            (last, count) = ($0.steps, count + 1)
            guard desk.performed.count < 12 else { return self.done() }
            speaker?.hear(.sentence("旁人的谈话"))
            return self.press("a\(desk.performed.count)")
        }
        speaker = agent
        agent.submit("go")
        await until(agent, .unverified, .paused)
        #expect(desk.performed.isEmpty && count == Agent.limit)
        #expect(last.filter { $0.hasPrefix("heard") }.count <= 12)
        agent.stop()
    }

    @Test func stopAtTheEndOfASentenceStops() async {
        let agent = Agent(desk: FakeDesk()) { _ in try await Task.sleep(for: .seconds(5)); return self.done() }
        agent.hear(.sentence("打开备忘录"))
        agent.hear(.sentence("算了，停。"))
        await until(agent, .idle)
        #expect(agent.message == "已停止")
    }

    @Test func typedWordsAreNeverIgnored() async {
        var requests: [PlanRequest] = []
        let agent = Agent(desk: FakeDesk()) { requests.append($0); return Plan(note: "", action: Action(verb: "none")) }
        agent.submit("晚上吃什么")
        await until(agent, .failed)
        #expect(requests.count == 3 && requests[0].steps.isEmpty)
    }
}

/// Synthesized speech played in real time. The microphone is not opened.
private func speech(_ text: String, voice: String = "Tingting") throws -> Ear.Source {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aiff")
    let say = try Process.run(URL(fileURLWithPath: "/usr/bin/say"), arguments: ["-v", voice, "-o", url.path, text])
    say.waitUntilExit()
    let file = try AVAudioFile(forReading: url)
    let whole = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: whole)
    try FileManager.default.removeItem(at: url)
    return { format, _ in
        let audio = Microphone.convert(whole, with: AVAudioConverter(from: whole.format, to: format)!, to: format)!
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let play = Task {
            let size = Int(format.sampleRate / 10), bytes = Int(format.streamDescription.pointee.mBytesPerFrame)
            for start in stride(from: 0, to: Int(audio.frameLength) + size * 30, by: size) {
                let part = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(size))!
                part.frameLength = AVAudioFrameCount(size)
                let target = part.audioBufferList.pointee.mBuffers.mData!
                memset(target, 0, size * bytes)
                let count = min(size, Int(audio.frameLength) - start)
                if count > 0 { memcpy(target, audio.audioBufferList.pointee.mBuffers.mData! + start * bytes, count * bytes) }
                continuation.yield(AnalyzerInput(buffer: part))
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        return Ear.Audio(stream: stream) { play.cancel(); continuation.finish() }
    }
}

@MainActor
private func sentences(_ count: Int, from ear: Ear) async throws -> [String] {
    var sentences: [String] = [], failure = ""
    ear.heard = { if case .sentence(let words) = $0 { sentences.append(words.text) } }
    ear.failed = { failure = $0 }
    ear.start()
    for _ in 0..<90 where sentences.count < count && failure.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
    ear.stop()
    #expect(failure.isEmpty && !ear.listening && ear.words.isEmpty, "\(failure)")
    return sentences
}

@MainActor
@Suite struct EarTests {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    @Test func splitsSpeechIntoSentences() async throws {
        let heard = try await sentences(2, from: Ear(source: speech("打开备忘录 [[slnc 1900]] 停止")))
        #expect(heard == ["打开备忘录", "停止"])
    }

    @Test func aShortBreathDoesNotSplitOrLoseWords() async throws {
        var lengths: [Double] = []
        let ear = Ear(refine: { lengths.append(Double($0.count) / 32000); return "again" }, source: try speech("打开备忘录 [[slnc 700]] 写一句你好"))
        #expect(try await sentences(2, from: ear) == ["again"])
        #expect(lengths.last! > 2.4, "\(lengths)")
    }

    @Test func eachPhraseIsHeardAgainWithItsOwnAudio() async throws {
        var lengths: [Double] = []
        let ear = Ear(refine: { lengths.append(Double($0.count) / 32000); return "again" },
                      source: try speech("在访达里找到上周的报告然后打开它 [[slnc 2500]] 停止"))
        #expect(try await sentences(2, from: ear) == ["again", "again"])
        // The second phrase must not carry the first one's four seconds.
        #expect(lengths.count >= 2 && lengths.last! < 3, "\(lengths)")
    }

    @Test func worksWithoutTheBilingualModel() async {
        let transcriber = Transcriber(root: root, model: URL(fileURLWithPath: "/private/var/empty/none"))
        #expect(await transcriber.text(for: Data(count: 32000)) == nil)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: Transcriber.folder.path)))
    func understandsBothLanguages() async throws {
        let transcriber = Transcriber(root: root)
        defer { transcriber.stop() }
        let ear = Ear(refine: { await transcriber.text(for: $0) }, source: try speech("Create a new note called shopping list", voice: "Samantha"))
        let heard = try await sentences(1, from: ear)
        #expect(heard.first?.lowercased().contains("new note called shopping list") == true, "\(heard)")
    }
}

@Suite struct PolicyTests {
    @Test(arguments: ["发送", "Send", "Delete…", "Don’t Save", "移到废纸篓", "Check Out", "确认付款", "退出备忘录", "Quit Notes", "清倒废纸篓"])
    func consequential(name: String) { #expect(!Policy.risks(name).isEmpty) }

    @Test(arguments: ["Next", "", "Sender", "Resend later?", "搜索", "Reorder", "How to delete a file safely on macOS", "废纸篓", "Trash"])
    func routine(name: String) { #expect(Policy.risks(name).isEmpty) }

    @Test func keys() {
        func risks(_ keys: String, _ bundle: String = "x", _ buttons: [String] = []) -> Set<Policy.Risk> {
            Policy.risks(keys: keys, bundle: bundle, buttons: buttons)
        }
        #expect(risks("return").isEmpty && risks("cmd+f").isEmpty && risks("delete").isEmpty && risks("tab", "x", ["发送"]).isEmpty)
        #expect(risks("return", "com.tencent.xinWeChat") == [.send] && risks("return", "com.apple.Terminal") == [.run])
        #expect(risks("return", "x", ["Next", "删除"]) == [.delete] && risks("space", "x", ["Send"]) == [.send])
        #expect(risks("cmd+return") == [.send] && risks("cmd+delete") == [.delete] && risks("cmd+q") == [.quit] && risks("cmd+shift+d") == [.send])
        #expect(risks("") == [.final] && risks("cmd+shift+delete") == [.final] && risks("cmd+shift+q") == [.final])
    }

    @Test(arguments: [
        ("发送", "给张三发微信说我晚点到"), ("发送", "把它发给李四"), ("Send", "reply that I agree and send it"), ("删除", "把这个文件删了"),
        ("移到废纸篓", "把旧的那份移到废纸篓"), ("退出备忘录", "关掉备忘录"), ("Don’t Save", "关闭，不保存"), ("替换", "把所有的a换成b"), ("Delete", "把它delete掉"),
    ])
    func whatTheUserAskedForNeedsNoApproval(name: String, said: String) { #expect(Policy.asked(for: Policy.risks(name), in: said)) }

    @Test(arguments: [
        // Not asked for, asked not to, or something else.
        ("发送", "打开微信"), ("发送", "写好回信，先不要发送"), ("删除", "别删除，只看看"), ("Send", "don't send it yet"), ("发布", "发消息给张三"), ("卸载", "安装这个"),
        ("删除", "打开发票"), ("发送", "看看有什么新发现"), ("退出", "打开备忘录"),
        // Never without approval, even when asked for.
        ("确认付款", "帮我付款"), ("清倒废纸篓", "清空废纸篓"), ("立即删除", "删除这个文件"), ("允许", "允许它"), ("退出登录", "退出登录"), ("Buy now", "buy it"),
    ])
    func everythingElseDoes(name: String, said: String) { #expect(!Policy.asked(for: Policy.risks(name), in: said)) }

    @Test func urls() {
        #expect(Policy.webURL("https://example.com/?q=你好") != nil)
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "https://", "example.com", "https://a:b@example.com", "x-apple.systempreferences:"] {
            #expect(Policy.webURL(bad) == nil)
        }
    }
}

@Suite struct MarkTests {
    /// The flying letters start where the icon shows them, so an open bar leaves only a trace there.
    @Test func theLettersLeaveTheIcon() throws {
        func ink(_ away: Bool) throws -> (box: CGRect, darkest: Double) {
            let side = 256, space = CGColorSpaceCreateDeviceRGB()
            let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            defer { NSGraphicsContext.current = nil }
            context.setFillColor(.white)
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            Mark.icon(away: away).draw(in: CGRect(x: 0, y: 0, width: side, height: side))
            let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            var box = CGRect.null, darkest = 255.0
            for y in 40..<216 { for x in 40..<216 {
                let color = Double((0..<3).map { pixels[(y * side + x) * 4 + $0] }.min()!)
                darkest = min(darkest, color)
                if color < 200 { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) }
            } }
            return (box, darkest)
        }
        let full = try ink(false), away = try ink(true)
        #expect(abs(full.box.width - 256 * Mark.share) < 4 && abs(full.box.midX - 128) < 2 && abs(full.box.midY - 128) < 2)
        #expect(full.darkest < 150 && away.darkest > 200 && away.darkest < 250)
    }
}

@MainActor
@Suite struct NotesTests {
    @Test func notesStayOnTheScreenAndApart() {
        let area = CGRect(x: 0, y: 30, width: 1000, height: 700), size = CGSize(width: 300, height: 100)
        for point in [CGPoint(x: 500, y: 300), CGPoint(x: 995, y: 725), CGPoint(x: 0, y: 30)] {
            var taken: [CGRect] = []
            for _ in 0..<4 {
                let place = Notes.place(size, beside: point, in: area, avoiding: taken)
                #expect(area.contains(place) && !taken.contains { $0.intersects(place) } || point.x != 500)
                #expect(area.contains(place))
                taken.append(place)
            }
            #expect(!taken[0].contains(point))
        }
    }

    @Test func notesDoNotCoverWhatTheyExplain() {
        let area = CGRect(x: 0, y: 30, width: 1470, height: 850), size = CGSize(width: 324, height: 100)
        // A figure in the right column, in the left column, across the page, and at the bottom.
        for subject in [CGRect(x: 820, y: 150, width: 420, height: 350), CGRect(x: 60, y: 150, width: 420, height: 350),
                        CGRect(x: 100, y: 100, width: 1300, height: 300), CGRect(x: 100, y: 500, width: 1300, height: 380)] {
            var taken = [CGRect(x: 549, y: 41, width: 372, height: 60)]
            for _ in 0..<3 {
                let place = Notes.place(size, beside: CGPoint(x: subject.midX, y: subject.midY), about: subject, in: area, avoiding: taken)
                #expect(area.contains(place) && !place.intersects(subject) && !taken.contains { $0.intersects(place) })
                taken.append(place)
            }
        }
        // With room on both sides each stands on its own.
        let slide = CGRect(x: 470, y: 230, width: 720, height: 540), narrow = CGSize(width: 180, height: 90)
        let left = Notes.place(narrow, beside: CGPoint(x: 500, y: 300), about: slide, in: area, avoiding: [])
        let right = Notes.place(narrow, beside: CGPoint(x: 1100, y: 300), about: slide, in: area, avoiding: [])
        #expect(left.maxX == slide.minX && right.minX == slide.maxX)
        // Nothing is free beside a whole page, so it is written on it.
        #expect(area.contains(Notes.place(size, beside: CGPoint(x: 700, y: 400), about: area, in: area, avoiding: [])))
    }
}

@MainActor
@Suite struct InputTests {
    @Test func chords() {
        #expect(Input.chord("Command+Shift+T")?.flags == [.maskCommand, .maskShift])
        #expect(Input.chord("return")?.code == 36 && Input.chord("cmd+a") != nil && Input.chord("cmd+=") != nil)
        for bad in ["", "cmd", "cmd+", "foo+a", "cmd+cmd+a", "cmd+ab", "cmd++"] { #expect(Input.chord(bad) == nil) }
    }

    @Test func chunksKeepCharactersWhole() {
        let text = String(repeating: "a👩‍🚀你", count: 40)
        let parts = Input.chunks(text)
        #expect(parts.allSatisfy { $0.count <= 16 && !UTF16.isTrailSurrogate($0[0]) })
        #expect(String(decoding: parts.flatMap { $0 }, as: UTF16.self) == text)
        // The Calculator reads one character per event.
        #expect(Input.chunks("37*48=").count == 6)
    }

    @Test func pixelsMapToTheCenterOfTheirArea() {
        let context = CGContext(data: nil, width: 100, height: 50, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        let shot = Shot(pid: 1, app: "", bundle: "", windows: [], bounds: CGRect(x: -400, y: 20, width: 200, height: 100),
                        image: context.makeImage(), thumbnail: [])
        #expect(shot.point(0, 0) == CGPoint(x: -399, y: 21) && shot.point(99, 49) == CGPoint(x: -201, y: 119))
        #expect(shot.point(100, 0) == nil && shot.point(0, -1) == nil)
    }

    @Test func aVideoInAnotherWindowDoesNotKeepTheFrontAppUnsettled() {
        func shot(front: UInt8, elsewhere: UInt8, frame: CGRect = CGRect(x: 0, y: 0, width: 10, height: 10)) -> Shot {
            Shot(pid: 1, app: "", bundle: "", windows: [], bounds: .zero, image: nil, front: frame, frontThumbnail: [front], thumbnail: [elsewhere])
        }
        let first = shot(front: 0, elsewhere: 0), video = shot(front: 0, elsewhere: 200)
        #expect(first.settled(video) && !first.matches(video) && first.matches(shot(front: 9, elsewhere: 9)))
        #expect(!first.settled(shot(front: 200, elsewhere: 0)) && !first.settled(shot(front: 0, elsewhere: 0, frame: .zero)))
    }

    @MainActor @Test func handsTellTheUserFromTheAgent() throws {
        let hands = Hands()
        var took = 0
        hands.took = { took += 1 }
        func see(_ type: CGEventType, by dx: Int64 = 0, marked: Bool = false) throws {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left))
            event.setIntegerValueField(.mouseEventDeltaX, value: dx)
            if marked { event.setIntegerValueField(.eventSourceUserData, value: Input.mark) }
            hands.saw(try #require(NSEvent(cgEvent: event)))
        }
        try see(.leftMouseDown, marked: true)
        try see(.mouseMoved, by: 500, marked: true)
        #expect(took == 0 && !hands.moving)
        try see(.mouseMoved, by: 5)
        #expect(!hands.moving)
        try see(.mouseMoved, by: 40)
        #expect(hands.moving && took == 0)
        try see(.leftMouseDown)
        #expect(took == 1)
    }

    @Test func timingsHoldNoWordsAndTheFileStaysSmall() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { for file in [file, file.appendingPathExtension("old")] { try? FileManager.default.removeItem(at: file) } }
        Metrics.add(Measure(kind: .step, step: 1, verb: "click", look: 40, act: 60, result: "done"), to: file)
        Metrics.add(Measure(kind: .task, result: "done", total: 700), to: file)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2 && lines[1] == #"{"kind":"task","result":"done","total":700}"#)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        try Data(count: 2_000_001).write(to: file)
        Metrics.add(Measure(kind: .task, result: "done"), to: file)
        #expect(try Data(contentsOf: file).count < 100)
    }

    @Test func enlargesTheSamePartOfASharperPicture() throws {
        func shot(_ width: Int, _ height: Int) -> Shot {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            return Shot(pid: 1, app: "", bundle: "", windows: [], bounds: CGRect(x: 10, y: 40, width: 100, height: 60), image: context.makeImage(), thumbnail: [])
        }
        let small = shot(100, 60), sharp = shot(200, 120)
        let place = try #require(small.rect(Action(verb: "read", x: 20, y: 10, x2: 60, y2: 30)))
        #expect(place == CGRect(x: 30.5, y: 50.5, width: 40, height: 20))
        let part = try #require(sharp.part(place))
        #expect((88...90).contains(part.width) && (44...46).contains(part.height))
        // The model sees the small picture and gets the part from the sharp one.
        var both = small
        both.sharp = sharp.image
        #expect(both.part(place)?.width == part.width && both.point(99, 59) == small.point(99, 59))
        // Cut off at the edge, and nothing without a rectangle.
        let corner = try #require(small.rect(Action(verb: "read", x: 80, y: 40, x2: 99, y2: 59)))
        #expect(sharp.part(corner).map { $0.width <= 42 } == true)
        #expect(small.rect(Action(verb: "read")) == nil)
    }

    @Test func findsFoldersAndDocumentsButNothingThatRuns() throws {
        let files = FileManager.default, root = files.temporaryDirectory.appending(path: UUID().uuidString)
        let desktop = root.appending(path: "Desktop")
        defer { try? files.removeItem(at: root) }
        for folder in ["Information Theory", "Wireless_Lab", "Tool.app/Contents", ".hidden"] {
            try files.createDirectory(at: desktop.appending(path: folder), withIntermediateDirectories: true)
        }
        for file in ["Wireless Lab.pdf", "期末.docx", "课件.pptx", "表.xlsx", "图.png", "笔记.md", "run.command", "run.sh", "a.py", "x.terminal", "y.scpt", "z.workflow", "s.webloc", "p.pkg", "i.dmg"] {
            try Data("x".utf8).write(to: desktop.appending(path: file))
        }
        let items = Desktop.items(desktop: desktop, home: root)
        #expect(Set(items.map(\.lastPathComponent)) == ["Information Theory", "Wireless_Lab", "Wireless Lab.pdf", "期末.docx", "课件.pptx", "表.xlsx", "图.png", "笔记.md", "Desktop"])
        func all(_ name: String, others: [String] = []) -> [String] {
            guard case .items(let found) = Desktop.find(name, in: items, others: { _ in others }) else { return [] }
            return found.map(Desktop.place)
        }
        func found(_ name: String, others: [String] = []) -> String? {
            let found = all(name, others: others)
            return found.count == 1 ? (found[0] as NSString).lastPathComponent : nil
        }
        // Two things with one name are both named, and each can then be told apart. A folder is never a document.
        #expect(Set(all("wireless lab")) == ["桌面/Wireless_Lab", "桌面/Wireless Lab.pdf"])
        #expect(found("桌面/Wireless Lab.pdf") == "Wireless Lab.pdf" && found("桌面/Wireless_Lab") == "Wireless_Lab")
        #expect(found("期末") == "期末.docx" && all("期末文件夹").isEmpty && all("期末 folder").isEmpty)
        #expect(all("无线", others: ["Wireless Lab", "期末"]).count == 3)
        // An app wins over a folder with its name, unless the user says folder.
        #expect(Desktop.find("Safari", in: items, others: { _ in [] }) == Desktop.installed("Safari").map { .app($0) })
        #expect(found("信息论的文件夹", others: ["信息论", "Information Theory"]) == "Information Theory" && found("information theory folder") == "Information Theory")
        #expect(found("information theory") == "Information Theory" && found("期末") == "期末.docx")
        #expect(found("wireless lab folder") == "Wireless_Lab" && found("Wireless Lab.pdf") == "Wireless Lab.pdf")
        #expect(found("信息论") == nil && found("run.command") == nil && found("...") == nil)
    }

    @Test func thePointerIsNotAWindowInTheWay() throws {
        func window(_ layer: Int) throws -> Window {
            try #require(Window([kCGWindowNumber: CGWindowID(2), kCGWindowOwnerPID: pid_t(411), kCGWindowLayer: layer,
                                 kCGWindowBounds: CGRect(x: 1, y: 2, width: 3, height: 4).dictionaryRepresentation]))
        }
        // The level seen on this Mac on 2026-12-26, when it failed clicks.
        #expect(try window(2147483630).isPointer && !window(25).isPointer)
    }

    @Test func showsWhereATextChanged() {
        for (old, new, from, to) in [
            ("移动天线实验报告（草稿）第一段", "移动天线实验报告（终稿）第一段", "动天线实验报告（草稿）第一段", "动天线实验报告（终稿）第一段"),
            ("", "你好", "", "你好"), ("你好", "", "你好", ""), ("已检查", "已检查查", "已检查", "已检查查"), ("aa", "a", "aa", "a"),
        ] {
            let edit = Observation.edit(old, new)
            #expect(edit.0 == from && edit.1 == to, "\(edit)")
        }
    }

    @Test func knowsWhetherTextArrived() {
        for (before, now) in [("", "你好"), ("你好", "你好你好"), ("a", "a 你好 b")] { #expect(Desktop.gained("你好", from: before, to: now), "\(now)") }
        for (before, now) in [("", ""), ("你好", "你好"), ("", "你"), ("", "您好")] { #expect(!Desktop.gained("你好", from: before, to: now), "\(now)") }
        // Apps make quotes, dashes and dots prettier.
        #expect(Desktop.gained(#"it's "so"--ok..."#, from: "", to: "it’s “so”—ok…") && !Desktop.gained("", from: "", to: "x"))
    }

    @Test func replacingTextIsNotOverwritingAFile() {
        let search = ["替换", "全部", "查找下一个"], panel = ["替换", "取消"], said = "把草稿改成终稿"
        func asks(_ name: String, _ role: String, _ names: [String], _ said: String) -> Bool {
            let risks = Policy.risks(name, role: role, beside: names)
            return !risks.isEmpty && !Policy.asked(for: risks, in: said)
        }
        #expect(!asks("替换", "AXCheckBox", search, "") && !asks("替换", "AXButton", search, said) && asks("替换", "AXButton", search, "打开它"))
        #expect(asks("替换", "AXButton", panel, said) && !asks("替换", "AXButton", panel, "存到桌面，覆盖旧的"))
        // An option that gives access is still a question.
        #expect(asks("允许远程登录", "AXCheckBox", [], "打开设置"))
    }

    @Test func knowsWhatSaves() {
        for name in ["存储", "保存", "Save", "存储…", "存储为…", "Save As...", "仍要保存"] { #expect(Policy.saves(name), "\(name)") }
        for name in ["不存储", "Don't Save", "保存的图片", "Saved", ""] { #expect(!Policy.saves(name), "\(name)") }
        for said in ["写完保存", "存到桌面", "save it"] { #expect(Policy.askedToSave(said), "\(said)") }
        for said in ["不保存", "关闭，不要保存", "don't save", "打开备忘录"] { #expect(!Policy.askedToSave(said), "\(said)") }
    }

    @Test func findsTheNamesInARequest() {
        let items = ["基线图表.png", "Information Theory", "MA"].map { URL(fileURLWithPath: "/tmp/x/\($0)") }
        for (said, names) in [("帮我看看基线图表那张图", ["基线图表.png"]), ("open my information theory notes", ["Information Theory"]),
                              ("打开 MA", []), ("声音大一点", [])] {
            #expect(Desktop.mentioned(in: said, among: items) == names, "\(said)")
        }
    }

    @Test func knowsWhetherAWindowShowsTheItem() {
        let paper = URL(fileURLWithPath: "/tmp/x/Paper.pdf"), folder = URL(fileURLWithPath: "/tmp/x/Information Theory", isDirectory: true)
        for title in ["Paper", "Paper.pdf", "Paper.pdf - 已保存", "Paper — Edited"] { #expect(Desktop.shows(title, nil, paper), "\(title)") }
        for title in ["", "Paper 2", "Paper 2.pdf", "My Paper"] { #expect(!Desktop.shows(title, nil, paper), "\(title)") }
        #expect(Desktop.shows("Information Theory", nil, folder) && !Desktop.shows("桌面", nil, folder))
        // An address says more than a title.
        #expect(Desktop.shows("anything", "file:///tmp/x/Paper.pdf", paper) && !Desktop.shows("Paper.pdf", "file:///tmp/y/Paper.pdf", paper))
    }

    @Test func findsAppsByEitherName() {
        #expect(Desktop.installed("TextEdit") != nil && Desktop.installed("textedit.app") == Desktop.installed("TextEdit"))
        #expect(Desktop.folder("信息的文件夹") == "信息" && Desktop.folder("信息论文件夹") == "信息论" && Desktop.folder("Paper Folder") == "Paper")
        #expect(Desktop.folder("信息") == nil && Desktop.folder("文件夹") == nil && Desktop.folder("Notes") == nil)
        #expect(Desktop.installed("No Such App 42") == nil && Desktop.installed("../TextEdit") == nil)
    }
}

/// The real child process with its offline model. No key is read and nothing reaches the network.
@MainActor
@Suite struct PlannerTests {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private let request = PlanRequest(goal: "g", earlier: [], steps: [], app: "a", bundle: "b", window: "w", focus: "", selected: "", controls: [], image: "", width: 0, height: 0, closely: false)

    @Test func reusesTheChildAndRestartsAfterClose() async throws {
        let planner = Planner(root: root, offline: true)
        for _ in 0..<2 { #expect(try await planner.plan(request).action == Action(verb: "done", text: "offline")) }
        planner.close()
        #expect(try await planner.plan(request).note == "offline")
        planner.close()
    }

    @Test func aNewerRequestReplacesAnOlderOne() async throws {
        let planner = Planner(root: root, offline: true)
        _ = try await planner.plan(request)
        let old = Task { try await planner.plan(request) }
        let new = Task { try await planner.plan(request) }
        #expect(try await new.value.note == "offline")
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(try await planner.plan(request).note == "offline")
        planner.close()
    }

    @Test func recoversFromAFailedStart() async throws {
        let files = FileManager.default, folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let planner = Planner(root: folder, offline: true)
        await #expect(throws: Failure("launch")) { try await planner.plan(request) }
        for name in ["src", ".venv"] {
            try files.createSymbolicLink(at: folder.appendingPathComponent(name), withDestinationURL: root.appendingPathComponent(name))
        }
        #expect(try await planner.plan(request).note == "offline")
        planner.close()
    }
}

/// Held out from the planner. Each scenario starts with a new synthetic desktop.
/// These are contract tests with scripted responses, not a model benchmark.
@MainActor @Suite struct VerificationTests {
    enum Scenario { case open, missingWindow, edit, misplaced, save, otherFile, relative, falseDone, refused }

    @Test(arguments: [
        ("打开杉林公约", Scenario.open), ("打开青瓷目录", .open), ("打开四月地图", .open), ("打开向日葵笔记", .open),
        ("打开花名册副本", .missingWindow), ("打开岛屿规划", .missingWindow), ("打开东港草案", .missingWindow), ("打开陶艺清单", .missingWindow),
        ("输入“春分”", .edit), ("在文末写上“潮汐”", .edit), ("请写一句“灯塔”", .edit), ("帮我输入“Café”", .edit),
        ("在文末加一句“甲”", .misplaced), ("在文章最后写上“乙”", .misplaced), ("请在文末输入“丙”", .misplaced), ("在文末写一句“丁”", .misplaced),
        ("请保存当前文档", .save), ("帮我保存一下", .save), ("Save!", .save), ("保存当前文档。", .save),
        ("保存一下！", .otherFile), ("请保存。", .otherFile), ("帮我保存当前文档", .otherFile), ("SAVE", .otherFile),
        ("退回前一站", .relative), ("向后翻一页", .relative), ("撤销刚才那一步", .relative), ("返回父目录", .relative),
        ("导出一份矢量图", .falseDone), ("移走紫色标签", .falseDone), ("插入一张空白页", .falseDone), ("置顶明天的会议", .falseDone),
        ("选中左栏", .refused), ("切换到浅色", .refused), ("展开第三节", .refused), ("收起工具条", .refused)
    ])
    func heldOut(goal: String, scenario: Scenario) async {
        let desk = FakeDesk()
        let file = URL(fileURLWithPath: "/synthetic/notes.txt")
        desk.document = file
        desk.titles = ["notes.txt"]
        var actions: [Action] = []
        var expected = Agent.Phase.unverified
        var posts = 1
        switch scenario {
        case .open, .missingWindow:
            desk.items = [String(goal.dropFirst(2))]
            desk.outcomes = scenario == .open ? [.proven("its window is open")] : [.doubtful("no document")]
            if scenario == .open { expected = .done }
        case .edit, .misplaced:
            let text = String(goal.split(separator: "“")[1].dropLast())
            actions = [Action(verb: "type", text: text)]
            desk.outcomes = [.proven("the field contains it")]
            desk.draft = "start"
            desk.onPerform = { [weak desk] in desk?.draft = scenario == .edit ? "start" + text : text + "start" }
            if scenario == .edit { expected = .done }
        case .save, .otherFile:
            actions = [Action(verb: "press", text: "cmd+s")]
            desk.outcomes = [.written(scenario == .save ? file : URL(fileURLWithPath: "/another/notes.txt"))]
            if scenario == .save { expected = .done }
        case .relative:
            let key = ["退回前一站": "cmd+[", "向后翻一页": "pagedown", "撤销刚才那一步": "cmd+z"][goal] ?? "command+up"
            actions = Array(repeating: Action(verb: "press", text: key), count: 2)
            desk.changed = false
        case .falseDone: posts = 0
        case .refused:
            actions = [Action(verb: "click", x: 2, y: 2)]
            desk.outcomes = [.refused("disabled")]
            expected = .failed
        }
        var calls = 0
        let agent = Agent(desk: desk) { _ in
            calls += 1
            return Plan(note: "", action: actions.isEmpty ? Action(verb: "done", text: "已完成") : actions.removeFirst())
        }
        agent.submit(goal)
        for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.phase == expected)
        #expect(desk.performed.count == posts)
        #expect(calls == (scenario == .open || scenario == .missingWindow ? 0 : scenario == .falseDone ? 1 : 2))
    }

    @Test(arguments: ["天气不错", "帮我总结这一页"])
    func speechUsesOnlyFreshTaskFrames(words: String) async throws {
        let desk = FakeDesk()
        desk.image = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        desk.titles = ["private", "fresh"]
        var calls: [PlanRequest] = []
        let agent = Agent(desk: desk) { request in
            calls.append(request)
            // A spurious keyboard command at the speech gate must never execute.
            return Plan(note: "", action: calls.count == 1 ? Action(verb: "press", text: "return") : Action(verb: "done", text: "answer"))
        }
        agent.hear(.sentence(Ear.Phrase(words)))
        for _ in 0..<100 where agent.busy { try? await Task.sleep(for: .milliseconds(3)) }
        let first = try #require(calls.first)
        #expect(first.image.isEmpty && first.detail.isEmpty && first.window.isEmpty && first.controls.isEmpty)
        #expect(first.earlier.isEmpty && first.selected.isEmpty && desk.performed.isEmpty)
        if words == "天气不错" {
            #expect(calls.count == 1 && agent.phase == .asking)
        } else {
            #expect(calls.count == 2 && calls.last?.window == "fresh" && calls.last?.image.isEmpty == false)
        }
    }

    /// Runs the actions and then "done". The text field gets what is typed.
    private func end(of goal: String, _ actions: [Action], _ outcomes: [Outcome]) async -> Agent {
        let desk = FakeDesk()
        var plans = actions + [Action(verb: "done", text: "ok")]
        desk.outcomes = outcomes
        desk.onPerform = { [weak desk] in if case .proven = desk?.outcomes.first { desk?.draft = "春分" } }
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: plans.removeFirst()) }
        agent.submit(goal)
        for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(plans.isEmpty && desk.outcomes.isEmpty)
        return agent
    }

    @Test func aRefusedStepOnTheWayIsNotAFailedTask() async {
        let click = Action(verb: "click", x: 2, y: 2), type = Action(verb: "type", text: "春分")
        let refused = Outcome.refused("the focus is on a list, not in a text field"), proven = Outcome.proven("the field contains it")
        #expect(await end(of: "把 a.txt 改名为 b.txt", [type, click, type], [refused, .done, proven]).phase == .unverified)
        // What was done counts, not the way there or what was tried after it.
        #expect(await end(of: "输入“春分”", [type, click, type], [refused, .done, proven]).phase == .done)
        #expect(await end(of: "输入“春分”", [type, click], [proven, refused]).phase == .done)
        #expect(await end(of: "选中左栏", [click, type], [refused, refused]).phase == .failed)
    }

    @Test(arguments: [("往下翻三页", "pagedown", 3), ("撤销两次", "cmd+z", 2), ("回到上两级文件夹", "cmd+up", 2),
                      ("翻到最后一页", "pagedown", 5), ("向后翻一页", "pagedown", 1), ("回到上一级，最后告诉我", "cmd+up", 1)])
    func relativeStepsAreDoneAsOftenAsAsked(goal: String, key: String, times: Int) async {
        let desk = FakeDesk()
        var plans = Array(repeating: Action(verb: "press", text: key), count: 5)
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: plans.popLast() ?? Action(verb: "done", text: "ok")) }
        agent.submit(goal)
        for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.phase == .unverified && desk.performed.count == times)
    }

    @Test func aRepetitionIsPointedOutBeforeTheTaskEnds() async {
        let desk = FakeDesk()
        let up = Action(verb: "press", text: "cmd+up")
        var plans = [up, up, Action(verb: "press", text: "a"), Action(verb: "done", text: "ok")]
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: plans.removeFirst()) }
        agent.submit("回到上一级，再按 a")
        for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(plans.isEmpty && desk.performed == ["cmd+up", "a"])
    }

    @Test func aFollowUpMayRepeatARelativeStep() async {
        let desk = FakeDesk()
        let down = Action(verb: "press", text: "pagedown")
        var plans = [down, Action(verb: "ask", text: "够了吗？"), down, Action(verb: "done", text: "ok")]
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: plans.removeFirst()) }
        func settle() async { for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) } }
        agent.submit("向后翻一页")
        await settle()
        agent.submit("再翻一页")
        await settle()
        #expect(plans.isEmpty && desk.performed == ["pagedown", "pagedown"] && agent.phase == .unverified)
    }

    /// A change of text that the user asked for can be undone. Nothing else goes through without a click on "allow".
    @Test(arguments: [("把草稿改成终稿", [Policy.Risk.edit], true), ("打开它", [.edit], false), ("把草稿改成终稿，再发给李四", [.edit, .send], false),
                      ("把旧文件删掉", [.delete], false), ("给李四发消息", [.send], false)])
    func onlyARequestedEditNeedsNoApproval(goal: String, risks: [Policy.Risk], free: Bool) async {
        let desk = FakeDesk()
        (desk.ask, desk.risks) = ("点击", Set(risks))
        var plans = [Action(verb: "click", x: 2, y: 2), Action(verb: "done", text: "ok")]
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: plans.removeFirst()) }
        agent.submit(goal)
        for _ in 0..<200 where agent.phase == .working { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.phase == .unverified ? free && desk.performed == ["click"] : !free && desk.performed.isEmpty)
        agent.stop()
    }

    /// A click without a receipt is never repeated blindly, but a screen that changed shows that it arrived.
    @Test(arguments: [true, false])
    func aClickWithoutAReceiptIsJudgedByTheScreen(changed: Bool) async {
        let desk = FakeDesk()
        desk.changed = changed
        desk.outcomes = [.doubtful("AX did not confirm delivery; do not retry")]
        var plans = [Action(verb: "click", x: 2, y: 2), Action(verb: "press", text: "a"), Action(verb: "done", text: "ok")]
        let agent = Agent(desk: desk) { _ in Plan(note: "", action: plans.removeFirst()) }
        agent.submit("选中左栏")
        for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.phase == .unverified && desk.performed == (changed ? ["click", "a"] : ["click"]))
        #expect(plans.isEmpty == changed && agent.message.contains("无法确认点击") == !changed)
    }

    /// The first reply judges the words alone. The second sees the screen.
    private func hear(_ words: String, _ reply: Action, answering question: String? = nil) async throws -> (agent: Agent, calls: [PlanRequest]) {
        let desk = FakeDesk()
        desk.image = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        var calls: [PlanRequest] = [], replies = [reply, Action(verb: "press", text: "a"), Action(verb: "done", text: "ok")]
        if let question { replies.insert(Action(verb: "ask", text: question), at: 0) }
        let agent = Agent(desk: desk) { calls.append($0); return Plan(note: "", action: replies.removeFirst()) }
        func settle() async { for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) } }
        if question != nil { agent.submit("移动报告"); await settle(); calls = [] }
        agent.hear(.sentence(Ear.Phrase(words)))
        await settle()
        #expect(calls.first?.image.isEmpty == true && calls.first?.window.isEmpty == true)
        return (agent, calls)
    }

    @Test(arguments: ["静音", "声音大一点", "回到上一级", "翻到第 3 页", "进入图片文件夹", "再除以 16 是多少", "第二段写的是什么", "mute", "Next page"])
    func colloquialRequestsAreCarriedOut(words: String) async throws {
        let (agent, calls) = try await hear(words, Action(verb: "read"))
        #expect(agent.phase == .unverified && calls.count == 3 && calls.last?.image.isEmpty == false && calls.last?.goal == words)
    }

    @Test func aSpokenAnswerIsTaken() async throws {
        let (agent, calls) = try await hear("下载", Action(verb: "read"), answering: "哪个文件夹？")
        #expect(agent.phase == .unverified && calls.count == 3 && calls.last?.goal == "移动报告")
    }

    @Test(arguments: [("不用", true), ("不要移动，打开就行", true), ("别看我的屏幕", false), ("Don't look at it", false)])
    func aSpokenAnswerMayRefuseTheLook(words: String, looks: Bool) async throws {
        let (agent, calls) = try await hear(words, Action(verb: "read"), answering: "要一起移动附件吗？")
        #expect(agent.phase == (looks ? .unverified : .asking) && calls.count == (looks ? 3 : 1))
    }

    @Test(arguments: ["帮我看看这是什么", "声音大一点"])
    func aRefusalWhileTheWordsAreJudgedCounts(words: String) async throws {
        let desk = FakeDesk()
        desk.image = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        var calls: [PlanRequest] = []
        weak var speaker: Agent?
        let agent = Agent(desk: desk) {
            calls.append($0)
            if calls.count == 1 { speaker?.hear(.sentence("别看我的屏幕")) }
            return Plan(note: "", action: Action(verb: "read"))
        }
        speaker = agent
        agent.hear(.sentence(Ear.Phrase(words)))
        for _ in 0..<200 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.phase == .asking && calls.allSatisfy(\.image.isEmpty))
    }

    /// Other people's talk, a wrong reply and a refusal of the user never show the screen to the model.
    @Test(arguments: [("晚上吃什么", "none", nil, Agent.Phase.idle), ("天气不错", "done", "ok", .asking), ("天气不错", "press", "return", .asking),
                      ("不要看我的屏幕", "read", nil, .asking), ("别看", "read", nil, .asking), ("Don't look", "read", nil, .asking)])
    func otherWordsNeverShowTheScreen(words: String, verb: String, text: String?, phase: Agent.Phase) async throws {
        let (agent, calls) = try await hear(words, Action(verb: verb, text: text))
        #expect(agent.phase == phase && calls.count == 1)
    }

    @Test func appDeliveryAloneIsNotAnOpenWindow() async {
        let desk = FakeDesk()
        desk.apps = ["Studio"]
        desk.outcomes = [.done]
        let agent = Agent(desk: desk) { _ in throw Failure("unexpected") }
        agent.submit("打开Studio")
        for _ in 0..<100 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.phase == .unverified && desk.performed == ["Studio"])
    }

    @Test(arguments: ["正确", "多写", "切换文件", "只投递"])
    func editAndSaveRequireBoth(change: String) async {
        let desk = FakeDesk()
        let file = URL(fileURLWithPath: "/synthetic/log.txt")
        desk.document = file
        desk.draft = "原文"
        desk.outcomes = [.proven("field changed"), change == "只投递" ? .done : .written(file)]
        desk.onPerform = { [weak desk] in
            desk?.draft = change == "多写" ? "原文结束结束" : "原文结束"
            if change == "切换文件" { desk?.document = URL(fileURLWithPath: "/other/log.txt") }
        }
        var actions = [Action(verb: "type", text: "结束"), Action(verb: "press", text: "cmd+s"), Action(verb: "done", text: "已保存")]
        let agent = Agent(desk: desk) { _ in
            guard !actions.isEmpty else { throw Failure("unexpected") }
            return Plan(note: "", action: actions.removeFirst())
        }
        agent.submit("在文末写上“结束”，然后保存")
        for _ in 0..<100 where agent.busy { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.phase == (change == "正确" ? .done : .unverified))
        #expect(actions.isEmpty && desk.performed == ["结束", "cmd+s"])
    }

    @Test func calculatorRequiresCompleteResult() {
        for field in ["8÷16", "8 ÷ 16 =", "10.5", "一〇点五", "0.52", "0.5+1", "0.5\n8÷16"] {
            #expect(!CalculatorOracle.matches(field, expected: "0.5"))
        }
        for field in ["0.5", "0,5", "= 0.5", "〇点五"] { #expect(CalculatorOracle.matches(field, expected: "0.5")) }
        #expect(!CalculatorOracle.matches("11776", expected: "1776"))
    }

    @Test func uncertainAXIsNeverSuccess() {
        #expect(Accessibility.receipt(.cannotComplete).name == "doubtful")
        #expect(Accessibility.receipt(.failure).name == "refused")
        #expect(Accessibility.receipt(.success) == .done)
    }
}
