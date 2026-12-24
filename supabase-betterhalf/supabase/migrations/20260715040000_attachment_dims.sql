-- Store image/GIF pixel dimensions on the message so the chat can reserve the
-- exact bubble size before the media finishes loading — no layout jump or scroll
-- jitter as photos decode (iMessage/WhatsApp-style). Nullable + backward compatible:
-- older clients simply ignore these columns, and rows without them fall back to the
-- placeholder sizing.
alter table public.messages add column if not exists attachment_width  int;
alter table public.messages add column if not exists attachment_height int;
