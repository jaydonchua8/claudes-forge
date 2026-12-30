"""Turns text into speech for Claude's Forge, on this Mac.
Reads JSON lines {"id", "text", "out", "speed"} and answers {"id", "ok"} once the wav is written.
Quits by itself after 15 idle minutes, to give the memory back."""
import json, os, sys, threading, time, wave
from pathlib import Path
import numpy as np
import onnxruntime as ort
from kokoro_onnx.tokenizer import Tokenizer

here = Path(__file__).parent
tok = Tokenizer()
sess = ort.InferenceSession(str(here / "model.onnx"), providers=["CPUExecutionProvider"])


def load():
    """voice.txt names the voice, or a blend such as "bm_george 0.6 bm_lewis 0.4". Default: bm_george."""
    f = here / "voice.txt"
    w = f.read_text().split() if f.exists() else ["bm_george"]
    pairs = list(zip(w[::2], map(float, w[1::2]))) if len(w) > 1 else [(w[0], 1.0)]
    return sum(k * np.fromfile(here / f"{v}.bin", dtype=np.float32).reshape(-1, 1, 256) for v, k in pairs)


style = load()
last = time.time()


def speak(text, out, speed=1.0):
    ids = tok.tokenize(tok.phonemize(text, "en-gb")[:505])
    audio = sess.run(None, {"input_ids": np.array([[0, *ids, 0]], dtype=np.int64),
                            "style": style[len(ids)], "speed": np.array([speed], dtype=np.float32)})[0].squeeze()
    # Kokoro pads each sentence with silence, which makes it sound slow. Keep a short breath.
    loud = np.flatnonzero(np.abs(audio) > 0.01)
    if len(loud):
        audio = audio[max(0, loud[0] - 960):loud[-1] + 3600]
    pcm = (np.clip(audio, -1, 1) * 32767).astype("<i2")
    with wave.open(out, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000)
        w.writeframes(pcm.tobytes())
    return len(pcm) / 24000


def idle():
    while time.time() - last < 900:
        time.sleep(30)
    os._exit(0)


if len(sys.argv) > 2 and sys.argv[1] == "--test":
    if len(sys.argv) > 4: speed = float(sys.argv[4])
    else: speed = 1.0
    t = time.time()
    n = speak(sys.argv[3] if len(sys.argv) > 3 else "Good evening, sir. All systems are online.", sys.argv[2], speed)
    print(f"{n:.1f}s of speech in {time.time() - t:.1f}s")
    sys.exit()

threading.Thread(target=idle, daemon=True).start()
for line in sys.stdin:
    last = time.time()
    try:
        r = json.loads(line)
        speak(r["text"], r["out"], r.get("speed", 1.0))
        ok = True
    except Exception as e:
        print(type(e).__name__, file=sys.stderr)
        ok = False
    print(json.dumps({"id": r.get("id") if isinstance(r, dict) else None, "ok": ok}), flush=True)
    last = time.time()
