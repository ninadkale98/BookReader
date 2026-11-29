"""ingest PDF --out DIR  →  clean digital edition (book JSON) + review.html"""
from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import shutil
import sys
import time
from pathlib import Path

from dotenv import load_dotenv

from . import extract as ex
from .assemble import Joiner, assemble, validate
from .mathfix import fix_math
from .label import label_batch, label_book
from .llm import DeepSeek, is_peak
from .review import write_review

PIPELINE_VERSION = "0.1"


def _dump(path: Path, obj) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=1))


def _page_range(spec: str | None, n: int) -> tuple[int, int]:
    if not spec:
        return 1, n
    a, _, b = spec.partition("-")
    return int(a), min(int(b or a), n)


async def run(args) -> int:
    pdf = Path(args.pdf).resolve()
    out = Path(args.out).resolve()
    t0 = time.time()
    print(f"[1/6] inspect {pdf.name}")
    insp = ex.inspect(pdf)
    print(f"      {insp.stats}")
    if not insp.ok:
        print(f"      REJECTED: {insp.reason}")
        _dump(out / "book.json", {"schema": 1, "status": "rejected", "reason": insp.reason, "stats": insp.stats})
        return 2

    if out.exists() and not args.reuse_labels:
        shutil.rmtree(out)
    out.mkdir(parents=True, exist_ok=True)
    book_id = "sha256:" + hashlib.sha256(pdf.read_bytes()).hexdigest()

    print("[2/6] extract blocks, fonts, positions, figures")
    pages = ex.extract(pdf)
    first, last = _page_range(args.pages, len(pages))
    before = next((p for p in pages if p.number == first - 1), None)
    pages = [p for p in pages if first <= p.number <= last]
    nblocks = sum(len(p.blocks) for p in pages)
    print(f"      pages {first}-{last}: {nblocks} blocks, "
          f"{sum(b.kind == 'figure' for p in pages for b in p.blocks)} figure regions")
    _dump(out / "debug" / "extract.json", [{"page": p.number, "blocks": [b.to_dict() for b in p.blocks]} for p in pages])

    labels_path = out / "debug" / "labels.json"
    llm = DeepSeek(model=args.model)
    try:
        if args.reuse_labels and labels_path.exists():
            print("[3/6] label — reusing saved labels (no API cost)")
            batches = json.loads(labels_path.read_text())
        else:
            print(f"[3/6] label with {args.model} (thinking {'on' if args.thinking else 'off'}, "
                  f"{'peak' if is_peak() else 'off-peak'} prices), batches of {args.batch} pages")
            batches = await label_book(llm, pages, insp.toc, batch_size=args.batch, thinking=args.thinking,
                                       before=before)
            _dump(labels_path, batches)
        print(f"      {llm.usage.summary()['cost_usd']} USD so far")

        print("[4/6] assemble scenes, chapters, images")
        blocks = {b.id: b for p in pages for b in p.blocks}
        joiner = Joiner(pages)

        async def build():
            res = assemble(pdf, pages, batches, insp.toc, out)
            res["math"] = await fix_math(llm, pdf, res, blocks, joiner, out) if args.math else {}
            if res["math"]:
                m = res["math"]
                print(f"      math: {m['scenes_with_math']} scenes with math → {m['verified']} verified LaTeX, "
                      f"{m['rejected']} kept original, {m['equations']} equations")
            return res

        result = await build()
        report = validate(result, batches, insp.toc, (first, last))
        print(f"[5/6] validate: {report['counts'] or 'no issues'}")

        # Repair (bounded): re-label ONLY the flagged pages, with light thinking, within a page budget.
        if not report["ok"] and args.repair and not args.reuse_labels:
            flagged = sorted({pg for i in report["issues"] if i["type"] in ("label_problems", "possible_missed_join")
                              for pg in i.get("pages", []) if first <= pg <= last})
            budget = max(1, round(len(pages) * args.repair_share))      # e.g. 3% of the pages
            flagged = flagged[:budget]
            if flagged:
                print(f"      repair: re-labelling page(s) {flagged} (budget {budget} of {len(pages)} pages)")
                by_no = {p.number: p for p in pages}

                async def fix(pg):
                    ctx = by_no.get(pg - 1) or (before if pg == first else None)
                    return pg, await label_batch(llm, [by_no[pg]], ctx, ask_book=False, toc=insp.toc,
                                                 thinking=True, step="repair", effort="low")
                for pg, r in await asyncio.gather(*(fix(pg) for pg in flagged)):
                    if r.get("_problems"):
                        continue                              # keep the original labels if the repair failed
                    ids = {b.id for b in by_no[pg].blocks}
                    for bt in batches:
                        if pg in bt["_pages"]:
                            old = bt["blocks"]
                            pos = next((k for k, e in enumerate(old) if e.get("id") in ids), len(old))
                            rest = [e for e in old if e.get("id") not in ids]
                            bt["blocks"] = rest[:pos] + r["blocks"] + rest[pos:]
                            bt.setdefault("_repaired_pages", []).append(pg)
                _dump(labels_path, batches)
                result = await build()
                before = report["counts"]
                report = validate(result, batches, insp.toc, (first, last))
                print(f"      after repair: {report['counts'] or 'no issues'} (before: {before})")

        book_meta = next((r.get("book") for r in batches if r.get("book")), {}) or {}
        title = book_meta.get("title") or insp.title or pdf.stem
        author = book_meta.get("author") or insp.author
        print("[6/6] write book JSON + review.html")
        shutil.rmtree(out / "chapters", ignore_errors=True)     # never leave stale chapter files behind
        chapters_meta = []
        for ch in result["chapters"]:
            fname = f"chapters/{ch['chapter']:04d}.json"
            _dump(out / fname, ch)
            chapters_meta.append({"index": ch["chapter"], "title": ch["title"], "file": fname,
                                  "first_scene": ch["scenes"][0]["n"], "scene_count": len(ch["scenes"])})
        ex.render_region(pdf, 1, ex.pymupdf.open(pdf)[0].rect, out / "assets" / "cover.png", zoom=1.0)
        usage = llm.usage.summary()
        book = {
            "schema": 1, "book_id": book_id, "status": "ready", "title": title, "author": author,
            "pages": insp.pages, "pages_processed": [first, last], "chapters": chapters_meta,
            "total_scenes": result["total_scenes"], "cover": "assets/cover.png",
            "pipeline": {"version": PIPELINE_VERSION, "label_model": args.model, "thinking": args.thinking,
                         "cost_usd": usage["cost_usd"], "seconds": round(time.time() - t0, 1)},
        }
        _dump(out / "book.json", book)
        full = {"title": title, "author": author, "inspection": insp.stats, "usage": usage,
                "dropped_chars": result["dropped_chars"], "math": result.get("math"), "validation": report}
        _dump(out / "debug" / "report.json", full)
        if getattr(args, "review", True):
            write_review(pdf, pages, batches, result, full, out)
        print(f"      {title} — {author}: {len(chapters_meta)} chapters, {result['total_scenes']} scenes, "
              f"${usage['cost_usd']}, {book['pipeline']['seconds']} s")
        print(f"      open {out / 'debug' / 'review.html'}")
        return 0
    finally:
        await llm.close()


