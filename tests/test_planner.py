"""Cielibredive planner. Everything here is offline."""
import asyncio
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import httpx
import pytest
from websockets.asyncio.client import connect

from cielibredive import planner


def ask(**changes):
    base = dict(id=1, goal="g", steps=[], app="TextEdit", bundle="com.apple.TextEdit", window="w", focus="", selected="", earlier=[], closely=False, controls=['button "Save"'] * 3,
                image="aW1n", detail="", width=800, height=600)
    return base | changes


def client(handler, key="test"):
    return planner.make_client(key, httpx.MockTransport(handler))


def reply(content, finish="stop", **delta):
    """A stream that thinks first and then sends the content in two parts, as DeepSeek does."""
    half = len(content or "") // 2
    parts = [{"choices": [{"delta": {"content": None, "reasoning_content": "hm"}, "finish_reason": None}]}]
    parts += [{"choices": [{"delta": {"content": text}, "finish_reason": None}]} for text in ((content or "")[:half], (content or "")[half:])]
    parts.append({"choices": [{"delta": {"content": "", **delta}, "finish_reason": finish}]})
    parts.append({"choices": [], "usage": {"prompt_tokens": 9, "completion_tokens": 3, "prompt_cache_hit_tokens": 6}})
    lines = [": keep-alive"] + ["data: " + json.dumps(part) for part in parts if finish or part["choices"]] + ["data: [DONE]"]
    return lambda _: httpx.Response(200, text="\n\n".join(lines) + "\n\n")


@pytest.mark.parametrize("line,action", [
    ("click 3", {"verb": "click", "id": 3}),
    ("double 799 599", {"verb": "double", "x": 799, "y": 599}),
    ("right 0 0", {"verb": "right", "x": 0, "y": 0}),
    ("scroll down 2", {"verb": "scroll", "text": "down", "id": 2}),
    ("scroll up 10 20", {"verb": "scroll", "text": "up", "x": 10, "y": 20}),
    ("drag 1 2 3 4", {"verb": "drag", "x": 1, "y": 2, "x2": 3, "y2": 4}),
    ("press Cmd+F", {"verb": "press", "text": "cmd+f"}),
    ("press brightness-down", {"verb": "system", "text": "brightness-down", "times": 1}),
    ("press volume-up 16", {"verb": "system", "text": "volume-up", "times": 16}),
    ('type "你好 \\"x\\""', {"verb": "type", "text": '你好 "x"'}),
    ('done "第一行\\n第二行"', {"verb": "done", "text": "第一行\n第二行"}),
    ("wait", {"verb": "wait"}),
    ("read", {"verb": "read"}),
    ("read 10 20 400 300", {"verb": "read", "x": 10, "y": 20, "x2": 400, "y2": 300}),
    ("read 10 20 30 30", {"verb": "read"}),
    ('remember "投稿截止 3 月"', {"verb": "remember", "text": "投稿截止 3 月"}),
    ('label 640 380 "天线间距 ≥ λ/2，避免耦合"\nlabel 2 "b"', {"verb": "label", "labels": [
        {"text": "天线间距 ≥ λ/2，避免耦合", "x": 640, "y": 380}, {"text": "b", "id": 2}]}),
    ("none", {"verb": "none"}),
])
def test_accepts_grammar(line, action):
    assert planner.parse("note: 正在做\n" + line, 800, 600, 3) == {"note": "正在做", "action": action}
    assert planner.parse(line + "\n", 800, 600, 3) == {"note": "", "action": action}


@pytest.mark.parametrize("output,code", [
    ("click 4", "bounds"), ("click 0", "bounds"), ("click 800 10", "bounds"), ("drag 1 1 1 600", "bounds"),
    ("", "grammar"), ("click", "grammar"), ("click -1 5", "grammar"), ("click 0.5 0.5", "grammar"),
    ("click ١", "grammar"), ("click 1 2 3", "grammar"), ("click 1\nclick 2", "grammar"),
    ("note: a\nclick 1\nclick 2", "grammar"), ("```\nclick 1\n```", "grammar"), ("scroll left 1", "grammar"),
    ("type hello", "grammar"), ('type ""', "grammar"), ('type "a\\nb"', "grammar"), ('type "a" "b"', "grammar"),
    ('open "a\\u0000"', "grammar"), ("press cmd f", "grammar"), ('label 4 "a"', "bounds"), ('label 1 ""', "grammar"), ('label 1 "a"\ndone "b"', "grammar"),
    ('label 1 "a"\n' * 9, "grammar"), ('label 1 bad "a"', "grammar"), (f'label 1 "{"a" * 501}"', "grammar"), ("press volume-up 17", "grammar"), ("press volume-up 0", "grammar"), ("press a 2", "grammar"), ('run "ls"', "grammar"), ('{"verb":"click"}', "grammar"),
])
def test_rejects_everything_else(output, code):
    with pytest.raises(ValueError, match=f"^{code}$"):
        planner.parse(output, 800, 600, 3)


