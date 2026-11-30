-- Words practice (swipe right = know it, left = still learning). Additive.
alter table public.saved_words
  add column if not exists known          int not null default 0,     -- times swiped "know it"
  add column if not exists learning       int not null default 0,     -- times swiped "still learning"
  add column if not exists last_practiced timestamptz;
