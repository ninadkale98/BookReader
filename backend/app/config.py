"""Settings from environment (.env in backend/ or the repo root)."""
from __future__ import annotations

import os
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

from dotenv import load_dotenv

_HERE = Path(__file__).resolve().parent
load_dotenv(_HERE.parent / ".env")          # backend/.env
load_dotenv(_HERE.parents[1] / ".env")      # repo-root .env (DeepSeek key), does not override


@dataclass(frozen=True)
class Settings:
    supabase_url: str
    supabase_secret_key: str
    daily_limit_usd: float
    max_pdf_mb: int
    worker_in_process: bool


@lru_cache
def settings() -> Settings:
    def env(name: str, default: str | None = None) -> str:
        v = os.environ.get(name, default)
        if v is None:
            raise RuntimeError(f"missing environment variable {name}")
        return v.split("#")[0].strip()

    return Settings(
        supabase_url=env("SUPABASE_URL").rstrip("/"),
        supabase_secret_key=env("SUPABASE_SECRET_KEY"),
        daily_limit_usd=float(env("DAILY_LIMIT_USD", "1.0")),
        max_pdf_mb=int(env("MAX_PDF_MB", "150")),
        worker_in_process=env("WORKER_IN_PROCESS", "1") == "1",
    )
