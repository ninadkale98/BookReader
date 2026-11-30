-- Night reading: the screen brightness to use while reading at night (instead of the minimum). Additive.
alter table public.user_settings
  add column if not exists night_screen real not null default 0.3 check (night_screen between 0 and 1);
