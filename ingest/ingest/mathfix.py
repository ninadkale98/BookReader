"""Stage 4b — inline math → LaTeX, verified against the PDF.

Only scenes whose source blocks contain math fonts are touched (none in a normal novel).
For each: crop the paragraph image(s) → deepseek-flash (vision, JSON) rewrites it with $...$ LaTeX →
code checks every non-math letter matches the PDF's own text exactly. If not, the original text is kept and
the scene is flagged. Math content itself is soft-checked (same letters as the PDF's math spans).
"""
from __future__ import annotations

import asyncio
import base64
import collections
import json
import re
from pathlib import Path

from .extract import Block, render_region
from .llm import DeepSeek

FIXABLE = {"para", "list_item", "quote", "reference"}

SYSTEM = """You convert one paragraph of a scientific PDF into clean text with LaTeX math.
You get image(s) of the paragraph (the ground truth) and the PDF's extracted text, where math is garbled.
Return the paragraph exactly as printed: same words, same order, same punctuation, same capitalisation.
Write EVERY mathematical expression as inline LaTeX between single dollar signs: variables ($n$, $d_k$, $h$),
symbols ($-\\infty$, $\\sqrt{d_k}$), sub/superscripts, formulas ($O(n^2 \\cdot d)$), equations ($h = 8$).
Words printed in normal text font stay plain text. Numbers in normal text stay plain.
Do not add, remove, reorder or reword anything. Drop footnote reference marks (small raised numbers or symbols).
Join words hyphenated at line ends. Do not include line breaks. No markdown (no ** or _ for bold/italic).
Respond in json: {"text": "<the paragraph>"}"""

EQ_SYSTEM = """Transcribe the displayed equation(s) in the image into LaTeX. Keep equation numbers like (1) out of the LaTeX.
Multiple lines: separate with \\\\ . Respond in json: {"latex": "..."}"""


def _letters(s: str) -> str:
    return re.sub(r"[^A-Za-z]", "", s)


def _latex_letters(s: str) -> str:
    s = re.sub(r"\\(text|mathrm|operatorname|mathit|mathbf|textit|mathcal|mathbb)\{([^}]*)\}", r" \2 ", s)
    s = re.sub(r"\\[A-Za-z]+", " ", s)
    return _letters(s)


def _b64(path: Path) -> str:
    return "data:image/png;base64," + base64.b64encode(path.read_bytes()).decode()


def verify(llm_text: str, pdf_plain: str, math_text: str) -> tuple[bool, str, float]:
    """Every non-math word of the PDF must appear, in order, in the LLM text outside $...$ — and nothing else.
    Allowed differences: a word the PDF prints in text font inside a formula (d_model's 'model') may move into
    the LaTeX; a word the PDF prints in a math font ('softmax') may appear as plain text; hyphenation/spacing.
    Returns (ok, reason, math_letter_overlap)."""
    import difflib
    if re.search(r"\*\*|__|`|^#", re.sub(r"\$[^$]*\$", " ", llm_text)):
        return False, "markdown in output", 0.0
    if llm_text.count("$") % 2:
        return False, "unbalanced $", 0.0
    outside = re.sub(r"\$[^$]*\$", " ", llm_text)
    inside_raw = "".join(re.findall(r"\$([^$]*)\$", llm_text))
    inside_letters_words = set(re.findall(r"[A-Za-z]+", re.sub(r"\\[A-Za-z]+", " ", inside_raw)))
    # words written as LaTeX operators (\max, \log …) still count as words that moved into the formula
    inside_letters_words |= {c for c in re.findall(r"\\([A-Za-z]+)", inside_raw)
                             if c in ("max", "min", "log", "exp", "sin", "cos", "arg", "lim", "sup", "inf", "det")}
    pdf_tokens = re.findall(r"[A-Za-z]+", pdf_plain)
    llm_tokens = re.findall(r"[A-Za-z]+", outside)
    math_tokens = set(re.findall(r"[A-Za-z]+", math_text))
    sm = difflib.SequenceMatcher(a=pdf_tokens, b=llm_tokens, autojunk=False)
    for op, i1, i2, j1, j2 in sm.get_opcodes():
        if op == "equal":
            continue
        a, b = pdf_tokens[i1:i2], llm_tokens[j1:j2]
        if "".join(a) == "".join(b):
            continue                                   # hyphenation / spacing only
        if op == "delete" and all(t in inside_letters_words for t in a):
            continue                                   # PDF text-font word moved into the formula
        if op == "insert" and all(t in math_tokens for t in b):
            continue                                   # math-font word written as plain text
        if op == "replace" and all(t in inside_letters_words for t in a) and all(t in math_tokens for t in b):
            continue
        if op in ("replace", "delete"):
            # sub/superscript words glued to the next word in the PDF text ('priorfrom' = 'prior' + 'from')
            A, B = "".join(a), "".join(b)
            for w in sorted((w for w in inside_letters_words if len(w) >= 2), key=len, reverse=True):
                if A == B:
                    break
                if w in A and len(A) > len(B):
                    A = A.replace(w, "", 1)
            if A == B:
                continue
        return False, f"text differs: PDF {' '.join(pdf_tokens[max(0,i1-3):i2+3])!r} vs LLM {' '.join(llm_tokens[max(0,j1-3):j2+3])!r}", 0.0
    inside = "".join(re.findall(r"\$([^$]*)\$", llm_text))
    m1, m2 = collections.Counter(_latex_letters(inside)), collections.Counter(_letters(math_text))
    overlap = sum((m1 & m2).values()) / max(sum(m2.values()), 1)
    return True, "ok", round(overlap, 3)