def test_request_contract():
    def handle(request):
        assert str(request.url) == planner.URL and request.headers["authorization"] == "Bearer test"
        body = json.loads(request.content)
        assert body["model"] == "deepseek-flash" and body["thinking"] == {"type": "disabled"}
        system, user = body["messages"]
        assert system["content"] == planner.SYSTEM
        assert '3 button "Save"' in user["content"][0]["text"] and "800x600" in user["content"][0]["text"]
        assert user["content"][1]["image_url"]["url"] == "data:image/jpeg;base64,aW1n"
        return reply("note: 保存\nclick 3")(request)
    result = asyncio.run(planner.plan(client(handle), ask()))
    assert result["action"] == {"verb": "click", "id": 3}
    metrics = result["metrics"]
    assert (metrics["input_tokens"], metrics["output_tokens"], metrics["cached_tokens"]) == (9, 3, 6)


def test_the_app_and_the_prompt_agree_on_heard_words():
    agent = (Path(__file__).parents[1] / "app/Sources/Cielibredive/Agent.swift").read_text()
    for words in ("the newest words were only heard", "heard meanwhile"):
        assert words in agent and words in planner.SYSTEM


def test_the_app_knows_every_system_key_in_the_prompt():
    keys = (Path(__file__).parents[1] / "app/Sources/Cielibredive/Input.swift").read_text()
    for name in ("volume-up", "volume-down", "mute", "brightness-up", "brightness-down", "play-pause"):
        assert f'"{name}": NX_' in keys and name in planner.SYSTEM


def test_the_word_list_is_read_for_every_request(monkeypatch, tmp_path):
    monkeypatch.setattr(planner, "FILES", tmp_path)
    context = lambda: json.loads(planner.messages(ask())[1]["content"][0]["text"].split("\n")[0])
    sent = lambda: context()["words"]
    assert sent() == []
    (tmp_path / "words.txt").write_text("# 常用 App\n备忘录 Notes\n\n  Zotero \n # 私人\n", "utf-8")
    assert sent() == ["备忘录 Notes", "Zotero"]
    (tmp_path / "words.txt").write_bytes(b"\xff\xfe\xff")
    (tmp_path / "memory.txt").write_text("研究可移动天线\n", "utf-8")
    assert sent() == [] and context()["memory"] == ["研究可移动天线"]


def test_what_changes_least_comes_first():
    text = lambda **k: planner.messages(ask(**k))[1]["content"][0]["text"]
    one, two = text(steps=["click 1"], window="a"), text(steps=["click 1", "click 2"], window="b")
    # DeepSeek reuses its work up to the first difference: the lists, the goal and the older steps.
    assert '"click 1"' in os.path.commonprefix([one, two])


def test_only_the_front_app_brings_its_skill():
    system = lambda **k: planner.messages(ask(**k))[0]["content"]
    assert system() == system(bundle="../planner") == planner.SYSTEM
    for bundle, skill in planner.SKILLS.items():
        expected = planner.SYSTEM + "\n\nIn the front app:\n" + skill
        close = planner.CLOSE
        if bundle == "com.microsoft.Powerpoint":
            close += "\n" + planner.office.LANGUAGE
            expected += "\n" + planner.office.LANGUAGE + "\n" + planner.office.guidance("powerpoint", ask(bundle=bundle))
        assert system(bundle=bundle) == expected
        assert system(bundle=bundle, closely=True) == close
        assert 0 < len(skill) < 1500 and all(line.startswith("- ") for line in skill.split("\n"))
    assert {"com.apple.finder", "com.apple.Preview", "com.microsoft.Powerpoint"} <= set(planner.SKILLS)


def test_every_key_in_a_skill_is_one_the_app_can_press():
    source = open(os.path.join(os.path.dirname(__file__), "../app/Sources/Cielibredive/Input.swift")).read()
    for skill in planner.SKILLS.values():
        for name in re.findall(r"(?:cmd|option|shift)\+(\w{2,})", skill):
            assert f'"{name}"' in source


def test_the_enlarged_part_is_the_second_picture():
    content = planner.messages(ask(detail="ZGV0"))[1]["content"]
    assert [c["image_url"]["url"][-4:] for c in content[1:]] == ["aW1n", "ZGV0"]


