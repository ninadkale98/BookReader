"""End-to-end test against a running API + Supabase (local `supabase start` or a real project).

  API_URL=http://localhost:8000 SUPABASE_URL=… SUPABASE_SECRET_KEY=… SUPABASE_ANON_KEY=… \
    .venv/bin/python tests/e2e.py PDF [--pages 1-10] [--reject SCANNED.pdf]

Checks: sign-up/sign-in, upload → processed → scenes readable by the owner via RLS,
duplicate upload is free, scanned PDF rejected, user B can read NOTHING of user A's book (rows + files),
reading position sync, deletion cleans up.
"""
from __future__ import annotations

import argparse
import os
import sys
import time
import uuid

import httpx

API = os.environ.get("API_URL", "http://localhost:8000")
SB = os.environ["SUPABASE_URL"].rstrip("/")
SECRET = os.environ["SUPABASE_SECRET_KEY"]
ANON = os.environ["SUPABASE_ANON_KEY"]
ok_count = 0


def check(cond: bool, what: str) -> None:
    global ok_count
    print(("  PASS " if cond else "  FAIL ") + what)
    if not cond:
        sys.exit(1)
    ok_count += 1


def admin_headers() -> dict:
    h = {"apikey": SECRET}
    if SECRET.startswith("eyJ"):
        h["Authorization"] = f"Bearer {SECRET}"
    return h


def make_user(c: httpx.Client) -> tuple[str, str]:
    email, pw = f"test-{uuid.uuid4().hex[:8]}@example.com", "Test-password-123"
    r = c.post(f"{SB}/auth/v1/admin/users", headers=admin_headers(),
               json={"email": email, "password": pw, "email_confirm": True})
    r.raise_for_status()
    r = c.post(f"{SB}/auth/v1/token?grant_type=password", headers={"apikey": ANON},
               json={"email": email, "password": pw})
    r.raise_for_status()
    return r.json()["user"]["id"], r.json()["access_token"]


