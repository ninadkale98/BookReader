-- "Previously…" / "Story so far" / People. Additive.
-- A book is digested lazily in sections (~12k characters, never across a chapter start), only as far as someone has
-- read; shared by every reader of the book. Written by the backend only.
create table if not exists public.book_digest (
  book_id    uuid not null references public.books(id) on delete cascade,
  block      int  not null,
  from_n     int  not null,
  to_n       int  not null,
  summary    text not null,
  people     jsonb not null default '[]',       -- [{name, who}]
  is_story   boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (book_id, block)
);
create table if not exists public.book_recaps (
  book_id    uuid not null references public.books(id) on delete cascade,
  block      int  not null,                     -- recap of everything up to the end of this section
  text       text not null,
  created_at timestamptz not null default now(),
  primary key (book_id, block)
);
alter table public.book_digest enable row level security;
alter table public.book_recaps enable row level security;
revoke all on public.book_digest, public.book_recaps from anon, authenticated;
grant all on public.book_digest, public.book_recaps to service_role;