def test_close_reading_has_its_own_prompt_and_only_labels():
    def run(content):
        def handle(sent):
            body = json.loads(sent.content)
            assert body["messages"][0]["content"] == planner.CLOSE and body["thinking"] == {"type": "enabled"}
            return reply(content)(sent)
        async def go():
            async with client(handle) as c:
                return await planner.plan(c, ask(closely=True))
        return asyncio.run(go())
    assert run('label 1 2 "a"\nlabel 3 4 "b"')["action"]["labels"][1] == {"text": "b", "x": 3, "y": 4}
    assert run('label 3 4 warn "本页 dmin = 1\\n应为 3"')["action"]["labels"] == [{"text": "本页 dmin = 1\n应为 3", "kind": "warn", "x": 3, "y": 4}]
    for other in ("read", "scroll down 1 2", 'done "a"'):
        with pytest.raises(ValueError, match="^grammar$"):
            run(other)


def test_no_picture_without_a_window():
    _, user = planner.messages(ask(image="", width=0, height=0))
    assert [part["type"] for part in user["content"]] == ["text"]
    with pytest.raises(ValueError, match="bounds"):
        planner.parse("click 0 0", 0, 0, 3)


def failing(_):
    raise httpx.ConnectError("secret detail")


@pytest.mark.parametrize("handler,code", [
    (lambda _: httpx.Response(401), "credential"), (lambda _: httpx.Response(402), "balance"),
    (lambda _: httpx.Response(429), "busy"), (lambda _: httpx.Response(302, headers={"location": "https://x.invalid"}), "http"),
    (lambda _: httpx.Response(200, text="secret detail"), "protocol"), (failing, "network"),
    (reply("click 1", finish="length"), "incomplete"), (reply(None), "incomplete"),
    (reply("click 1", tool_calls=[{}]), "incomplete"), (reply("secret detail"), "grammar"),
])
def test_errors_are_codes_only(handler, code):
    sent = []

    class Socket:
        async def send(self, raw):
            sent.append(json.loads(raw))
    asyncio.run(planner.answer(Socket(), client(handler), ask(id=7)))
    assert sent == [{"type": "error", "code": code, "id": 7}]


def test_timeout(monkeypatch):
    monkeypatch.setattr(planner, "TIMEOUT", 0.05)

    async def stall(_):
        await asyncio.sleep(5)
    with pytest.raises(TimeoutError):
        asyncio.run(planner.plan(client(stall), ask()))


@pytest.mark.parametrize("key", ["", "a b", "密钥", "a\nb"])
def test_bad_key_never_builds_a_client(key):
    with pytest.raises(ValueError, match="credential"):
        client(reply("wait"), key)


def test_closing_or_replacing_cancels_the_request():
    async def check():
        entered, cancelled = asyncio.Queue(), asyncio.Queue()

        async def stall(request):
            await entered.put(1)
            try:
                await asyncio.sleep(5)
            except asyncio.CancelledError:
                await cancelled.put(1)
                raise
        inbox = asyncio.Queue()

        class Socket:
            async def recv(self):
                return json.dumps({"nonce": "n"})

            async def send(self, raw):
                assert json.loads(raw)["type"] == "ready"

            def __aiter__(self):
                return self

            async def __anext__(self):
                if (item := await inbox.get()) is None:
                    raise StopAsyncIteration
                return json.dumps(item)
        running = asyncio.create_task(planner.session(Socket(), "n", client(stall)))
        for step in (ask(id=1), ask(id=2), None):
            await inbox.put(step)
            if step:
                await entered.get()
        await running
        await asyncio.wait_for(asyncio.gather(cancelled.get(), cancelled.get()), 1)
    asyncio.run(check())


