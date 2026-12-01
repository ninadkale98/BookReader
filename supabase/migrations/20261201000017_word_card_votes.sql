-- Word cards are shared by everyone (one per word + language). Readers vote (user, 2026-12-01):
--   like    → the card is kept for good (liked = true) and always shown;
--   dislike → a card nobody liked is cleared (card = '{}'; the picture stays) and made again on the next request.
alter table public.word_cards
  add column if not exists liked boolean not null default false,
  add column if not exists likes int not null default 0,
  add column if not exists dislikes int not null default 0,
  add column if not exists remade int not null default 0;