async def fix_math(llm: DeepSeek, pdf: Path, result: dict, blocks: dict[str, Block], joiner, out: Path) -> dict:
    cache_path = out / "debug" / "mathfix.json"
    cache = json.loads(cache_path.read_text()) if cache_path.exists() else {}
    crops = out / "debug" / "math"
    crops.mkdir(parents=True, exist_ok=True)
    # jobs: (target dict, field to rewrite, block ids, mode)
    jobs = []
    for ch in result["chapters"]:
        for sc in ch["scenes"]:
            ids = [s["block"] for s in sc["source"] if s.get("block") in blocks]
            if sc["kind"] in ("figure", "table") and sc.get("caption"):
                cap = [s["block"] for s in sc["source"] if s.get("role") == "caption" and s.get("block") in blocks]
                if any(blocks[i].math for i in cap):
                    jobs.append((sc, "caption", cap, "text"))
                continue
            if not any(blocks[i].math for i in ids):
                continue
            if sc["kind"] in FIXABLE or sc["kind"] == "caption":
                jobs.append((sc, "text", ids, "text"))
            elif sc["kind"] == "equation":
                jobs.append((sc, "latex", ids, "equation"))
        for note in ch.get("notes", []):
            ids = [s["block"] for s in note["source"] if s.get("block") in blocks]
            if any(blocks[i].math for i in ids):
                jobs.append((note, "text", ids, "text"))

    async def run(sc, field, ids, mode):
        key = field + ":" + "|".join(ids)
        if key not in cache:
            imgs = []
            by_page = collections.defaultdict(list)
            for i in ids:
                by_page[blocks[i].page].append(blocks[i].bbox)
            for pg, boxes in sorted(by_page.items()):
                bb = (min(b[0] for b in boxes), min(b[1] for b in boxes), max(b[2] for b in boxes), max(b[3] for b in boxes))
                path = crops / f"{ids[0]}_p{pg}.png"
                render_region(pdf, pg, bb, path, zoom=3)
                imgs.append({"type": "image_url", "image_url": {"url": _b64(path)}})
            if mode == "equation":
                r = await llm.json_chat(EQ_SYSTEM, [{"type": "text", "text": "Equation:"}] + imgs,
                                        max_tokens=2000, step="math")
                cache[key] = {"latex": r.get("latex", "")}
            else:
                garbled = " ".join(blocks[i].text for i in ids)
                r = await llm.json_chat(SYSTEM, [{"type": "text", "text": "PDF text (math garbled): " + garbled}] + imgs,
                                        max_tokens=4000, step="math")
                cache[key] = {"text": r.get("text", "")}
        return sc, field, ids, mode, cache[key]

    # drop cached answers that a stricter check would now reject outright (e.g. markdown) so they are retried
    for k in [k for k, v in cache.items() if "**" in v.get("text", "")]:
        del cache[k]

    stats = {"scenes_with_math": len(jobs), "verified": 0, "rejected": 0, "equations": 0, "rejections": []}
    for sc, field, ids, mode, got in await asyncio.gather(*(run(*j) for j in jobs)):
        if mode == "equation":
            sc["latex"] = got.get("latex", "")
            m1 = collections.Counter(_latex_letters(sc["latex"]))
            m2 = collections.Counter(_letters(" ".join(blocks[i].math_text for i in ids)))
            sc["latex_check"] = round(sum((m1 & m2).values()) / max(sum(m2.values()), 1), 3)
            stats["equations"] += 1
            continue
        plain = ""
        for i in ids:
            for line in blocks[i].plain_lines:
                plain = joiner.join(plain, line)
        math_text = " ".join(blocks[i].math_text for i in ids)
        ok, why, overlap = verify(got.get("text", ""), plain, math_text)
        if ok:
            if sc.get("kind") == "list_item":
                got["text"] = re.sub(r"^[•◦▪▸►‣∙·\-–—]\s*", "", got["text"])
            sc[field] = got["text"]
            sc["math" if field == "text" else f"{field}_math"] = True
            sc["math_check"] = overlap
            stats["verified"] += 1
        else:
            sc["math_unverified"] = f"{field}: {why}"
            stats["rejected"] += 1
            stats["rejections"].append({"scene": sc.get("n"), "field": field, "why": why})
    cache_path.write_text(json.dumps(cache, ensure_ascii=False, indent=1))
    return stats
