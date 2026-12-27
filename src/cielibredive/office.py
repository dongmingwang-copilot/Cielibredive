"""Mac desktop commands. A missing chord means discover locally, never infer a key."""
import re

# Microsoft Support, Mac tabs. Chords describe defaults for US layouts.
ROOT = "https://support.microsoft.com/en-us/accessibility/"
SOURCES = {
    "word": ROOT + "word/keyboard-shortcuts-in-word",
    "excel": ROOT + "excel/keyboard-shortcuts-in-excel",
    "powerpoint": ROOT + "powerpoint/use-keyboard-shortcuts-to-create-powerpoint-presentations",
    "outlook": ROOT + "outlook/mac/keyboard-shortcuts-in-outlook-for-mac",
    "onenote": ROOT + "onenote/keyboard-shortcuts-in-onenote",
}

SKILLS = {
    "word": "Check paragraph vs selection. Inspect styles, table context and tracked changes.",
    "excel": "Verify sheet, range and cell vs formula edit mode. Preserve references and locale separators. "
             "cmd+t is ambiguous (table vs reference), use visible controls.",
    "powerpoint": "Check thumbnail vs object vs text focus. Verify slide count and layout after insertion.",
    "outlook": "Distinguish folder search from message find. Draft only. Never send, schedule or invite.",
    "onenote": "Check notebook, section and page. Distinguish title from body and page from notebook search.",
}
LANGUAGE = """Explain in the language of the user's question (Chinese or English), independent of UI language.
Keep edits in the source language unless explicitly asked to translate or use a specific output language.
For mixed speech preserve names, technical terms, formulas, code and exact targets. If recognizers disagree
on intended action, text or target, ask before acting. In explanation-only mode flag ambiguity in a label."""

# First alias is also the stable display name. Additional aliases are retrieval hints.
TEXT = {"bold|加粗|粗体": "cmd+b", "italic|斜体": "cmd+i", "underline|下划线": "cmd+u"}
SAVE = {"save as|另存为": "cmd+shift+s", "save|保存": "cmd+s"}
ALIGN = {"center|居中": "cmd+e", "justify|两端对齐": "cmd+j",
         "align left|左对齐": "cmd+l", "align right|右对齐": "cmd+r"}
LINK = {"hyperlink|链接": "cmd+k"}
COMMON = {"find|查找|寻找|找到|定位": "cmd+f", "search|搜索|tell me|告诉我": None, "home|开始": None,
          "insert|插入": None, "view|视图": None, "file|文件": None, "edit|编辑": None,
          "copy|复制": "cmd+c", "paste|粘贴": "cmd+v", "undo|撤销": "cmd+z",
          "cut|剪切": "cmd+x", "redo|重做": None}
INSERT = {"table|表格": None, "pictures|图片": None, "shapes|形状|图形": None,
          "chart|图表": None, "equation|公式": None, "review|审阅": None}
COMMANDS = {
    "word": COMMON | INSERT | TEXT | ALIGN | SAVE | {
        "replace|替换": "ctrl+h", "page break|分页符": "cmd+return",
        "column break|分栏符": "cmd+shift+return", "comment|批注": "cmd+opt+a",
        "double underline|双下划线": "cmd+shift+d", "styles|样式": None,
        "track changes|修订": None, "layout|布局": None, "references|引用": None,
        **{f"heading {i}|标题 {i}|标题{i}": f"cmd+opt+{i}" for i in range(1, 4)},
    },
    "excel": COMMON | INSERT | TEXT | LINK | SAVE | {
        "format cells|设置单元格格式|单元格格式": "cmd+1", "fill down|向下填充": "cmd+d",
        "fill right|向右填充": "cmd+r", "autosum|求和|sum": "cmd+shift+t",
        "formula builder|公式生成器|公式": None, "new sheet|新建工作表|插入工作表": None,
        "sheet|工作表": None, "sort|排序": None, "filter|筛选": None, "pivotTable|数据透视表": None,
        "freeze panes|冻结窗格": None, "conditional formatting|条件格式": None, "data|数据": None,
    },
    "powerpoint": COMMON | INSERT | TEXT | ALIGN | LINK | SAVE | {
        "new slide|新增幻灯片|新建幻灯片|插入幻灯片|add slide": "cmd+shift+n",
        "duplicate slide|复制幻灯片": "cmd+shift+d", "duplicate object|复制对象": "ctrl+d",
        "group|组合": "cmd+opt+g", "ungroup|取消组合": "cmd+opt+shift+g",
        "regroup|重新组合": "cmd+opt+j", "background|背景": "cmd+shift+2",
        "replace|替换": "cmd+shift+h", "layout|版式": None, "transitions|切换": None,
        "animations|动画": None, "design|设计": None, "slide show|放映": None,
    },
    "outlook": COMMON | TEXT | LINK | {
        "mail|邮件": "cmd+1", "calendar|日历": "cmd+2", "search folder|搜索当前文件夹": "opt+cmd+f",
        "advanced search|高级搜索": "shift+cmd+f", "save draft|保存草稿": "cmd+s",
        "new email|新建邮件": None, "attach|附件": None,
    },
    "onenote": COMMON | {
        "new page|新建页面": "cmd+n", "page title|页面标题": "cmd+shift+t",
        "all notebooks|所有笔记本": "cmd+opt+f", "page list|页面列表": "cmd+ctrl+g",
        "section list|分区列表": "ctrl+shift+g", "table row below|下方插入行": "cmd+return",
        "column right|右侧插入列": "cmd+ctrl+r", "column left|左侧插入列": "cmd+ctrl+l",
        "tags|标记": None, "section|分区": None,
    },
}

