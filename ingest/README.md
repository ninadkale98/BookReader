# ingest — PDF → clean digital edition (book JSON)

Design: `../docs/INGESTION.md`. Prototype v0.1.

```
cd ingest
uv venv --python 3.13 && uv pip install -e .
# DeepSeek key in ../.env  (DEEPSEEK_API_KEY=...)  — git-ignored
.venv/bin/ingest ../testdata/pdfs/book.pdf --out ../out/book --pages 1-10
.venv/bin/score  ../out/book ../testdata/golden/book-p1-10.json
open ../out/book/debug/review.html
```

Flags: `--pages a-b` (test on a slice), `--thinking` (thinking on for the main pass), `--batch N` (pages per call, default 8),
`--reuse-labels` (re-run assembly from saved labels + cached math, ~no API cost), `--no-repair`, `--no-math`, `--model deepseek-v4-pro`.

Stages: inspect/reject scans (`extract.inspect`) → extract blocks/fonts/positions/figures (`extract.extract`) →
label with deepseek-flash (`label.py`) → assemble (`assemble.py`) → inline math → verified LaTeX (`mathfix.py`) → validate → repair flagged batches with thinking on →
write `book.json`, `chapters/*.json`, `assets/*.png`, `debug/review.html`.
