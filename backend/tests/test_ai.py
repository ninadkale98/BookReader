"""/transcribe and /chat with a fake Supabase and the REAL DeepSeek API (costs ~$0.001).
  .venv/bin/python tests/test_ai.py  (needs /tmp/asrtest/*.wav, made with `say`)"""
import json, os, sys
os.environ.update(SUPABASE_URL="http://fake", SUPABASE_SECRET_KEY="fake", WORKER_IN_PROCESS="0")
sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))
from fastapi.testclient import TestClient  # noqa: E402
import app.main as m, app.auth as a, app.ai as ai  # noqa: E402
from tests.fakes import DB  # noqa: E402

db = DB(); m.supa = a.supa = ai.supa = lambda: db
async def _up(b, p, data, ct): db.files[f"{b}/{p}"] = data
db.upload = _up
db.tables["books"].append({"id": "b1", "user_id": "user-a", "title": "Pride and Prejudice", "author": "Jane Austen"})
db.tables["scenes"].append({"book_id": "b1", "n": "3", "kind": "para", "caption": None, "text":
    "However little known the feelings or views of such a man may be on his first entering a neighbourhood, this "
    "truth is so well fixed in the minds of the surrounding families, that he is considered the rightful property "
    "of some one or other of their daughters."})
c = TestClient(m.app); A = {"Authorization": "Bearer user-a"}
def ok(cond, what): print(("PASS " if cond else "FAIL ") + what); assert cond

r = c.post("/transcribe", headers=A, files={"file": ("q.wav", open("/tmp/asrtest/hi.wav", "rb").read(), "audio/wav")})
ok(r.status_code == 200 and "पैराग्राफ" in r.json()["text"], f"transcribe Hindi: {r.json()}")
ok(c.post("/transcribe", headers=A, files={"file": ("q.m4a", b"\x00\x00\x00 ftypM4A ", "audio/m4a")}).status_code == 415, "m4a rejected (record WAV)")

for q in ("What does rightful property mean here?", "इस पैराग्राफ में rightful property का मतलब क्या है?", "Who wrote Hamlet?"):
    r = c.post("/chat", headers=A, json={"message": q, "book_id": "b1", "scene_n": 3})
    events = [json.loads(l[6:]) for l in r.text.splitlines() if l.startswith("data: ")]
    done = events[-1]
    ok(r.status_code == 200 and done["type"] == "done" and len(events) > 2, f"chat streamed {len(events)-1} pieces, ${done.get('cost_usd')}")
    print("   Q:", q, "\n   A:", done.get("text"))
ok(c.post("/chat", headers=A, json={"message": "hi", "book_id": "other", "scene_n": 1}).status_code == 404, "other user's book → 404")
ok(len(db.tables["chat_messages"]) == 6, "chat saved (3 questions + 3 answers)")
print("usage:", [(u["kind"], u["cost_usd"]) for u in db.tables["usage_events"]])
print("AI TEST PASSED")


def test_images():
    r = c.post("/images", headers=A, json={"prompt": "the meaning of the word 'gossip': two village women whispering over a fence", "book_id": "b1"})
    ok(r.status_code == 200 and r.json()["path"].startswith("user-a/chat/") and r.json()["bytes"] > 10000, f"image generated: {r.json()}")
    ok(c.post("/images", headers=A, json={"prompt": "x y z", "model": "dall-e"}).status_code == 400, "unknown model rejected")
    print("IMAGES TEST PASSED")


test_images()
