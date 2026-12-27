from io import BytesIO
import struct
from types import SimpleNamespace

import pytest

from cielibredive.transcribe import LIMIT, frames, recognize


@pytest.mark.parametrize("data", [b"x", bytes(4), struct.pack("<I", 3) + b"123",
                                  struct.pack("<I", LIMIT + 2), struct.pack("<I", 4) + bytes(2)])
def test_bad_frames(data):
    with pytest.raises(ValueError):
        list(frames(BytesIO(data)))


def test_local_auto():
    frame = struct.pack("<I", 32000) + b"\x00\x20" * 16000
    a, b = frames(BytesIO(frame * 2))
    assert a == b

    def generate(samples, **kwargs):
        assert kwargs["language"] is None and "hotwords" not in kwargs
        assert samples.shape == (16000,) and samples[0] == 0.25
        yield SimpleNamespace(language="Chinese", text=" 打开 Excel ")

    model = (SimpleNamespace(generate=generate), "Qwen3-ASR-0.6B-8bit")
    assert recognize(model, a) == {"language": "zh", "text": "打开 Excel"}
    assert recognize(model, bytes(32000))["text"] == ""
