"""Agent test set (docs/AGENT.md): real reader questions → answers, tools, tokens, cost, time. Nothing is saved.

  .venv/bin/python scripts/agent_eval.py            # all cases with the current agent
  .venv/bin/python scripts/agent_eval.py 3 5        # only cases 3 and 5
  AGENT_V1=1 ... (with the old file at /tmp/hb-agent/agent_v1.py) to compare against v1
"""
import asyncio
import json
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "ingest"))

from app.auth import User  # noqa: E402

if os.environ.get("AGENT_V1"):
    import importlib.util
    spec = importlib.util.spec_from_file_location("app.agent_v1", "/tmp/hb-agent/agent_v1.py")
    agent = importlib.util.module_from_spec(spec); sys.modules["app.agent_v1"] = agent
    agent.__package__ = "app"; spec.loader.exec_module(agent)
else:
    from app import agent  # noqa: E402

OWNER = "77e8e368-9954-421a-b3b9-00392d59a9f1"
REPUBLIC, ANIMAL, GATSBY = ("f690aca4-7585-4c45-9fb9-79e932396b78", "05030bc9-9ed0-43df-94a4-5eb53bb0e667",
                            "c5f2a8fa-cca7-4ccf-a459-65778beb085e")
# (book, focus_from, focus_to, question, what a good answer must get right)
CASES = [
    (REPUBLIC, 170, 176, "in this point can u summarise what cephalus is saying here where is money most useful",
     "money's real use: lets a decent man avoid cheating/lying/owing debts to gods or men → no fear of punishment after death"),
    (REPUBLIC, 186, 189, "explain in detail plz",
     "detailed: fear of Hades stories in old age, just life = sweet hope (Pindar), wealth most useful for that; links to justice"),
    (REPUBLIC, 25, 27, "is it a short read ?", "uses the real length (~400+ pages), not a guess"),
    (REPUBLIC, 25, 27, "just vs moral ?", "clear difference in this context"),
    (REPUBLIC, 198, 200, "who is polemarchus and how did socrates end up at his house?",
     "Cephalus' son; met Socrates after the festival at Piraeus and pressed him to come (from Book 1 opening)"),
    (REPUBLIC, 186, 189, "cephalus yaha kya keh raha hai, samjhao", "Hinglish answer, same content as case 1/2"),
    (ANIMAL, 330, 336, "Why does Boxer keep saying I will work harder? what does it show",
     "Boxer's loyalty/blind faith, exploitation of workers, links to earlier uses of the motto"),
    (GATSBY, 165, 170, "what is going on in this part", "Nick sees Gatsby reaching to the green light at the end of ch I"),
]


async def run(i: int, case) -> None:
    book, f, t, q, want = case
    body = agent.ChatIn(message=q, book_id=book, focus_from=f, focus_to=t)
    user = User(id=OWNER, email=None)
    ctx = agent.Ctx(user, body)
    t0 = time.time()
    msgs = await ctx.load()
    kw = {"save": False} if "save" in agent._run.__code__.co_varnames else {}
    if not kw:                                            # v1 has no save flag: skip its saving
        async def _nosave(*a, **k): return None
        agent._save = _nosave
    done, first = {}, None
    async for chunk in agent._run(user, body, ctx, msgs, **kw):
        ev = json.loads(chunk.decode()[6:])
        if ev["type"] == "delta" and first is None:
            first = time.time() - t0
        if ev["type"] in ("done", "error"):
            done = ev
    print(f"\n### {i}. {q}\n(want: {want})")
    print(f"[{time.time() - t0:.1f}s, first text {first or 0:.1f}s, tools {done.get('tools')}, "
          f"in {done.get('tokens_in', '?')} (cached {done.get('cached', '?')}), ${done.get('cost_usd', 0):.4f}]")
    print(done.get("text") or done.get("message"))


async def main():
    pick = [int(a) for a in sys.argv[1:]] or range(1, len(CASES) + 1)
    for i in pick:
        await run(i, CASES[i - 1])


asyncio.run(main())