@pytest.mark.parametrize("nonce_ok", [True, False])
def test_real_process_offline(nonce_ok, tmp_path):
    source = os.path.dirname(os.path.dirname(planner.__file__))
    env = {"PATH": "/usr/bin:/bin", "PYTHONPATH": source, "HTTPS_PROXY": "http://x.invalid"}
    child = subprocess.Popen([sys.executable, "-B", "-m", "cielibredive.planner", "--mock"],
                             env=env, cwd=tmp_path, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    hello = json.loads(child.stdout.readline())

    async def talk():
        async with connect(f"ws://127.0.0.1:{hello['port']}", compression=None, proxy=None) as ws:
            await ws.send(json.dumps({"nonce": hello["nonce"] if nonce_ok else "wrong"}))
            if not nonce_ok:
                await ws.wait_closed()
                return
            assert json.loads(await ws.recv())["protocol"] == planner.PROTOCOL
            cases = [ask(), ask(), *(ask(bundle="com.microsoft." + name, app=name, goal="查找 API",
                                         controls=['menuitem "Find"']) for name in
                                    ("Word", "Excel", "Powerpoint", "Outlook", "onenote.mac"))]
            for i, case in enumerate(cases, 1):
                await ws.send(json.dumps(case | {"id": i}))
                got = json.loads(await ws.recv())
                assert got["id"] == i and got["action"] == {"verb": "done", "text": "offline"}
    asyncio.run(talk())
    assert child.wait(5) == 0 and child.stderr.read() == b"" and not list(tmp_path.iterdir())


def test_missing_key_exits_without_listening():
    source = os.path.dirname(os.path.dirname(planner.__file__))
    done = subprocess.run([sys.executable, "-B", "-m", "cielibredive.planner"], capture_output=True, timeout=10,
                          env={"PATH": "/usr/bin:/bin", "PYTHONPATH": source, "OPENAI_API_KEY": "unused"})
    assert done.returncode != 0 and done.stdout == b""


def test_an_older_request_that_arrives_late_does_not_replace_the_newer_one():
    async def go():
        incoming, sent = asyncio.Queue(), []

        class Socket:
            async def recv(self):
                return json.dumps({"nonce": "n"})

            async def send(self, text):
                sent.append(json.loads(text))

            def __aiter__(self):
                return self

            async def __anext__(self):
                return await incoming.get()

        async with client(reply('done "a"')) as c:
            running = asyncio.create_task(planner.session(Socket(), "n", c))
            for number in (2, 1):
                incoming.put_nowait(json.dumps(ask() | {"id": number}))
            await asyncio.sleep(0.1)
            running.cancel()
        assert [r["id"] for r in sent if r["type"] == "plan"] == [2]

    asyncio.run(go())


def test_timings_are_summed_up():
    from cielibredive import stats
    usage = {"first_ms": 300, "model_ms": 400, "input_tokens": 100, "output_tokens": 9, "cached_tokens": 50}
    text = stats.summary([json.dumps(r) for r in (
        {"kind": "request", "early": True, "think": 90, "result": "cancelled"},
        {"kind": "request", "early": True, "think": 500, "usage": usage, "result": "done"},
        {"kind": "step", "step": 1, "verb": "click", "early": True, "act": 60, "result": "done"},
        {"kind": "step", "step": 2, "early": False, "look": 60, "changed": True, "result": ""},
        {"kind": "task", "result": "done", "first": 700, "total": 900})])
    assert "see a result     n=1     P50=60" in text and "first token      n=1     P50=300" in text and "P50=900" in text
    assert "'cancelled': 1, 'done': 1}, 2 of them before the end of a sentence, 1 of those used" in text
    assert "from cache 50%" in text and "unknown for 1 requests" in text and stats.summary([]).startswith("milliseconds")


def test_an_explanation_may_begin_its_cards_with_any_word():
    # The form of a real reply of 2026-12-26 that was thrown away as a whole.
    reply = '结论 530 137 good "先升后回落\\n8根：23.1"\n16天线柱 1069 470 warn "回落"\n490 786 "例"\nlabel 3 "x"'
    labels = planner.parse(reply, 1470, 956, 5, closely=True)["action"]["labels"]
    assert labels == [{"text": "先升后回落\n8根：23.1", "kind": "good", "x": 530, "y": 137},
                      {"text": "回落", "kind": "warn", "x": 1069, "y": 470}, {"text": "例", "x": 490, "y": 786}, {"text": "x", "id": 3}]
    for bad in ('结论 530 137', '结论 9999 1 "x"', 'two words 1 2 "x"', 'click 1', '结论 1 2 "x"\nclick 1'):
        with pytest.raises(ValueError):
            planner.parse(bad, 1470, 956, 5, closely=True)
    with pytest.raises(ValueError, match="grammar"):
        planner.parse('结论 530 137 "x"', 1470, 956, 5)


def test_speech_preflight_has_no_screen_or_personal_files(monkeypatch):
    monkeypatch.setattr(planner, "lines_of", lambda _: pytest.fail("unexpected personal file read"))
    request = ask(goal="你好", earlier=["private"], selected="private", image="private", detail="private",
                  steps=["click private", "the newest words were only heard"])
    messages = planner.messages(request)
    assert "private" not in json.dumps(messages)
    assert [p["type"] for p in messages[1]["content"]] == ["text"]
    # The app compares the whole action.
    assert planner.parse("read", 0, 0, 0)["action"] == {"verb": "read"}
    assert planner.parse("none", 0, 0, 0)["action"] == {"verb": "none"}
    agent = (Path(__file__).parents[1] / "app/Sources/Cielibredive/Agent.swift").read_text()
    assert "\nread\nnone\n" in messages[0]["content"] and 'isRequest = Action(verb: "read")' in agent
