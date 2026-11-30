Voice shoot-out (2026-11-30): the same Drive My Car passage, the same cast (narrator + Kafuku + Misaki, each cloned
from the same reference clip), the same lines, pauses and piano bed (round-2 "medium"). Only the voice model changes.

  omnivoice-piano.m4a  OmniVoice (what round 2 used)  open source, non-commercial licence; ≈ $0.2–0.5/book on a rented GPU (to measure)
  fish-piano.m4a       Fish Drama 3                    open weights (licence conditions); hosted $5/book today, $25 from Dec 1;
                                                       self-hosted on a rented H200 ≈ $0.45–0.55/book (batched)
  heygen-piano.m4a     HeyGen Voice Turbo (Vincent's model, cloned cast)  hosted only; $2/book now, ≈ $4 when the promo ends
  kokoro-piano.m4a     Kokoro 82M, stock voices (can't clone)  Apache; hosted $0.50/book; no emotion

Checked: transcribed back — no skipped or invented lines in any of them.

fish-directed-piano.m4a (new) — Fish Drama 3 with the AI director: DeepSeek cast the characters (Kafuku: male,
middle-aged, low, "calm, measured, slightly weary"; Misaki: female, young adult, "clear, direct, guarded, a hint of
defiance"), designed their voices, and gave every line its own direction ("cool, firm", "musing, to herself",
"dry, with a touch of irony") and pause. fish-directed-script.json = the director's full script.
Compare with fish-piano.m4a: same model and passage, no direction.

fish-directed-OWN-GPU-piano.m4a (new) — the same directed script, made on OUR rented GPU (Runpod H100, SGLang-Omni,
full Fish Drama 3 checkpoint) instead of OpenRouter. Same accuracy when transcribed back. Measured: 27 lines in 13 s;
at 128 lines in parallel 23× real time → a 500k-char book ≈ 18 GPU-minutes ≈ $0.80 (community H100) / $1.30 (secure).
