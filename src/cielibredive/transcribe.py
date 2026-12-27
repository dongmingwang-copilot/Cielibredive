"""Offline final-pass ASR. Input is framed mono 16 kHz s16le, output one JSON line."""
import json
import os
from pathlib import Path
import struct
import sys
import time

RATE = 16000
LIMIT = 28 * RATE * 2
LOCAL = Path(__file__).resolve().parents[2] / ".phase0/asr-local"
MLX = {"Qwen3-ASR-0.6B-8bit", "Qwen3-ASR-1.7B-8bit"}


def load(folder: str):
    path = Path(folder).resolve(strict=True)
    if path.name in MLX and path.parent == LOCAL:
        os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HOME=str(LOCAL / "hf"),
                          XDG_CACHE_HOME=str(LOCAL / "cache"), HF_HUB_DISABLE_TELEMETRY="1")
        sys.path.insert(0, str(LOCAL / "lib"))
        from mlx_audio.stt import load as load_stt
        return load_stt(str(path)), path.name
    import sherpa_onnx
    return sherpa_onnx.OfflineRecognizer.from_sense_voice(
        model=str(path / "model.int8.onnx"), tokens=str(path / "tokens.txt"),
        num_threads=4, use_itn=True, language="auto"), "sense"


def recognize(backend, pcm: bytes) -> dict:
    import numpy as np
    model, name = backend
    samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768
    if name == "sense":
        stream = model.create_stream()
        stream.accept_waveform(RATE, samples)
        model.decode_stream(stream)
        return {"text": stream.result.text.strip(), "language": stream.result.lang.strip("<|>")}
    if not np.any(samples):
        return {"text": "", "language": ""}
    options = {"language": None, "max_tokens": min(384, 32 + len(samples) // 1000)}
    # MLX streams decoded text for a *completed* utterance. Only the final line leaves this process.
    parts, language, first = [], "", None
    for part in model.generate(samples, stream=True, **options):
        if part.language:
            language = part.language.casefold()
        if part.text:
            if first is None:
                first = time.monotonic_ns()
            parts.append(part.text)
    text = "".join(parts).strip()
    code = {"chinese": "zh", "english": "en", "cantonese": "yue"}.get(language, language)
    result = {"text": text, "language": code or "auto"}
    if first and os.environ.get("CIELIBREDIVE_ASR_TIMING") == "1":
        result["first_ns"] = first
    return result


def frames(pipe):
    while header := pipe.read(4):
        if len(header) != 4:
            raise ValueError("short header")
        size = struct.unpack("<I", header)[0]
        if not 0 < size <= LIMIT or size % 2:
            raise ValueError("invalid frame")
        pcm = pipe.read(size)
        if len(pcm) != size:
            raise ValueError("short frame")
        yield pcm


def main() -> None:
    backend = load(sys.argv[1])
    if backend[1] == "sense":
        recognize(backend, bytes(RATE))
    print(json.dumps({"ready": True, "backend": backend[1]}), flush=True)
    for pcm in frames(sys.stdin.buffer):
        print(json.dumps(recognize(backend, pcm), ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
