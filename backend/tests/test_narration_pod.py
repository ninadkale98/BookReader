"""Warm-GPU grace: the pod outlives an empty queue for POD_GRACE seconds, then is deleted."""
import asyncio
import time

from app import narration


class FakeSupa:
    def __init__(self, queued):
        self.queued = queued

    async def select(self, table, params):
        return [{"id": "j"}] if self.queued else []


def run(coro):
    return asyncio.run(coro)


def test_grace_then_delete(monkeypatch):
    deleted = []

    async def fake_delete(http, pod):
        deleted.append(pod)

    state = FakeSupa(queued=False)
    monkeypatch.setattr(narration, "Supabase", lambda: state)
    monkeypatch.setattr(narration, "_DB", None)
    monkeypatch.setattr(narration, "_CHECKED", (0.0, False))
    monkeypatch.setattr(narration, "delete_pod", fake_delete)
    monkeypatch.setattr(narration, "POD_GRACE", 300)
    narration._POD, narration._IDLE_AT = {"id": "p1", "base": "x", "price": 4.39}, None

    run(narration.release_pod())                       # queue empty → grace starts, pod kept
    assert narration._POD and narration._IDLE_AT and not deleted
    run(narration.release_pod())                       # still inside the grace
    assert narration._POD and not deleted

    narration._IDLE_AT = time.time() - 301             # grace over
    narration._CHECKED = (0.0, False)
    run(narration.release_pod())
    assert deleted == ["p1"] and narration._POD is None and narration._IDLE_AT is None


def test_queued_book_keeps_pod_and_force_deletes(monkeypatch):
    deleted = []

    async def fake_delete(http, pod):
        deleted.append(pod)

    monkeypatch.setattr(narration, "Supabase", lambda: FakeSupa(queued=True))
    monkeypatch.setattr(narration, "_DB", None)
    monkeypatch.setattr(narration, "_CHECKED", (0.0, False))
    monkeypatch.setattr(narration, "delete_pod", fake_delete)
    narration._POD, narration._IDLE_AT = {"id": "p2", "base": "x", "price": 4.39}, time.time() - 9999
    run(narration.release_pod())                       # a queued book wins over an expired grace
    assert narration._POD and not deleted
    run(narration.release_pod(force=True))             # a failing GPU is never kept
    assert deleted == ["p2"] and narration._POD is None


def test_subtle_style_softens(monkeypatch):
    monkeypatch.setattr(narration, "STYLE", "subtle")
    assert narration.soften("shouting, furious and desperate", "Kafuku", "[gasps]", "“Stop!”") == ("natural, understated", "")
    assert narration.soften("quietly tense", "narrator", "", "x") == ("calm, even storytelling, quietly tense", "")
    assert narration.soften("wry, amused", "Misaki", "[laughs]", "she laughed") == ("wry, amused, understated", "[laughs]")
    assert narration.soften("very angry but controlled", "Kafuku", "[pauses]", "x") == ("angry, controlled, understated", "[pauses]")
    monkeypatch.setattr(narration, "STYLE", "dramatic")
    assert narration.soften("shouting", "Kafuku", "[gasps]", "x") == ("shouting", "[gasps]")


class FakeQueue:
    def __init__(self, warm):
        self.warm, self.rpcs = warm, []

    async def select(self, table, params):
        return [{"id": "w"}] if self.warm and "pod_warm_until" in params else []

    async def rpc(self, name, args):
        self.rpcs.append(name)
        return []


def test_cold_worker_leaves_next_book_to_warm_gpu(monkeypatch):
    monkeypatch.setattr(narration, "enabled", lambda: True)
    narration._POD = None
    db = FakeQueue(warm=True)
    assert run(narration.run_once(db, "w2")) is False and db.rpcs == []      # another worker's GPU is warm
    db = FakeQueue(warm=False)
    assert run(narration.run_once(db, "w2")) is False and db.rpcs == ["claim_narration_job_v4"]
