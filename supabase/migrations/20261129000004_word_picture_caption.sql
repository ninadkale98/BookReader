-- Word card pictures explain themselves: "In the picture: … — that's what X means." Additive.
alter table public.word_cards add column if not exists image_caption text;
alter table public.word_cards add column if not exists image_scene text;
-- pictures made before captions existed are re-made (with a caption) the next time someone opens the word
update public.word_cards set image_path = null where image_caption is null and image_path is not null;
