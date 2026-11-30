-- Word pronunciation audio (Vincent, HeyGen Voice Turbo): book-assets/words/audio/<word>.wav, shared. Additive.
update storage.buckets
   set allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp', 'audio/mp4', 'audio/mpeg', 'audio/aac', 'audio/wav']
 where id = 'book-assets';
