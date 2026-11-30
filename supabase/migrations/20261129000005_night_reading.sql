-- Night reading (Aa): off / on / evenings, extra dim, lower screen brightness. Additive.
alter table public.user_settings
  add column if not exists night_mode       smallint not null default 0 check (night_mode between 0 and 2),  -- 0 off · 1 on · 2 evenings
  add column if not exists night_dim        real     not null default 0.3 check (night_dim between 0 and 0.8),
  add column if not exists night_brightness boolean  not null default true;
