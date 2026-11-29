"""Add a book to the free library (readable by every reader, read-only).

  set -a; . backend/.env; set +a
  backend/.venv/bin/python backend/scripts/library_add.py testdata/library/pride-and-prejudice.pdf

The book is uploaded through the live API as the platform account (created on first run; its
credentials are appended to backend/.env as LIBRARY_EMAIL / LIBRARY_PASSWORD), processed once by the
normal pipeline, then marked is_public. Readers' positions and chats stay private.
"""
from __future__ import annotations

import os
import secrets
import sys
import time
from pathlib import Path

import httpx

API = os.environ.get("API_URL", "https://bookreader-api.fly.dev")
SB = os.environ["SUPABASE_URL"].rstrip("/")
SECRET = os.environ["SUPABASE_SECRET_KEY"]
ANON = os.environ["SUPABASE_ANON_KEY"]
ENV = Path(__file__).resolve().parents[1] / ".env"


def admin() -> dict:
    return {"apikey": SECRET, **({"Authorization": f"Bearer {SECRET}"} if SECRET.startswith("eyJ") else {})}


def platform_account(c: httpx.Client) -> tuple[str, str]:
    email, pw = os.environ.get("LIBRARY_EMAIL"), os.environ.get("LIBRARY_PASSWORD")
    if not email:
        email, pw = "library@hellobook.invalid", secrets.token_urlsafe(24)
        c.post(f"{SB}/auth/v1/admin/users", headers=admin(),
               json={"email": email, "password": pw, "email_confirm": True}).raise_for_status()
        with ENV.open("a") as f:
            f.write(f"\n# free-library platform account (scripts/library_add.py)\nLIBRARY_EMAIL={email}\nLIBRARY_PASSWORD={pw}\n")
        print("created platform account", email)
    r = c.post(f"{SB}/auth/v1/token?grant_type=password", headers={"apikey": ANON}, json={"email": email, "password": pw})
    r.raise_for_status()
    return r.json()["user"]["id"], r.json()["access_token"]


def main() -> None:
    pdf = Path(sys.argv[1])
    with httpx.Client(timeout=120, transport=httpx.HTTPTransport(local_address="0.0.0.0", retries=2)) as c:
        uid, token = platform_account(c)
        h = {"Authorization": f"Bearer {token}"}
        r = c.post(f"{API}/books", headers=h, files={"file": (pdf.name, pdf.read_bytes(), "application/pdf")})
        r.raise_for_status()
        book = r.json()["book"]
        print("uploaded", book["id"], book["status"])
        t0 = time.time()
        while book["status"] not in ("ready", "failed", "rejected"):
            time.sleep(10)
            book = c.get(f"{API}/books/{book['id']}", headers=h).json()
            print(f"  {time.time() - t0:4.0f}s {book['status']} {book.get('progress') or ''}", flush=True)
        if book["status"] != "ready":
            sys.exit(f"not ready: {book['status']} {book.get('status_reason')}")
        r = c.patch(f"{SB}/rest/v1/books", params={"id": f"eq.{book['id']}"}, headers={**admin(), "Prefer": "return=representation"},
                    json={"is_public": True})
        r.raise_for_status()
        print("public:", r.json()[0]["title"], "—", r.json()[0]["author"], book["id"])


if __name__ == "__main__":
    main()
