"""Synthetic Swift wire requests through the real planner and a mock SSE response."""
import asyncio
import json

import httpx
import pytest

from cielibredive import office, planner


def observation(app, goal, controls=()):
    return dict(earlier=[], goal=goal, steps=[], app=app, bundle="com.microsoft." + app,
                window="Sample", focus="", selected="", controls=controls, image="", detail="",
                closely=False, width=800, height=600)


@pytest.fixture(autouse=True)
def isolated(monkeypatch, tmp_path):
    monkeypatch.setattr(planner, "FILES", tmp_path)


def run(request, output):
    def respond(http):
        body = json.loads(http.content)
        assert body["model"] == "deepseek-flash"
        assert office.LANGUAGE in body["messages"][0]["content"]
        choice = {"delta": {"content": output}, "finish_reason": "stop"}
        return httpx.Response(200, text="data: " + json.dumps({"choices": [choice]}) + "\n")

    async def send():
        async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as client:
            return (await planner.plan(client, request))["action"]
    return asyncio.run(send())


@pytest.mark.parametrize("app,goal,key", [
    ("Word", "把 API 设成标题1", "cmd+opt+1"),
    ("Word", "Insert a page break", "cmd+return"),
    ("Excel", "对 B2:B6 自动求和", "cmd+shift+t"),
    ("Excel", "Fill down in column C", "cmd+d"),
    ("Powerpoint", "新增幻灯片", "cmd+shift+n"),
    ("PowerPoint", "Ungroup selected shapes", "cmd+opt+shift+g"),
    ("Outlook", "查看日历", "cmd+2"),
    ("onenote.mac", "New page", "cmd+n"),
    ("onenote", "Search all notebooks", "cmd+opt+f"),
])
def test_commands(app, goal, key):
    request = observation(app, goal)
    assert key in planner.messages(request)[0]["content"]
    assert run(request, "press " + key)["text"] == key


@pytest.mark.parametrize("app,goal,key", [
    ("PowerPoint", "New slide", "ctrl+m"), ("Excel", "table", "cmd+t"),
    ("Word", "Bold", "ctrl+b"), ("Outlook", "send", "cmd+return"),
    ("Word", "Save as", "cmd+s"), ("PowerPoint", "取消组合", "cmd+opt+g"),
])
def test_block(app, goal, key):
    with pytest.raises(ValueError, match="grammar"):
        run(observation(app, goal), "press " + key)


@pytest.mark.parametrize("state", ["", " disabled"])
def test_ax(state):
    request = observation("Excel", "Bold", ['button "加粗"' + state])
    assert "bold: #1" + state in planner.messages(request)[0]["content"]
    with pytest.raises(ValueError):
        run(request, "press cmd+b")
    if state:
        with pytest.raises(ValueError):
            run(request, "click 1")
    else:
        assert run(request, "click 1")["id"] == 1


def test_languages():
    request = observation("Word", "请润色 Swift API 文案")
    request["selected"] = "Our API returns x."
    assert run(request, 'type "Our API returns x."')["text"] == request["selected"]
    request.update(goal="解释这段代码", closely=True)
    assert office.LANGUAGE in planner.messages(request)[0]["content"]
    assert set(office.COMMANDS) == set(office.SKILLS) == set(office.SOURCES)


def test_search_focus_and_followup():
    request = observation("Powerpoint", "找到 API")
    assert run(request, "press cmd+f")["verb"] == "press"
    with pytest.raises(ValueError):
        run(request, "press return")
    request.update(focus='AXTextField "Search in Presentation"')
    assert run(request, "press return")["verb"] == "press"
    request.update(steps=["the user added: 新建幻灯片"], focus="")
    assert run(request, "press cmd+shift+n")["verb"] == "press"
    with pytest.raises(ValueError):
        run(request, "press cmd+f")


def test_ambiguous_speech_and_scope():
    request = observation("Excel", "Fill down B2")
    request.update(steps=["second recognizer: Fill down D2"])
    assert run(request, 'ask "B2 or D2?"')["verb"] == "ask"
    assert not office.app_id("com.microsoft.Excel.other")
    assert len(office.retrieve("excel", observation("Excel", " ".join(office.COMMANDS["excel"])))) <= 6


def test_inventory_and_revision():
    assert sum(map(len, office.COMMANDS.values())) == 162
    assert sum(bool(k) for app in office.COMMANDS.values() for k in app.values()) == 87
    request = observation("Word", "加粗")
    request["steps"] = ["heard meanwhile: 改成斜体"]
    assert run(request, "press cmd+i")["text"] == "cmd+i"
    with pytest.raises(ValueError):
        run(request, "press cmd+b")