DEFAULTS = dict(pages=None, model="deepseek-flash", thinking=False, batch=8, repair=True, repair_share=0.03,
                math=True, reuse_labels=False, review=True)


async def ingest_file(pdf: Path, out: Path, **opts) -> dict:
    """Library entry point (used by the backend worker). Returns {"status", "book", "report"}.
    status: "ready" | "rejected". Raises on unexpected errors."""
    args = argparse.Namespace(pdf=str(pdf), out=str(out), **{**DEFAULTS, **opts})
    code = await run(args)
    book = json.loads((Path(out) / "book.json").read_text())
    report_path = Path(out) / "debug" / "report.json"
    report = json.loads(report_path.read_text()) if report_path.exists() and code == 0 else {}
    return {"status": "rejected" if code == 2 else "ready", "book": book, "report": report}


def main() -> None:
    ap = argparse.ArgumentParser(prog="ingest", description="PDF → clean digital edition (book JSON)")
    ap.add_argument("pdf")
    ap.add_argument("--out", required=True)
    ap.add_argument("--pages", help="e.g. 1-20 (default: all)")
    ap.add_argument("--model", default="deepseek-flash")
    ap.add_argument("--thinking", action="store_true", help="thinking on for the main labelling pass")
    ap.add_argument("--batch", type=int, default=8, help="pages per LLM call")
    ap.add_argument("--no-repair", dest="repair", action="store_false")
    ap.add_argument("--repair-share", type=float, default=0.03,
                    help="max share of pages that may be re-labelled in repair (default 3%%, at least 1 page)")
    ap.add_argument("--no-math", dest="math", action="store_false", help="skip inline-math → LaTeX step")
    ap.add_argument("--reuse-labels", action="store_true", help="re-run assembly from saved labels, no API cost")
    args = ap.parse_args()
    load_dotenv(Path(__file__).resolve().parents[2] / ".env")
    sys.exit(asyncio.run(run(args)))


if __name__ == "__main__":
    main()
