"""Worker test with an in-memory fake of the Supabase client (no network except DeepSeek).

  .venv/bin/python tests/test_worker.py PDF [PAGES]
"""
import asyncio, os, sys, uuid
os.environ.setdefault("SUPABASE_URL", "http://fake"); os.environ.setdefault("SUPABASE_SECRET_KEY", "fake")
sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))
from app import worker  # noqa: E402


class FakeDB:
    def __init__(self):
        self.tables = {t: [] for t in ("books", "chapters", "scenes", "notes", "ingest_jobs", "usage_events", "chat_messages")}
        self.files = {}

    def _match(self, row, match):
        def one(k, v):
            if k == "or":           # only the "(user_id.eq.X,is_public.is.true)" form the agent uses
                return any(one(*c.split(".", 1)) for c in v.strip("()").split(","))
            if v == "is.true":
                return row.get(k) is True
            return str(row.get(k)) == v.removeprefix("eq.")
        return all(one(k, v) for k, v in match.items() if k != "select")

    async def select(self, t, params): return [r for r in self.tables[t] if self._match(r, params)]
    async def insert(self, t, rows, returning=True, chunk=500):
        rows = rows if isinstance(rows, list) else [rows]
        keys = list(dict.fromkeys(k for r in rows for k in r))   # same normalisation as app/supa.py
        rows = [{k: r.get(k) for k in keys} for r in rows]
        self.tables[t] += [dict(r) for r in rows]; return rows
    async def update(self, t, match, values):
        out = [r for r in self.tables[t] if self._match(r, match)]
        for r in out: r.update(values)
        return out
    async def delete(self, t, match): self.tables[t] = [r for r in self.tables[t] if not self._match(r, match)]
    async def upload(self, b, p, data, ct): self.files[f"{b}/{p}"] = len(data)
    async def download(self, b, p): return open(self.src, "rb").read()


async def main():
    db = FakeDB(); db.src = sys.argv[1]
    uid, bid = str(uuid.uuid4()), str(uuid.uuid4())
    db.tables["books"].append({"id": bid, "user_id": uid, "pdf_path": f"{uid}/{bid}.pdf", "title": None, "author": None})
    job = {"id": 1, "book_id": bid, "options": {"pages": sys.argv[2]} if len(sys.argv) > 2 else {}, "attempts": 1}
    await worker.process_job(db, job)
    b = db.tables["books"][0]
    print({k: b.get(k) for k in ("status", "title", "author", "chapter_count", "total_scenes", "cover_path",
                                 "ingest_cost_usd", "ingest_seconds")})
    print("chapters:", [c["title"] for c in db.tables["chapters"]])
    print("scenes:", len(db.tables["scenes"]), "first:", [(s["n"], s["kind"], (s["text"] or "")[:40]) for s in db.tables["scenes"][:4]])
    print("scene with image:", next(({k: s[k] for k in ("n", "kind", "image_path", "caption")} for s in db.tables["scenes"] if s["image_path"]), None))
    print("notes:", len(db.tables["notes"]), "| usage:", db.tables["usage_events"])
    print("files:", sorted(db.files)[:5], len(db.files))
    assert b["status"] == "ready" and b["total_scenes"] == len(db.tables["scenes"]) > 0
    assert all(f.startswith(f"book-assets/{uid}/{bid}/") for f in db.files), "files must be under the user's folder"
    assert len({s["n"] for s in db.tables["scenes"]}) == len(db.tables["scenes"]), "scene numbers unique"
    print("WORKER TEST PASSED")

if __name__ == "__main__":
    asyncio.run(main())