CONTROL = re.compile(r'^(?:menubaritem|menuitem|button|menubutton|popupbutton|checkbox|radiobutton|tab) "([^"]+)"(.*)$')
NAV = {"escape", "tab", "shift+tab", "up", "down", "left", "right", "pageup", "pagedown"}


def app_id(bundle):
    if bundle.casefold() == "com.microsoft.onenote.mac":
        return "onenote"
    name = bundle.casefold().removeprefix("com.microsoft.")
    return name if bundle.casefold().startswith("com.microsoft.") and name in COMMANDS else None


def retrieve(app, request):
    goal = next((step.partition(": ")[2] for step in reversed(request["steps"])
                 if step.startswith(("the user added: ", "the user answered: ", "heard meanwhile: "))), request["goal"]).casefold()
    goal = goal[:2048]
    visible = {}
    for index, line in enumerate(request["controls"], 1):
        if match := CONTROL.fullmatch(line):
            title = match[1].casefold().rstrip(".… ")
            visible.setdefault(title, []).append((index, "disabled" in match[2]))
    matches = []
    spans = []
    for names, key in COMMANDS[app].items():
        aliases = names.casefold().split("|")
        hits = [m.span() for a in aliases for m in re.finditer(
            r"(?<![a-z])" + re.escape(a) + r"(?![a-z])" if a.isascii() else re.escape(a), goal)]
        score = max((end - start for start, end in hits), default=0)
        if score:
            ids = [pair for a in aliases for pair in visible.get(a, ())]
            spans.extend(hits)
            matches.append((score, aliases[0], ids, key, hits))
    # e.g. 取消组合 must not also offer 组合, nor Save As offer Save.
    ranked = [row[:4] for row in matches if any(
        not any(left <= start and end <= right and right-left > end-start for left, right in spans)
        for start, end in row[4])]
    return sorted(ranked, reverse=True)[:6]


def guidance(app, request):
    lines = [SKILLS[app], "Mac only. Prefer visible enabled AX menu/ribbon IDs. Verify focus, state and result. "
             "For version/localized commands inspect tabs or command search. Never infer Windows keys. "
             "Only use listed Mac defaults when no matching control and context/layout are certain. "
             "Unknown or disabled: inspect or ask. Never send, publish, run scripts or macros."]
    for _, name, ids, key in retrieve(app, request):
        route = ", ".join(f"#{i}" + (" disabled" if disabled else "") for i, disabled in ids[:4])
        lines.append(f"{name}: {route or key or 'discover locally'}")
    return "\n".join(lines)


def validate(app, request, action):
    if action["verb"] == "press":
        allowed = {key for _, _, ids, key in retrieve(app, request) if key and not ids}
        if app == "powerpoint" and re.match(r'^AX(?:TextField|ComboBox) "(?:search|find|搜索|查找)', request["focus"], re.I):
            allowed.add("return")
        if action["text"] not in NAV | allowed:
            raise ValueError("grammar")
    if action["verb"] in {"click", "double", "right"} and "id" in action:
        line = request["controls"][action["id"] - 1]
        if re.search(r'" .*\bdisabled\b', line):
            raise ValueError("grammar")
