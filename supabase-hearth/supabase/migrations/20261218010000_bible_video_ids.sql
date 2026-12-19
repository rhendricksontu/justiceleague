-- YouTube video id for each Bible Recap day, so Watch can play the exact video inside
-- the app. Filled once by the admin-only `bible-video-sync` Edge Function from The
-- Bible Recap channel's uploads (titles "Day 143 (2 Samuel 24, …)"). Null = fall back
-- to opening a YouTube search.
alter table public.bible_plan_days add column if not exists video_id text;
