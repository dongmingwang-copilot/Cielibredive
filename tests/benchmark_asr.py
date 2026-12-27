"""Local paired TTS test through the same framed pipe as Transcriber.swift."""
import json
import os
from pathlib import Path
import re
import resource
import struct
import subprocess
import sys
import time
import wave

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / ".phase0/asr-local"
CASES = {
    "zh": ["停止", "暂停", "打开备忘录", "选中第二段", "返回上一页", "把标题改成蓝色",
           "不要发送邮件", "请将这张表格按日期排序", "先打开文件夹|再找到上周的工作报告", "请帮我把第三行移到第一行"],
    "en": ["Stop", "Go back", "Open Word", "Save as draft", "Find the next slide",
           "Insert a new column", "Do not delete this file", "Open Microsoft Excel",
           "Select the second paragraph|and change the font to blue", "Search for the project budget"],
    "mix": ["打开 Excel", "打开 PowerPoint", "切换到 Outlook", "在 Word 里加粗标题", "搜索 OneNote 笔记",
            "请解释 API 的意思", "导出 PDF 文件", "把 Excel 表格按日期排序", "找到 DeepSeek 的介绍",
            "用 Safari 搜索 Swift 教程", "请在 PowerPoint 里|插入一个新的幻灯片", "在 Excel 里输入 SUM 函数",
            "请把这份 Word 文档|另存为 PDF", "在 Outlook 保存草稿|不要发送", "打开 GitHub 首页",
            "帮我找到 CPU 和 GPU 的对比图"],
}


def audio(text, index):
    path = WORK / f"paired-{index}.wav"
    if not path.exists():
        subprocess.run(["/usr/bin/say", "-v", "Samantha" if 10 <= index < 20 else "Tingting",
                        "-o", str(path), "--file-format=WAVE", "--data-format=LEI16@16000",
                        text.replace("|", " [[slnc 650]] ")], check=True)
    with wave.open(str(path)) as wav:
        assert (wav.getframerate(), wav.getnchannels(), wav.getsampwidth()) == (16000, 1, 2)
        pcm = np.frombuffer(wav.readframes(wav.getnframes()), dtype="<i2")
    if index % 4 == 3:
        pcm = np.clip(pcm + np.random.default_rng(index).normal(0, 90, len(pcm)), -32768, 32767)
    return pcm.astype("<i2").tobytes()


def tokens(text):
    return re.findall(r"[a-z]+|[0-9]+|[一-鿿]", text.lower())


def errors(a, b):
    row = list(range(len(b) + 1))
    for x in a:
        new = [row[0] + 1]
        for i, y in enumerate(b):
            new.append(min(row[i + 1] + 1, new[-1] + 1, row[i] + (x != y)))
        row = new
    return row[-1]


def score_swift(path, cases):
    lines = [line.split(maxsplit=4) for line in Path(path).read_text().splitlines() if line.startswith("Synthetic ")]
    assert len(lines) == len(cases) and all(int(row[1]) == i for i, row in enumerate(lines))
    times = [float(row[2]) * 1000 for row in lines]
    print("first utterance ms", round(times[0]), "p50/95 ms", np.percentile(times, [50, 95]).round())
    for kind in CASES:
        pairs = [(tokens(ref), tokens(row[-1])) for (group, ref), row in zip(cases, lines) if group == kind]
        print(kind, sum(errors(a, b) for a, b in pairs), "/", sum(len(a) for a, _ in pairs),
              "exact", sum(a == b for a, b in pairs))
        if kind == "mix":
            hits = [x in b for a, b in pairs for x in a if x.isascii()]
            print("entities", sum(hits), "/", len(hits))


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    cases = [(k, t) for k, entries in CASES.items() for t in entries]
    if sys.argv[1] == "--score":
        score_swift(sys.argv[2], cases)
        return
    samples = [audio(t, i) for i, (_, t) in enumerate(cases)]
    if sys.argv[1] == "--fixtures":
        for i, pcm in enumerate(samples):
            (WORK / f"synthetic-{i}.pcm").write_bytes(pcm)
        return
    start = time.monotonic()
    env = dict(PATH="/usr/bin:/bin", HOME=str(WORK), TMPDIR=str(WORK), PYTHONPATH=str(ROOT / "src"),
               CIELIBREDIVE_ASR_TIMING="1", HF_HUB_OFFLINE="1", PYTHONNOUSERSITE="1")
    with subprocess.Popen([sys.executable, "-B", "-m", "cielibredive.transcribe", sys.argv[1]],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        print(json.loads(child.stdout.readline()), "ready ms", round((time.monotonic()-start)*1000))
        rows, times, entities, firsts = [], [], [], []
        for (kind, ref), pcm in zip(cases, samples):
            start = time.monotonic()
            child.stdin.write(struct.pack("<I", len(pcm)) + pcm)
            child.stdin.flush()
            result = json.loads(child.stdout.readline())
            times.append((time.monotonic()-start)*1000)
            firsts.append(result["first_ns"] / 1e6 - start * 1000 if "first_ns" in result else times[-1])
            hyp = result["text"]
            a, b = tokens(ref), tokens(hyp)
            rows.append((kind, errors(a, b), len(a), a == b))
            if kind == "mix":
                entities.extend(x in b for x in a if x.isascii())
            print(kind, ref, hyp, round(times[-1]), result.get("language"), flush=True)
        child.stdin.close()
        assert child.wait(timeout=10) == 0
    for k in CASES:
        items = [r for r in rows if r[0] == k]
        print(k, sum(r[1] for r in items), "/", sum(r[2] for r in items), "exact", sum(r[3] for r in items))
    print("first output ms", np.percentile(firsts, [50, 95]).round())
    print("entities", sum(entities), "/", len(entities), "first ms", round(times[0]),
          "p50/95 ms", np.percentile(times, [50, 95]).round(), "rss MiB",
          round(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss/2**20))


if __name__ == "__main__":
    main()
