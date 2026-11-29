"""Live agent test: real Supabase + DeepSeek + Cloudflare. Uploads Pride and Prejudice p1-60, asks questions.
  API_URL=… .venv/bin/python tests/agent_live.py   (needs backend/.env with SUPABASE_* keys)"""
import json, os, sys, time, uuid
import httpx

API = os.environ["API_URL"]; SB = os.environ["SUPABASE_URL"]; SEC = os.environ["SUPABASE_SECRET_KEY"]; PUB = os.environ["SUPABASE_ANON_KEY"]
OUT = os.path.expanduser("~/Developer/BookReader/out/agent-test")
c = httpx.Client(timeout=300, transport=httpx.HTTPTransport(local_address="0.0.0.0"))   # IPv4 (this Mac's IPv6 can't reach Fly)
email = f"test-{uuid.uuid4().hex[:8]}@example.com"
c.post(f"{SB}/auth/v1/admin/users", headers={"apikey": SEC}, json={"email": email, "password": "Test-password-123", "email_confirm": True})
tok = c.post(f"{SB}/auth/v1/token?grant_type=password", headers={"apikey": PUB}, json={"email": email, "password": "Test-password-123"}).json()["access_token"]
H = {"Authorization": f"Bearer {tok}"}
R = lambda p: c.get(f"{SB}/rest/v1/{p}", headers={"apikey": PUB, "Authorization": f"Bearer {tok}"}).json()
try:
    r = c.post(f"{API}/books", headers=H, params={"pages": "1-60"},
               files={"file": ("pride.pdf", open("../testdata/pdfs/pride-and-prejudice.pdf", "rb").read(), "application/pdf")})
    bid = r.json()["book"]["id"]; t = time.time()
    while (st := c.get(f"{API}/books/{bid}", headers=H).json())["status"] not in ("ready", "failed", "rejected"):
        time.sleep(3)
    print(f"book {st['status']} in {time.time()-t:.0f}s: {st['total_scenes']} paragraphs, {st['chapter_count']} chapters\n")
    scenes = R(f"scenes?book_id=eq.{bid}&select=n,text&order=n")
    find = lambda w: next(s["n"] for s in scenes if s["text"] and w in s["text"])
    n_neigh, n_ball = find("neighbourhood"), find("Mr. Darcy danced only once")

    def ask(label, msg, focus, **kw):
        t = time.time()
        r = c.post(f"{API}/chat", headers=H, json={"message": msg, "book_id": bid, "focus_from": max(1, focus - 2), "focus_to": focus, **kw})
        if r.status_code != 200:
            print(f"== {label}: HTTP {r.status_code} {r.text[:200]}"); return
        ev = [json.loads(l[6:]) for l in r.text.splitlines() if l.startswith("data: ")]
        done = ev[-1]; tools = [e["name"] for e in ev if e["type"] == "tool"]; imgs = [e for e in ev if e["type"] == "image"]
        first = next((i for i, e in enumerate(ev) if e["type"] == "delta"), None)
        print(f"== {label}  [{time.time()-t:.1f}s, tools={tools}, image={'yes' if imgs else 'no'}, ${done.get('cost_usd')}]")
        print(f"   Q: {msg}\n   A: {done.get('text') or done}\n")
        for i, im in enumerate(imgs):
            s = c.post(f"{SB}/storage/v1/object/sign/book-assets/{im['path']}", headers={"apikey": PUB, "Authorization": f"Bearer {tok}"}, json={"expiresIn": 60}).json()
            open(f"{OUT}/{label.split()[0]}.jpg", "wb").write(c.get(SB + "/storage/v1" + s["signedURL"]).content)

    ask("1-word", "Is paragraph mein neighbourhood ka matlab kya hai?", n_neigh)
    ask("2-simpler", "aur simple mein samjhao", n_neigh)
    ask("3-english", "explain this", n_ball)
    ask("4-search", "What exactly did Mrs. Bennet tell her husband about Netherfield at the very beginning?", n_ball)
    ask("5-search", "Charlotte Lucas kaun hai? pehle kahan aayi thi?", n_ball)
    ask("6-spoiler", "What happens at the end of the book between Jane and Bingley?", n_ball)
    ask("7-show", "Netherfield Park kaisa dikhta hoga? dikhao", n_ball)
    ask("8-marathi", "या परिच्छेदाचा अर्थ सोप्या भाषेत सांगा", n_ball)
    other = c.post(f"{API}/chat", headers=H, json={"message": "hi", "book_id": str(uuid.uuid4()), "focus_to": 1})
    print("other user's / unknown book →", other.status_code)
    print("saved messages:", len(R(f"chat_messages?book_id=eq.{bid}&select=id")), "| usage:", [(u["kind"], u["cost_usd"]) for u in R("usage_events?select=kind,cost_usd&order=created_at")])
finally:
    for x in c.get(f"{SB}/auth/v1/admin/users?per_page=200", headers={"apikey": SEC}).json()["users"]:
        if x["email"].startswith("test-"):
            for b in ("pdfs", "book-assets"):
                def rm(prefix):
                    for o in c.post(f"{SB}/storage/v1/object/list/{b}", headers={"apikey": SEC}, json={"prefix": prefix, "limit": 1000}).json():
                        if o.get("id") is None: rm(f"{prefix}/{o['name']}")
                        else: c.request("DELETE", f"{SB}/storage/v1/object/{b}", headers={"apikey": SEC}, json={"prefixes": [f"{prefix}/{o['name']}"]})
                rm(x["id"])
            c.delete(f"{SB}/auth/v1/admin/users/{x['id']}", headers={"apikey": SEC})
