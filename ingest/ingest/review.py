"""review.html — each page image with colour-coded labels next to the scenes it produced."""
from __future__ import annotations

import html
import json
from pathlib import Path

from .extract import Page, render_page

COLORS = {
    "para": "#2e7d32", "heading": "#c62828", "title": "#ad1457", "byline": "#6a1b9a",
    "front_matter": "#8d6e63", "toc": "#9e9e9e", "header": "#757575", "footer": "#757575",
    "page_number": "#757575", "footnote": "#ef6c00", "caption": "#0277bd", "figure": "#1565c0",
    "figure_text": "#90caf9", "table": "#00838f", "equation": "#4527a0", "list_item": "#558b2f",
    "quote": "#827717", "boilerplate": "#e0e0e0", "reference": "#5d4037", "decoration": "#bdbdbd",
}
DROPPED = {"header", "footer", "page_number", "decoration", "toc", "figure_text", "boilerplate"}
ZOOM = 1.3


def write_review(pdf: Path, pages: list[Page], batches: list[dict], result: dict, report: dict, out: Path):
    pdir = out / "debug" / "pages"
    pdir.mkdir(parents=True, exist_ok=True)
    labels = {e["id"]: e for r in batches for e in r.get("blocks", [])}
    scenes_by_page: dict[int, list] = {}
    for ch in result["chapters"]:
        for sc in ch["scenes"]:
            first = sc["source"][0]["page"]
            scenes_by_page.setdefault(first, []).append((ch["chapter"], sc))
    legend = " ".join(f'<span class="tag" style="background:{c}">{k}</span>' for k, c in COLORS.items())
    parts = [f"""<!doctype html><meta charset="utf-8"><title>Review — {html.escape(report.get('title',''))}</title>
<style>
body{{font:14px -apple-system,system-ui,sans-serif;margin:0;background:#f4f4f4;color:#222}}
header{{position:sticky;top:0;background:#fff;padding:10px 16px;border-bottom:1px solid #ddd;z-index:9}}
.tag{{color:#fff;padding:1px 6px;border-radius:4px;font-size:11px;margin:1px;display:inline-block}}
.row{{display:flex;gap:16px;padding:16px;border-bottom:1px solid #ddd;align-items:flex-start}}
.pg{{position:relative;flex:none;box-shadow:0 1px 4px #0003;background:#fff}}
.pg img{{display:block}}
.bx{{position:absolute;border:2px solid;box-sizing:border-box}}
.bx span{{position:absolute;top:-14px;left:-2px;color:#fff;font-size:9px;padding:0 3px;white-space:nowrap}}
.bx.drop{{border-style:dashed;opacity:.6}}
.sc{{flex:1;max-width:700px}}
.s{{background:#fff;border-left:4px solid #ccc;padding:8px 10px;margin:0 0 8px;border-radius:4px;font-family:Georgia,serif;line-height:1.5}}
.s .k{{font:11px -apple-system,sans-serif;color:#888;display:block;margin-bottom:2px}}
.s.heading{{border-color:#c62828;font-weight:bold}} .s.figure,.s.table,.s.equation{{border-color:#1565c0}}
.s img{{max-width:100%;border:1px solid #eee}}
.issues{{background:#fff3e0;padding:8px 16px;font-size:12px}}
</style>
<header><b>{html.escape(report.get('title',''))}</b> — {html.escape(report.get('author',''))} ·
{result['total_scenes']} scenes · {len(result['chapters'])} chapters · cost ${report['usage']['cost_usd']} ·
issues: {html.escape(json.dumps(report['validation']['counts']))}<br>{legend}</header>"""]
    if report["validation"]["issues"]:
        parts.append('<div class="issues"><b>Validation issues</b><ul>' + "".join(
            f"<li>{html.escape(i['type'])} — pages {i.get('pages','')} — {html.escape(str(i.get('detail',''))[:200])}</li>"
            for i in report["validation"]["issues"][:200]) + "</ul></div>")
    for p in pages:
        img = pdir / f"p{p.number}.png"
        if not img.exists():
            render_page(pdf, p.number, img, ZOOM)
        boxes = []
        for b in p.blocks:
            e = labels.get(b.id, {"label": "?"})
            lab = e["label"]
            c = COLORS.get(lab, "#000")
            x0, y0, x1, y1 = (v * ZOOM for v in b.bbox)
            extra = (" L" + str(e["level"])) if e.get("level") else ""
            extra += " cont" if e.get("cont") else ""
            boxes.append(f'<div class="bx{" drop" if lab in DROPPED else ""}" title="{b.id}: {html.escape(b.text[:200])}" '
                         f'style="left:{x0:.0f}px;top:{y0:.0f}px;width:{x1-x0:.0f}px;height:{y1-y0:.0f}px;border-color:{c}">'
                         f'<span style="background:{c}">{lab}{extra}</span></div>')
        sc_html = []
        for chap, sc in scenes_by_page.get(p.number, []):
            k = f'#{sc["n"]} · {sc["kind"]}{" L"+str(sc["level"]) if sc.get("level") else ""} · ch {chap}'
            if len({s["page"] for s in sc["source"]}) > 1:
                k += f' · spans pages {sorted({s["page"] for s in sc["source"]})}'
            body = ""
            if sc.get("image"):
                body += f'<img src="../{sc["image"]}">'
            if sc.get("caption"):
                body += f'<div><i>{html.escape(sc["caption"])}</i></div>'
            if sc.get("text") and sc["kind"] not in ("table", "equation"):
                body += html.escape(sc["text"])
            sc_html.append(f'<div class="s {sc["kind"]}"><span class="k">{k}</span>{body}</div>')
        parts.append(f'<div class="row" id="p{p.number}"><div class="pg"><img src="pages/p{p.number}.png" '
                     f'width="{p.width*ZOOM:.0f}">{"".join(boxes)}</div><div class="sc"><b>Page {p.number}</b>'
                     f'{"".join(sc_html) or "<p><i>(no new scenes start on this page)</i></p>"}</div></div>')
    (out / "debug" / "review.html").write_text("\n".join(parts))
