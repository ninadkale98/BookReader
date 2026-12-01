-- The disliked text, so the next card is made to be clearly different and better.
alter table public.word_cards add column if not exists disliked_card jsonb;
