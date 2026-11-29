"""Minimal DeepSeek chat-completions client with JSON mode, thinking toggle and cost tracking.

Pricing: official page api-docs.deepseek.com/quick_start/pricing (checked 2026-11-28), USD per 1M tokens.
Off-peak = half price. Peak = 01:00–04:00 and 06:00–10:00 UTC, Mon–Fri.
"""
from __future__ import annotations

import asyncio
import datetime as dt
import json
import os
from dataclasses import dataclass, field

import httpx

PEAK_PRICES = {  # (cache_hit_in, cache_miss_in, out)
    "deepseek-flash": (0.006, 0.30, 1.20),
    "deepseek-v4-pro": (0.044, 1.32, 3.96),
}


def is_peak(now: dt.datetime | None = None) -> bool:
    now = now or dt.datetime.now(dt.timezone.utc)
    return now.weekday() < 5 and (1 <= now.hour < 4 or 6 <= now.hour < 10)


@dataclass
class Usage:
    calls: int = 0
    hit: int = 0
    miss: int = 0
    out: int = 0
    reasoning: int = 0
    cost_usd: float = 0.0
    by_step: dict = field(default_factory=dict)

    def add(self, model: str, u: dict, step: str) -> None:
        hit = u.get("prompt_cache_hit_tokens", 0)
        miss = u.get("prompt_cache_miss_tokens", u.get("prompt_tokens", 0) - hit)
        out = u.get("completion_tokens", 0)
        reasoning = (u.get("completion_tokens_details") or {}).get("reasoning_tokens", 0)
        ph, pm, po = PEAK_PRICES[model]
        factor = 1.0 if is_peak() else 0.5
        cost = factor * (hit * ph + miss * pm + out * po) / 1e6
        self.calls += 1
        self.hit += hit
        self.miss += miss
        self.out += out
        self.reasoning += reasoning
        self.cost_usd += cost
        s = self.by_step.setdefault(step, {"calls": 0, "in": 0, "out": 0, "cost_usd": 0.0})
        s["calls"] += 1
        s["in"] += hit + miss
        s["out"] += out
        s["cost_usd"] += cost

    def summary(self) -> dict:
        return {
            "calls": self.calls, "input_cache_hit": self.hit, "input_cache_miss": self.miss,
            "output": self.out, "reasoning": self.reasoning,
            "cost_usd": round(self.cost_usd, 4),
            "by_step": {k: {**v, "cost_usd": round(v["cost_usd"], 4)} for k, v in self.by_step.items()},
        }


class DeepSeek:
    def __init__(self, model: str = "deepseek-flash", concurrency: int = 8):
        self.model = model
        self.key = os.environ["DEEPSEEK_API_KEY"]
        self.base = os.environ.get("DEEPSEEK_BASE_URL", "https://api.deepseek.com").rstrip("/")
        self.sem = asyncio.Semaphore(concurrency)
        self.usage = Usage()
        self.client = httpx.AsyncClient(timeout=httpx.Timeout(600.0, connect=20.0))

    async def json_chat(self, system: str, user, *, thinking: bool = False, effort: str | None = None,
                        max_tokens: int = 16000, step: str = "label", retries: int = 3) -> dict:
        body = {
            "model": self.model,
            "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
            "response_format": {"type": "json_object"},
            "thinking": {"type": "enabled" if thinking else "disabled"},
            "max_tokens": max_tokens,
            "stream": False,
        }
        if not thinking:
            body["temperature"] = 0   # repeatable labels (ignored in thinking mode)
        elif effort:
            body["reasoning_effort"] = effort   # "low" keeps repair thinking short and cheap
        last_err = None
        for attempt in range(retries):
            try:
                async with self.sem:
                    r = await self.client.post(
                        f"{self.base}/chat/completions", json=body,
                        headers={"Authorization": f"Bearer {self.key}"},
                    )
                if r.status_code in (429, 500, 502, 503, 504):
                    last_err = f"HTTP {r.status_code}: {r.text[:200]}"
                    await asyncio.sleep(2 ** attempt * 2)
                    continue
                r.raise_for_status()
                data = r.json()
                self.usage.add(self.model, data.get("usage", {}), step)
                choice = data["choices"][0]
                content = (choice["message"].get("content") or "").strip()
                if choice.get("finish_reason") == "length":
                    last_err = "truncated (finish_reason=length)"
                    body["max_tokens"] = min(body["max_tokens"] * 2, 64000)
                    continue
                if not content:
                    last_err = "empty content"
                    continue
                return json.loads(content)
            except (httpx.HTTPError, json.JSONDecodeError, KeyError) as e:
                last_err = repr(e)
                await asyncio.sleep(2 ** attempt)
        raise RuntimeError(f"DeepSeek call failed after {retries} tries: {last_err}")

    async def close(self):
        await self.client.aclose()
