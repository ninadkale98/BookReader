"""API test with a fake Supabase: auth, upload checks, scan rejection, duplicates, budget, delete."""
import os, sys
os.environ.update(SUPABASE_URL="http://fake", SUPABASE_SECRET_KEY="fake", WORKER_IN_PROCESS="0", DAILY_LIMIT_USD="0.05")
sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))
from fastapi.testclient import TestClient  # noqa: E402
import app.main as m, app.auth as a  # noqa: E402
from tests.test_worker import FakeDB  # noqa: E402

class DB(FakeDB):
    spent = 0.0
    async def rpc(self, fn, args): return self.spent
    async def user_from_token(self, tok): return {"id": tok, "email": None} if tok.startswith("user-") else None
    async def remove(self, b, p): self.files.pop(f"{b}/{p}", None)
    async def remove_prefix(self, b, p):
        for k in [k for k in self.files if k.startswith(f"{b}/{p}")]: self.files.pop(k)
    async def close(self): pass

db = DB(); m.supa = a.supa = lambda: db
c = TestClient(m.app)
A, B = {"Authorization": "Bearer user-a"}, {"Authorization": "Bearer user-b"}
pdf = open("../testdata/pdfs/attention-is-all-you-need.pdf", "rb").read()
scan = open("../testdata/pdfs/REJECT-scanned-lessons-of-history.pdf", "rb").read()
def ok(cond, what): print(("PASS " if cond else "FAIL ") + what); assert cond

ok(c.get("/me/usage").status_code == 401, "no token → 401")
ok(c.get("/me/usage", headers={"Authorization": "Bearer junk"}).status_code == 401, "bad token → 401")
ok(c.post("/books", headers=A, files={"file": ("x.pdf", b"hello", "application/pdf")}).status_code == 415, "non-PDF → 415")
r = c.post("/books", headers=A, files={"file": ("s.pdf", scan, "application/pdf")})
ok(r.status_code == 422 and "scanned" in r.json()["detail"] and not db.files, f"scan rejected before storing: {r.json()['detail'][:60]}")
r = c.post("/books", headers=A, files={"file": ("a.pdf", pdf, "application/pdf")})
ok(r.status_code == 201 and r.json()["book"]["status"] == "queued", "upload queued")
bid = r.json()["book"]["id"]
ok(len(db.tables["ingest_jobs"]) == 1 and f"pdfs/user-a/{bid}.pdf" in db.files, "job created + PDF stored under user folder")
r = c.post("/books", headers=A, files={"file": ("a.pdf", pdf, "application/pdf")})
ok(r.json()["duplicate"] and len(db.tables["ingest_jobs"]) == 1, "same file again → no new job")
r = c.post("/books", headers=B, files={"file": ("a.pdf", pdf, "application/pdf")})
ok(r.status_code == 201 and r.json()["book"]["id"] != bid, "other user, same file → their own book (D14)")
ok(c.get(f"/books/{bid}", headers=B).status_code == 404, "B cannot see A's book via API")
db.spent = 0.10
db.tables["books"].clear()
r = c.post("/books", headers=A, files={"file": ("a.pdf", pdf, "application/pdf")})
ok(r.status_code == 429, "daily budget reached → 429")
db.spent = 0
r = c.post("/books", headers=A, files={"file": ("a.pdf", pdf, "application/pdf")}); bid = r.json()["book"]["id"]
ok(c.delete(f"/books/{bid}", headers=A).status_code == 204 and not any(k.startswith(f"pdfs/user-a/{bid}") for k in db.files), "delete removes row + PDF")
print("API TEST PASSED")
