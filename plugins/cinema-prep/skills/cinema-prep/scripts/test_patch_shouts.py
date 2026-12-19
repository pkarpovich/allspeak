# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy>=2.0", "soundfile>=0.12", "pytest>=8"]
# ///
import json
import subprocess
import sys
from pathlib import Path

import numpy as np
import soundfile as sf

SR = 8000
SCRIPT = Path(__file__).with_name("patch_shouts.py")


def tone(peak_db: float, seconds: float = 1.0) -> np.ndarray:
    t = np.arange(int(SR * seconds)) / SR
    return (10 ** (peak_db / 20) * np.sin(2 * np.pi * 220 * t)).astype("float32")


def ts(sec: float) -> str:
    return f"00:{int(sec) // 60:02d}:{int(sec) % 60:02d},000"


def detect(tmp_path: Path, cues: list[tuple[float, float]]) -> list[str]:
    """cues: list of (source_peak_db, stem_peak_db); each cue is 1 s, every 3 s."""
    src = np.zeros(SR * 3 * len(cues), dtype="float32")
    stem = src.copy()
    blocks = []
    for i, (s_db, t_db) in enumerate(cues):
        a = 3 * i + 1
        src[a * SR : (a + 1) * SR] = tone(s_db)
        stem[a * SR : (a + 1) * SR] = tone(t_db)
        blocks.append(f"{i + 1}\n{ts(a)} --> {ts(a + 1)}\nреплика {i}\n")
    sf.write(tmp_path / "src.wav", src, SR)
    sf.write(tmp_path / "stem.wav", stem, SR)
    (tmp_path / "draft.srt").write_text("\n".join(blocks))
    out = tmp_path / "windows.json"
    subprocess.run(
        [
            sys.executable,
            SCRIPT,
            "detect",
            tmp_path / "stem.wav",
            tmp_path / "draft.srt",
            "--out",
            out,
            "--source",
            tmp_path / "src.wav",
        ],
        check=True,
        capture_output=True,
    )
    return [w["text"] for w in json.loads(out.read_text())]


def test_flags_line_killed_at_dialogue_level(tmp_path: Path) -> None:
    cues = [(-20.0, -20.0)] * 10 + [(-20.0, -100.0)]
    assert detect(tmp_path, cues) == ["реплика 10"]


def test_skips_quiet_source_and_small_drop(tmp_path: Path) -> None:
    cues = [(-20.0, -20.0)] * 10 + [(-40.0, -100.0), (-20.0, -32.0)]
    assert detect(tmp_path, cues) == []
