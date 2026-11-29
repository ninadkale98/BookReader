"""Fake Supabase for tests."""
from tests.test_worker import FakeDB


class DB(FakeDB):
    spent = 0.0
    async def rpc(self, fn, args): return self.spent
    async def user_from_token(self, tok): return {"id": tok, "email": None} if tok.startswith("user-") else None
    async def remove(self, b, p): self.files.pop(f"{b}/{p}", None)
    async def remove_prefix(self, b, p):
        for k in [k for k in self.files if k.startswith(f"{b}/{p}")]: self.files.pop(k)
    async def close(self): pass