def rest(c: httpx.Client, token: str, path: str, **kw):
    return c.request(kw.pop("method", "GET"), f"{SB}/rest/v1/{path}",
                     headers={"apikey": ANON, "Authorization": f"Bearer {token}", **kw.pop("headers", {})}, **kw)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("pdf")
    ap.add_argument("--pages")
    ap.add_argument("--reject")
    a = ap.parse_args()
    c = httpx.Client(timeout=300)

    print("users")
    ua, ta = make_user(c)
    ub, tb = make_user(c)
    A = {"Authorization": f"Bearer {ta}"}
    B = {"Authorization": f"Bearer {tb}"}
    check(c.get(f"{API}/me/usage", headers=A).status_code == 200, "API accepts a Supabase user token")
    check(c.get(f"{API}/me/usage").status_code == 401, "API rejects requests without a token")

    print("upload")
    pdf = open(a.pdf, "rb").read()
    params = {"pages": a.pages} if a.pages else {}
    r = c.post(f"{API}/books", headers=A, params=params, files={"file": ("book.pdf", pdf, "application/pdf")})
    check(r.status_code == 201 and r.json()["book"]["status"] == "queued", f"upload accepted ({r.status_code})")
    book_id = r.json()["book"]["id"]
    r = c.post(f"{API}/books", headers=A, params=params, files={"file": ("book.pdf", pdf, "application/pdf")})
    check(r.json().get("duplicate") is True and r.json()["book"]["id"] == book_id, "same file again → same book, no new cost")

    t0 = time.time()
    while True:
        st = c.get(f"{API}/books/{book_id}", headers=A).json()
        if st["status"] in ("ready", "failed", "rejected") or time.time() - t0 > 900:
            break
        time.sleep(3)
    check(st["status"] == "ready", f"processed: {st['status']} {st.get('status_reason') or ''} in {time.time()-t0:.0f}s, "
                                   f"{st.get('total_scenes')} scenes, {st.get('chapter_count')} chapters, "
                                   f"${st.get('ingest_cost_usd')}")

    print("owner reads through RLS (directly from Supabase)")
    scenes = rest(c, ta, f"scenes?book_id=eq.{book_id}&select=n,kind,text&order=n&limit=5").json()
    check(len(scenes) == 5 and scenes[0]["n"] == 1, f"owner reads scenes: {scenes[1]['text'][:60]!r}")
    chapters = rest(c, ta, f"chapters?book_id=eq.{book_id}&select=idx,title&order=idx").json()
    check(len(chapters) == st["chapter_count"], f"owner reads {len(chapters)} chapters")
    hits = rest(c, ta, f"scenes?book_id=eq.{book_id}&fts=wfts(simple).history&select=n&limit=3").json()
    check(isinstance(hits, list), f"full-text search works ({len(hits)} hits for 'history')")
    if st.get("cover_path"):
        r = c.post(f"{SB}/storage/v1/object/sign/book-assets/{st['cover_path']}",
                   headers={"apikey": ANON, "Authorization": f"Bearer {ta}"}, json={"expiresIn": 60})
        check(r.status_code == 200, "owner gets a signed URL for the cover")

    print("reading position + settings (app writes directly)")
    r = rest(c, ta, "reading_positions", method="POST", json={"user_id": ua, "book_id": book_id, "scene_n": 7},
             headers={"Prefer": "resolution=merge-duplicates"})
    check(r.status_code in (200, 201), "owner saves reading position")
    r = rest(c, ta, "books?id=eq." + book_id, method="PATCH", json={"opened_at": "2026-11-28T00:00:00Z"})
    check(r.status_code in (200, 204), "owner updates opened_at")
    r = rest(c, ta, "books?id=eq." + book_id, method="PATCH", json={"status": "ready", "title": "hacked"})
    check(r.status_code in (401, 403), f"owner cannot change status/title directly ({r.status_code})")

    print("isolation: user B sees nothing of A")
    check(rest(c, tb, f"books?id=eq.{book_id}").json() == [], "B cannot see A's book row")
    check(rest(c, tb, f"scenes?book_id=eq.{book_id}&limit=1").json() == [], "B cannot read A's scenes")
    check(rest(c, tb, f"reading_positions?book_id=eq.{book_id}").json() == [], "B cannot read A's position")
    r = rest(c, tb, "reading_positions", method="POST", json={"user_id": ub, "book_id": book_id, "scene_n": 1})
    check(r.status_code in (401, 403), f"B cannot attach a position to A's book ({r.status_code})")
    check(c.get(f"{API}/books/{book_id}", headers=B).status_code == 404, "API hides A's book from B")
    if st.get("cover_path"):
        r = c.post(f"{SB}/storage/v1/object/sign/book-assets/{st['cover_path']}",
                   headers={"apikey": ANON, "Authorization": f"Bearer {tb}"}, json={"expiresIn": 60})
        check(r.status_code >= 400, f"B cannot get A's cover file ({r.status_code})")
    r = c.post(f"{SB}/storage/v1/object/sign/pdfs/{st['pdf_path']}",
               headers={"apikey": ANON, "Authorization": f"Bearer {tb}"}, json={"expiresIn": 60})
    check(r.status_code >= 400, f"B cannot get A's PDF ({r.status_code})")
    r = rest(c, tb, "usage_events?select=cost_usd").json()
    check(r == [], "B sees none of A's usage")
    u = rest(c, ta, "usage_events?select=kind,cost_usd").json()
    check(len(u) == 1 and u[0]["kind"] == "ingest", f"A sees their ingest cost: ${u[0]['cost_usd'] if u else '?'}")

    if a.reject:
        print("scanned PDF")
        r = c.post(f"{API}/books", headers=A, files={"file": ("scan.pdf", open(a.reject, "rb").read(), "application/pdf")})
        check(r.status_code == 422, f"rejected at upload: {r.json().get('detail', '')[:80]}")

    print("delete")
    check(c.delete(f"{API}/books/{book_id}", headers=A).status_code == 204, "delete book")
    check(rest(c, ta, f"scenes?book_id=eq.{book_id}&limit=1").json() == [], "scenes gone")
    r = c.get(f"{SB}/storage/v1/object/book-assets/{st['cover_path']}", headers=admin_headers())
    check(r.status_code >= 400, "files gone")
    print(f"\nALL {ok_count} CHECKS PASSED")


if __name__ == "__main__":
    main()
