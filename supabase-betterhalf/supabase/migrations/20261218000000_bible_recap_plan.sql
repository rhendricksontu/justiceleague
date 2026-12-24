-- The Bible Recap: a chronological one-year Bible reading plan starting Jan 1, 2027,
-- with per-member check-offs, a group progress board (streak, % complete, days
-- behind), and daily push reminders. Scripture text (NASB 1995) is served by the
-- `bible-text` Edge Function from API.Bible and cached in bible_chapter_cache.

-- ---------------------------------------------------------------------------
-- Plan: one row per day. `chapters` are API.Bible chapter ids (e.g. GEN.1).
-- The seed at the bottom is generated from The Bible Recap's daily schedule and
-- covers all 1,189 chapters exactly once.
-- ---------------------------------------------------------------------------
create table if not exists public.bible_plan_days (
  day          int  primary key check (day between 1 and 366),
  reading_date date not null unique,
  passages     text not null,
  chapters     text[] not null
);

alter table public.bible_plan_days enable row level security;
create policy bible_plan_days_select on public.bible_plan_days
  for select to authenticated
  using (public.current_member_id() is not null);
revoke all on public.bible_plan_days from anon;
grant select on public.bible_plan_days to authenticated;

-- ---------------------------------------------------------------------------
-- Check-offs: a member marks a day's reading done. Any day may be checked (catch
-- up on missed days, or read ahead); unchecking deletes the row.
-- ---------------------------------------------------------------------------
create table if not exists public.bible_readings (
  member_id    uuid not null references public.members(id) on delete cascade,
  day          int  not null references public.bible_plan_days(day) on delete cascade,
  completed_at timestamptz not null default now(),
  primary key (member_id, day)
);

create index if not exists idx_bible_readings_day on public.bible_readings (day);

alter table public.bible_readings enable row level security;
-- Shared board: everyone sees everyone's progress (that's the accountability).
create policy bible_readings_select on public.bible_readings
  for select to authenticated
  using (public.current_member_id() is not null);
create policy bible_readings_insert on public.bible_readings
  for insert to authenticated
  with check (member_id = public.current_member_id());
create policy bible_readings_delete on public.bible_readings
  for delete to authenticated
  using (member_id = public.current_member_id());
revoke all on public.bible_readings from anon;
grant select, insert, delete on public.bible_readings to authenticated;

-- Realtime so the group board updates live as men check off.
alter publication supabase_realtime add table public.bible_readings;
alter table public.bible_readings replica identity full;

-- ---------------------------------------------------------------------------
-- Scripture cache (server-only). API.Bible allows caching but requires content be
-- refreshed at least every 30 days: the Edge Function re-fetches anything older
-- than 14 days, and a daily job deletes rows older than 25 days.
-- ---------------------------------------------------------------------------
create table if not exists public.bible_chapter_cache (
  bible_id   text not null,
  chapter_id text not null,
  reference  text,
  blocks     jsonb not null,
  copyright  text,
  fetched_at timestamptz not null default now(),
  primary key (bible_id, chapter_id)
);
alter table public.bible_chapter_cache enable row level security;   -- no policies: service role only
revoke all on public.bible_chapter_cache from anon, authenticated;

-- ---------------------------------------------------------------------------
-- Progress board: per active member, as of today (Central).
--   today_day   – plan day number for today (0 before Jan 1, 2027; 365 after)
--   completed   – days checked off in total
--   read_today  – today's reading is checked
--   days_behind – past plan days (before today) not yet checked — the catch-up
--                 count; today isn't "behind" until the day is over
--   streak      – consecutive checked days ending today (or yesterday, so the
--                 streak isn't shown as broken before today's reading is done)
-- ---------------------------------------------------------------------------
create or replace view public.v_bible_progress as
with t as (
  select
    (select count(*) from public.bible_plan_days
      where reading_date <= (now() at time zone 'America/Chicago')::date)::int as today_day,
    (select count(*) from public.bible_plan_days)::int as total_days
),
m as (
  select id, display_name, avatar from public.members where is_active
),
r as (
  select m.id as member_id,
         count(br.day)::int                                      as completed,
         count(br.day) filter (where br.day < t.today_day)::int  as done_before_today,
         bool_or(br.day = t.today_day)                           as read_today
  from m cross join t
  left join public.bible_readings br on br.member_id = m.id
  group by m.id
)
select m.id                         as member_id,
       m.display_name,
       m.avatar,
       t.today_day,
       t.total_days,
       r.completed,
       coalesce(r.read_today, false) as read_today,
       greatest(0, t.today_day - 1 - r.done_before_today) as days_behind,
       s.streak
from m
cross join t
join r on r.member_id = m.id
cross join lateral (
  select case when a.anchor <= 0 then 0
              else a.anchor - coalesce((
                select max(g) from generate_series(1, a.anchor) g
                where not exists (select 1 from public.bible_readings x
                                  where x.member_id = m.id and x.day = g)), 0)
         end as streak
  from (select case when coalesce(r.read_today, false) then t.today_day
                    else t.today_day - 1 end as anchor) a
) s;

revoke all on public.v_bible_progress from anon;
grant select on public.v_bible_progress to authenticated;

-- ---------------------------------------------------------------------------
-- Push reminders. Runs hourly and acts only at 6 AM / 7 PM Central, so the times
-- stay right across daylight saving. Pushes carry only the passage references —
-- API.Bible's terms don't allow sending copyrighted Scripture text in a push.
--   6 AM: everyone gets today's reading.
--   7 PM: a nudge to anyone who hasn't checked off today.
-- ---------------------------------------------------------------------------
create or replace function public.bible_push_tick()
returns void language plpgsql security definer set search_path = public
as $$
declare
  local_now timestamptz := now();
  hr        int := extract(hour from (local_now at time zone 'America/Chicago'));
  d         record;
  targets   uuid[];
begin
  if hr not in (6, 19) then return; end if;

  select day, passages into d
  from public.bible_plan_days
  where reading_date = (local_now at time zone 'America/Chicago')::date;
  if not found then return; end if;   -- outside the plan year

  if hr = 6 then
    select coalesce(array_agg(id), '{}') into targets from public.members where is_active;
    perform public.ping_push(jsonb_build_object(
      'kind', 'bible_morning', 'bible_day', d.day, 'passages', d.passages,
      'only_members', to_jsonb(targets)));
  else
    select coalesce(array_agg(m.id), '{}') into targets
    from public.members m
    where m.is_active
      and not exists (select 1 from public.bible_readings r
                      where r.member_id = m.id and r.day = d.day);
    if coalesce(array_length(targets, 1), 0) = 0 then return; end if;
    perform public.ping_push(jsonb_build_object(
      'kind', 'bible_nudge', 'bible_day', d.day, 'passages', d.passages,
      'only_members', to_jsonb(targets)));
  end if;
end;
$$;
revoke execute on function public.bible_push_tick() from public, anon, authenticated;

do $$ begin
  perform cron.unschedule('bible-push-tick');
exception when others then null;
end $$;
select cron.schedule('bible-push-tick', '0 * * * *', $cmd$ select public.bible_push_tick(); $cmd$);

do $$ begin
  perform cron.unschedule('bible-cache-prune');
exception when others then null;
end $$;
select cron.schedule('bible-cache-prune', '30 9 * * *',
  $cmd$ delete from public.bible_chapter_cache where fetched_at < now() - interval '25 days'; $cmd$);

-- ---------------------------------------------------------------------------
-- Tab badge: 1 if today's reading is still unchecked for the caller, else 0.
-- ---------------------------------------------------------------------------
create or replace function public.bible_outstanding_count()
returns int language sql stable security definer set search_path = public
as $$
  select case when exists (
    select 1 from public.bible_plan_days d
    where d.reading_date = (now() at time zone 'America/Chicago')::date
      and not exists (select 1 from public.bible_readings r
                      where r.member_id = public.current_member_id() and r.day = d.day)
  ) then 1 else 0 end;
$$;
revoke execute on function public.bible_outstanding_count() from public, anon;
grant execute on function public.bible_outstanding_count() to authenticated;

-- ---------------------------------------------------------------------------
-- Seed: The Bible Recap daily schedule for 2027.
-- ---------------------------------------------------------------------------
-- Generated from The Bible Recap's daily schedule (episode titles), Year 8 / Year 7.
insert into public.bible_plan_days (day, reading_date, passages, chapters) values
  (1, date '2027-01-01', 'Genesis 1-3', array['GEN.1','GEN.2','GEN.3']::text[]),
  (2, date '2027-01-02', 'Genesis 4-7', array['GEN.4','GEN.5','GEN.6','GEN.7']::text[]),
  (3, date '2027-01-03', 'Genesis 8-11', array['GEN.8','GEN.9','GEN.10','GEN.11']::text[]),
  (4, date '2027-01-04', 'Job 1-5', array['JOB.1','JOB.2','JOB.3','JOB.4','JOB.5']::text[]),
  (5, date '2027-01-05', 'Job 6-9', array['JOB.6','JOB.7','JOB.8','JOB.9']::text[]),
  (6, date '2027-01-06', 'Job 10-13', array['JOB.10','JOB.11','JOB.12','JOB.13']::text[]),
  (7, date '2027-01-07', 'Job 14-16', array['JOB.14','JOB.15','JOB.16']::text[]),
  (8, date '2027-01-08', 'Job 17-20', array['JOB.17','JOB.18','JOB.19','JOB.20']::text[]),
  (9, date '2027-01-09', 'Job 21-23', array['JOB.21','JOB.22','JOB.23']::text[]),
  (10, date '2027-01-10', 'Job 24-28', array['JOB.24','JOB.25','JOB.26','JOB.27','JOB.28']::text[]),
  (11, date '2027-01-11', 'Job 29-31', array['JOB.29','JOB.30','JOB.31']::text[]),
  (12, date '2027-01-12', 'Job 32-34', array['JOB.32','JOB.33','JOB.34']::text[]),
  (13, date '2027-01-13', 'Job 35-37', array['JOB.35','JOB.36','JOB.37']::text[]),
  (14, date '2027-01-14', 'Job 38-39', array['JOB.38','JOB.39']::text[]),
  (15, date '2027-01-15', 'Job 40-42', array['JOB.40','JOB.41','JOB.42']::text[]),
  (16, date '2027-01-16', 'Genesis 12-15', array['GEN.12','GEN.13','GEN.14','GEN.15']::text[]),
  (17, date '2027-01-17', 'Genesis 16-18', array['GEN.16','GEN.17','GEN.18']::text[]),
  (18, date '2027-01-18', 'Genesis 19-21', array['GEN.19','GEN.20','GEN.21']::text[]),
  (19, date '2027-01-19', 'Genesis 22-24', array['GEN.22','GEN.23','GEN.24']::text[]),
  (20, date '2027-01-20', 'Genesis 25-26', array['GEN.25','GEN.26']::text[]),
  (21, date '2027-01-21', 'Genesis 27-29', array['GEN.27','GEN.28','GEN.29']::text[]),
  (22, date '2027-01-22', 'Genesis 30-31', array['GEN.30','GEN.31']::text[]),
  (23, date '2027-01-23', 'Genesis 32-34', array['GEN.32','GEN.33','GEN.34']::text[]),
  (24, date '2027-01-24', 'Genesis 35-37', array['GEN.35','GEN.36','GEN.37']::text[]),
  (25, date '2027-01-25', 'Genesis 38-40', array['GEN.38','GEN.39','GEN.40']::text[]),
  (26, date '2027-01-26', 'Genesis 41-42', array['GEN.41','GEN.42']::text[]),
  (27, date '2027-01-27', 'Genesis 43-45', array['GEN.43','GEN.44','GEN.45']::text[]),
  (28, date '2027-01-28', 'Genesis 46-47', array['GEN.46','GEN.47']::text[]),
  (29, date '2027-01-29', 'Genesis 48-50', array['GEN.48','GEN.49','GEN.50']::text[]),
  (30, date '2027-01-30', 'Exodus 1-3', array['EXO.1','EXO.2','EXO.3']::text[]),
  (31, date '2027-01-31', 'Exodus 4-6', array['EXO.4','EXO.5','EXO.6']::text[]),
  (32, date '2027-02-01', 'Exodus 7-9', array['EXO.7','EXO.8','EXO.9']::text[]),
  (33, date '2027-02-02', 'Exodus 10-12', array['EXO.10','EXO.11','EXO.12']::text[]),
  (34, date '2027-02-03', 'Exodus 13-15', array['EXO.13','EXO.14','EXO.15']::text[]),
  (35, date '2027-02-04', 'Exodus 16-18', array['EXO.16','EXO.17','EXO.18']::text[]),
  (36, date '2027-02-05', 'Exodus 19-21', array['EXO.19','EXO.20','EXO.21']::text[]),
  (37, date '2027-02-06', 'Exodus 22-24', array['EXO.22','EXO.23','EXO.24']::text[]),
  (38, date '2027-02-07', 'Exodus 25-27', array['EXO.25','EXO.26','EXO.27']::text[]),
  (39, date '2027-02-08', 'Exodus 28-29', array['EXO.28','EXO.29']::text[]),
  (40, date '2027-02-09', 'Exodus 30-32', array['EXO.30','EXO.31','EXO.32']::text[]),
  (41, date '2027-02-10', 'Exodus 33-35', array['EXO.33','EXO.34','EXO.35']::text[]),
  (42, date '2027-02-11', 'Exodus 36-38', array['EXO.36','EXO.37','EXO.38']::text[]),
  (43, date '2027-02-12', 'Exodus 39-40', array['EXO.39','EXO.40']::text[]),
  (44, date '2027-02-13', 'Leviticus 1-4', array['LEV.1','LEV.2','LEV.3','LEV.4']::text[]),
  (45, date '2027-02-14', 'Leviticus 5-7', array['LEV.5','LEV.6','LEV.7']::text[]),
  (46, date '2027-02-15', 'Leviticus 8-10', array['LEV.8','LEV.9','LEV.10']::text[]),
  (47, date '2027-02-16', 'Leviticus 11-13', array['LEV.11','LEV.12','LEV.13']::text[]),
  (48, date '2027-02-17', 'Leviticus 14-15', array['LEV.14','LEV.15']::text[]),
  (49, date '2027-02-18', 'Leviticus 16-18', array['LEV.16','LEV.17','LEV.18']::text[]),
  (50, date '2027-02-19', 'Leviticus 19-21', array['LEV.19','LEV.20','LEV.21']::text[]),
  (51, date '2027-02-20', 'Leviticus 22-23', array['LEV.22','LEV.23']::text[]),
  (52, date '2027-02-21', 'Leviticus 24-25', array['LEV.24','LEV.25']::text[]),
  (53, date '2027-02-22', 'Leviticus 26-27', array['LEV.26','LEV.27']::text[]),
  (54, date '2027-02-23', 'Numbers 1-2', array['NUM.1','NUM.2']::text[]),
  (55, date '2027-02-24', 'Numbers 3-4', array['NUM.3','NUM.4']::text[]),
  (56, date '2027-02-25', 'Numbers 5-6', array['NUM.5','NUM.6']::text[]),
  (57, date '2027-02-26', 'Numbers 7', array['NUM.7']::text[]),
  (58, date '2027-02-27', 'Numbers 8-10', array['NUM.8','NUM.9','NUM.10']::text[]),
  (59, date '2027-02-28', 'Numbers 11-13', array['NUM.11','NUM.12','NUM.13']::text[]),
  (60, date '2027-03-01', 'Numbers 14-15, Psalm 90', array['NUM.14','NUM.15','PSA.90']::text[]),
  (61, date '2027-03-02', 'Numbers 16-17', array['NUM.16','NUM.17']::text[]),
  (62, date '2027-03-03', 'Numbers 18-20', array['NUM.18','NUM.19','NUM.20']::text[]),
  (63, date '2027-03-04', 'Numbers 21-22', array['NUM.21','NUM.22']::text[]),
  (64, date '2027-03-05', 'Numbers 23-25', array['NUM.23','NUM.24','NUM.25']::text[]),
  (65, date '2027-03-06', 'Numbers 26-27', array['NUM.26','NUM.27']::text[]),
  (66, date '2027-03-07', 'Numbers 28-30', array['NUM.28','NUM.29','NUM.30']::text[]),
  (67, date '2027-03-08', 'Numbers 31-32', array['NUM.31','NUM.32']::text[]),
  (68, date '2027-03-09', 'Numbers 33-34', array['NUM.33','NUM.34']::text[]),
  (69, date '2027-03-10', 'Numbers 35-36', array['NUM.35','NUM.36']::text[]),
  (70, date '2027-03-11', 'Deuteronomy 1-2', array['DEU.1','DEU.2']::text[]),
  (71, date '2027-03-12', 'Deuteronomy 3-4', array['DEU.3','DEU.4']::text[]),
  (72, date '2027-03-13', 'Deuteronomy 5-7', array['DEU.5','DEU.6','DEU.7']::text[]),
  (73, date '2027-03-14', 'Deuteronomy 8-10', array['DEU.8','DEU.9','DEU.10']::text[]),
  (74, date '2027-03-15', 'Deuteronomy 11-13', array['DEU.11','DEU.12','DEU.13']::text[]),
  (75, date '2027-03-16', 'Deuteronomy 14-16', array['DEU.14','DEU.15','DEU.16']::text[]),
  (76, date '2027-03-17', 'Deuteronomy 17-20', array['DEU.17','DEU.18','DEU.19','DEU.20']::text[]),
  (77, date '2027-03-18', 'Deuteronomy 21-23', array['DEU.21','DEU.22','DEU.23']::text[]),
  (78, date '2027-03-19', 'Deuteronomy 24-27', array['DEU.24','DEU.25','DEU.26','DEU.27']::text[]),
  (79, date '2027-03-20', 'Deuteronomy 28-29', array['DEU.28','DEU.29']::text[]),
  (80, date '2027-03-21', 'Deuteronomy 30-31', array['DEU.30','DEU.31']::text[]),
  (81, date '2027-03-22', 'Deuteronomy 32-34, Psalm 91', array['DEU.32','DEU.33','DEU.34','PSA.91']::text[]),
  (82, date '2027-03-23', 'Joshua 1-4', array['JOS.1','JOS.2','JOS.3','JOS.4']::text[]),
  (83, date '2027-03-24', 'Joshua 5-8', array['JOS.5','JOS.6','JOS.7','JOS.8']::text[]),
  (84, date '2027-03-25', 'Joshua 9-11', array['JOS.9','JOS.10','JOS.11']::text[]),
  (85, date '2027-03-26', 'Joshua 12-15', array['JOS.12','JOS.13','JOS.14','JOS.15']::text[]),
  (86, date '2027-03-27', 'Joshua 16-18', array['JOS.16','JOS.17','JOS.18']::text[]),
  (87, date '2027-03-28', 'Joshua 19-21', array['JOS.19','JOS.20','JOS.21']::text[]),
  (88, date '2027-03-29', 'Joshua 22-24', array['JOS.22','JOS.23','JOS.24']::text[]),
  (89, date '2027-03-30', 'Judges 1-2', array['JDG.1','JDG.2']::text[]),
  (90, date '2027-03-31', 'Judges 3-5', array['JDG.3','JDG.4','JDG.5']::text[]),
  (91, date '2027-04-01', 'Judges 6-7', array['JDG.6','JDG.7']::text[]),
  (92, date '2027-04-02', 'Judges 8-9', array['JDG.8','JDG.9']::text[]),
  (93, date '2027-04-03', 'Judges 10-12', array['JDG.10','JDG.11','JDG.12']::text[]),
  (94, date '2027-04-04', 'Judges 13-15', array['JDG.13','JDG.14','JDG.15']::text[]),
  (95, date '2027-04-05', 'Judges 16-18', array['JDG.16','JDG.17','JDG.18']::text[]),
  (96, date '2027-04-06', 'Judges 19-21', array['JDG.19','JDG.20','JDG.21']::text[]),
  (97, date '2027-04-07', 'Ruth 1-4', array['RUT.1','RUT.2','RUT.3','RUT.4']::text[]),
  (98, date '2027-04-08', '1 Samuel 1-3', array['1SA.1','1SA.2','1SA.3']::text[]),
  (99, date '2027-04-09', '1 Samuel 4-8', array['1SA.4','1SA.5','1SA.6','1SA.7','1SA.8']::text[]),
  (100, date '2027-04-10', '1 Samuel 9-12', array['1SA.9','1SA.10','1SA.11','1SA.12']::text[]),
  (101, date '2027-04-11', '1 Samuel 13-14', array['1SA.13','1SA.14']::text[]),
  (102, date '2027-04-12', '1 Samuel 15-17', array['1SA.15','1SA.16','1SA.17']::text[]),
  (103, date '2027-04-13', '1 Samuel 18-20, Psalm 11, Psalm 59', array['1SA.18','1SA.19','1SA.20','PSA.11','PSA.59']::text[]),
  (104, date '2027-04-14', '1 Samuel 21-24', array['1SA.21','1SA.22','1SA.23','1SA.24']::text[]),
  (105, date '2027-04-15', 'Psalm 7, 27, 31, 34, 52', array['PSA.7','PSA.27','PSA.31','PSA.34','PSA.52']::text[]),
  (106, date '2027-04-16', 'Psalm 56, 120, 140-142', array['PSA.56','PSA.120','PSA.140','PSA.141','PSA.142']::text[]),
  (107, date '2027-04-17', '1 Samuel 25-27', array['1SA.25','1SA.26','1SA.27']::text[]),
  (108, date '2027-04-18', 'Psalm 17, 35, 54, 63', array['PSA.17','PSA.35','PSA.54','PSA.63']::text[]),
  (109, date '2027-04-19', '1 Samuel 28-31, Psalm 18', array['1SA.28','1SA.29','1SA.30','1SA.31','PSA.18']::text[]),
  (110, date '2027-04-20', 'Psalm 121, 123-125, 128-130', array['PSA.121','PSA.123','PSA.124','PSA.125','PSA.128','PSA.129','PSA.130']::text[]),
  (111, date '2027-04-21', '2 Samuel 1-4', array['2SA.1','2SA.2','2SA.3','2SA.4']::text[]),
  (112, date '2027-04-22', 'Psalm 6, 8-10, 14, 16, 19, 21', array['PSA.6','PSA.8','PSA.9','PSA.10','PSA.14','PSA.16','PSA.19','PSA.21']::text[]),
  (113, date '2027-04-23', '1 Chronicles 1-2', array['1CH.1','1CH.2']::text[]),
  (114, date '2027-04-24', 'Psalm 43-45, 49, 84-85, 87', array['PSA.43','PSA.44','PSA.45','PSA.49','PSA.84','PSA.85','PSA.87']::text[]),
  (115, date '2027-04-25', '1 Chronicles 3-5', array['1CH.3','1CH.4','1CH.5']::text[]),
  (116, date '2027-04-26', 'Psalm 73, 77-78', array['PSA.73','PSA.77','PSA.78']::text[]),
  (117, date '2027-04-27', '1 Chronicles 6', array['1CH.6']::text[]),
  (118, date '2027-04-28', 'Psalm 81, 88, 92-93', array['PSA.81','PSA.88','PSA.92','PSA.93']::text[]),
  (119, date '2027-04-29', '1 Chronicles 7-10', array['1CH.7','1CH.8','1CH.9','1CH.10']::text[]),
  (120, date '2027-04-30', 'Psalm 102-104', array['PSA.102','PSA.103','PSA.104']::text[]),
  (121, date '2027-05-01', '2 Samuel 5, 1 Chronicles 11-12', array['2SA.5','1CH.11','1CH.12']::text[]),
  (122, date '2027-05-02', 'Psalm 133', array['PSA.133']::text[]),
  (123, date '2027-05-03', 'Psalm 106-107', array['PSA.106','PSA.107']::text[]),
  (124, date '2027-05-04', '1 Chronicles 13-16', array['1CH.13','1CH.14','1CH.15','1CH.16']::text[]),
  (125, date '2027-05-05', 'Psalm 1-2, 15, 22-24, 47, 68', array['PSA.1','PSA.2','PSA.15','PSA.22','PSA.23','PSA.24','PSA.47','PSA.68']::text[]),
  (126, date '2027-05-06', 'Psalm 89, 96, 100-101, 105, 132', array['PSA.89','PSA.96','PSA.100','PSA.101','PSA.105','PSA.132']::text[]),
  (127, date '2027-05-07', '2 Samuel 6-7, 1 Chronicles 17', array['2SA.6','2SA.7','1CH.17']::text[]),
  (128, date '2027-05-08', 'Psalm 25, 29, 33, 36, 39', array['PSA.25','PSA.29','PSA.33','PSA.36','PSA.39']::text[]),
  (129, date '2027-05-09', '2 Samuel 8-9, 1 Chronicles 18', array['2SA.8','2SA.9','1CH.18']::text[]),
  (130, date '2027-05-10', 'Psalm 50, 53, 60, 75', array['PSA.50','PSA.53','PSA.60','PSA.75']::text[]),
  (131, date '2027-05-11', '2 Samuel 10, 1 Chronicles 19, Psalm 20', array['2SA.10','1CH.19','PSA.20']::text[]),
  (132, date '2027-05-12', 'Psalm 65-67, 69, 70', array['PSA.65','PSA.66','PSA.67','PSA.69','PSA.70']::text[]),
  (133, date '2027-05-13', '2 Samuel 11-12, 1 Chronicles 20', array['2SA.11','2SA.12','1CH.20']::text[]),
  (134, date '2027-05-14', 'Psalm 32, 51, 86, 122', array['PSA.32','PSA.51','PSA.86','PSA.122']::text[]),
  (135, date '2027-05-15', '2 Samuel 13-15', array['2SA.13','2SA.14','2SA.15']::text[]),
  (136, date '2027-05-16', 'Psalm 3-4, 12-13, 28, 55', array['PSA.3','PSA.4','PSA.12','PSA.13','PSA.28','PSA.55']::text[]),
  (137, date '2027-05-17', '2 Samuel 16-18', array['2SA.16','2SA.17','2SA.18']::text[]),
  (138, date '2027-05-18', 'Psalm 26, 40, 58, 61-62, 64', array['PSA.26','PSA.40','PSA.58','PSA.61','PSA.62','PSA.64']::text[]),
  (139, date '2027-05-19', '2 Samuel 19-21', array['2SA.19','2SA.20','2SA.21']::text[]),
  (140, date '2027-05-20', 'Psalm 5, 38, 41-42', array['PSA.5','PSA.38','PSA.41','PSA.42']::text[]),
  (141, date '2027-05-21', '2 Samuel 22-23, Psalm 57', array['2SA.22','2SA.23','PSA.57']::text[]),
  (142, date '2027-05-22', 'Psalm 95, 97-99', array['PSA.95','PSA.97','PSA.98','PSA.99']::text[]),
  (143, date '2027-05-23', '2 Samuel 24, 1 Chronicles 21-22, Psalm 30', array['2SA.24','1CH.21','1CH.22','PSA.30']::text[]),
  (144, date '2027-05-24', 'Psalm 108-110', array['PSA.108','PSA.109','PSA.110']::text[]),
  (145, date '2027-05-25', '1 Chronicles 23-25', array['1CH.23','1CH.24','1CH.25']::text[]),
  (146, date '2027-05-26', 'Psalm 131, 138-139, 143-145', array['PSA.131','PSA.138','PSA.139','PSA.143','PSA.144','PSA.145']::text[]),
  (147, date '2027-05-27', '1 Chronicles 26-29, Psalm 127', array['1CH.26','1CH.27','1CH.28','1CH.29','PSA.127']::text[]),
  (148, date '2027-05-28', 'Psalm 111-118', array['PSA.111','PSA.112','PSA.113','PSA.114','PSA.115','PSA.116','PSA.117','PSA.118']::text[]),
  (149, date '2027-05-29', '1 Kings 1-2, Psalm 37, 71, 94', array['1KI.1','1KI.2','PSA.37','PSA.71','PSA.94']::text[]),
  (150, date '2027-05-30', 'Psalm 119', array['PSA.119']::text[]),
  (151, date '2027-05-31', '1 Kings 3-4', array['1KI.3','1KI.4']::text[]),
  (152, date '2027-06-01', '2 Chronicles 1, Psalm 72', array['2CH.1','PSA.72']::text[]),
  (153, date '2027-06-02', 'Song of Solomon 1-8', array['SNG.1','SNG.2','SNG.3','SNG.4','SNG.5','SNG.6','SNG.7','SNG.8']::text[]),
  (154, date '2027-06-03', 'Proverbs 1-3', array['PRO.1','PRO.2','PRO.3']::text[]),
  (155, date '2027-06-04', 'Proverbs 4-6', array['PRO.4','PRO.5','PRO.6']::text[]),
  (156, date '2027-06-05', 'Proverbs 7-9', array['PRO.7','PRO.8','PRO.9']::text[]),
  (157, date '2027-06-06', 'Proverbs 10-12', array['PRO.10','PRO.11','PRO.12']::text[]),
  (158, date '2027-06-07', 'Proverbs 13-15', array['PRO.13','PRO.14','PRO.15']::text[]),
  (159, date '2027-06-08', 'Proverbs 16-18', array['PRO.16','PRO.17','PRO.18']::text[]),
  (160, date '2027-06-09', 'Proverbs 19-21', array['PRO.19','PRO.20','PRO.21']::text[]),
  (161, date '2027-06-10', 'Proverbs 22-24', array['PRO.22','PRO.23','PRO.24']::text[]),
  (162, date '2027-06-11', '1 Kings 5-6, 2 Chronicles 2-3', array['1KI.5','1KI.6','2CH.2','2CH.3']::text[]),
  (163, date '2027-06-12', '1 Kings 7, 2 Chronicles 4', array['1KI.7','2CH.4']::text[]),
  (164, date '2027-06-13', '1 Kings 8, 2 Chronicles 5', array['1KI.8','2CH.5']::text[]),
  (165, date '2027-06-14', '2 Chronicles 6-7, Psalm 136', array['2CH.6','2CH.7','PSA.136']::text[]),
  (166, date '2027-06-15', 'Psalm 134, 146-150', array['PSA.134','PSA.146','PSA.147','PSA.148','PSA.149','PSA.150']::text[]),
  (167, date '2027-06-16', '1 Kings 9, 2 Chronicles 8', array['1KI.9','2CH.8']::text[]),
  (168, date '2027-06-17', 'Proverbs 25-26', array['PRO.25','PRO.26']::text[]),
  (169, date '2027-06-18', 'Proverbs 27-29', array['PRO.27','PRO.28','PRO.29']::text[]),
  (170, date '2027-06-19', 'Ecclesiastes 1-6', array['ECC.1','ECC.2','ECC.3','ECC.4','ECC.5','ECC.6']::text[]),
  (171, date '2027-06-20', 'Ecclesiastes 7-12', array['ECC.7','ECC.8','ECC.9','ECC.10','ECC.11','ECC.12']::text[]),
  (172, date '2027-06-21', '1 Kings 10-11, 2 Chronicles 9', array['1KI.10','1KI.11','2CH.9']::text[]),
  (173, date '2027-06-22', 'Proverbs 30-31', array['PRO.30','PRO.31']::text[]),
  (174, date '2027-06-23', '1 Kings 12-14', array['1KI.12','1KI.13','1KI.14']::text[]),
  (175, date '2027-06-24', '2 Chronicles 10-12', array['2CH.10','2CH.11','2CH.12']::text[]),
  (176, date '2027-06-25', '1 Kings 15, 2 Chronicles 13-16', array['1KI.15','2CH.13','2CH.14','2CH.15','2CH.16']::text[]),
  (177, date '2027-06-26', '1 Kings 16, 2 Chronicles 17', array['1KI.16','2CH.17']::text[]),
  (178, date '2027-06-27', '1 Kings 17-19', array['1KI.17','1KI.18','1KI.19']::text[]),
  (179, date '2027-06-28', '1 Kings 20-21', array['1KI.20','1KI.21']::text[]),
  (180, date '2027-06-29', '1 Kings 22, 2 Chronicles 18', array['1KI.22','2CH.18']::text[]),
  (181, date '2027-06-30', '2 Chronicles 19-23', array['2CH.19','2CH.20','2CH.21','2CH.22','2CH.23']::text[]),
  (182, date '2027-07-01', 'Obadiah 1, Psalm 82-83', array['OBA.1','PSA.82','PSA.83']::text[]),
  (183, date '2027-07-02', '2 Kings 1-4', array['2KI.1','2KI.2','2KI.3','2KI.4']::text[]),
  (184, date '2027-07-03', '2 Kings 5-8', array['2KI.5','2KI.6','2KI.7','2KI.8']::text[]),
  (185, date '2027-07-04', '2 Kings 9-11', array['2KI.9','2KI.10','2KI.11']::text[]),
  (186, date '2027-07-05', '2 Kings 12-13, 2 Chronicles 24', array['2KI.12','2KI.13','2CH.24']::text[]),
  (187, date '2027-07-06', '2 Kings 14, 2 Chronicles 25', array['2KI.14','2CH.25']::text[]),
  (188, date '2027-07-07', 'Jonah 1-4', array['JON.1','JON.2','JON.3','JON.4']::text[]),
  (189, date '2027-07-08', '2 Kings 15, 2 Chronicles 26', array['2KI.15','2CH.26']::text[]),
  (190, date '2027-07-09', 'Isaiah 1-4', array['ISA.1','ISA.2','ISA.3','ISA.4']::text[]),
  (191, date '2027-07-10', 'Isaiah 5-8', array['ISA.5','ISA.6','ISA.7','ISA.8']::text[]),
  (192, date '2027-07-11', 'Amos 1-5', array['AMO.1','AMO.2','AMO.3','AMO.4','AMO.5']::text[]),
  (193, date '2027-07-12', 'Amos 6-9', array['AMO.6','AMO.7','AMO.8','AMO.9']::text[]),
  (194, date '2027-07-13', '2 Chronicles 27, Isaiah 9-12', array['2CH.27','ISA.9','ISA.10','ISA.11','ISA.12']::text[]),
  (195, date '2027-07-14', 'Micah 1-7', array['MIC.1','MIC.2','MIC.3','MIC.4','MIC.5','MIC.6','MIC.7']::text[]),
  (196, date '2027-07-15', '2 Chronicles 28, 2 Kings 16-17', array['2CH.28','2KI.16','2KI.17']::text[]),
  (197, date '2027-07-16', 'Isaiah 13-17', array['ISA.13','ISA.14','ISA.15','ISA.16','ISA.17']::text[]),
  (198, date '2027-07-17', 'Isaiah 18-22', array['ISA.18','ISA.19','ISA.20','ISA.21','ISA.22']::text[]),
  (199, date '2027-07-18', 'Isaiah 23-27', array['ISA.23','ISA.24','ISA.25','ISA.26','ISA.27']::text[]),
  (200, date '2027-07-19', '2 Kings 18, 2 Chronicles 29-31, Psalm 48', array['2KI.18','2CH.29','2CH.30','2CH.31','PSA.48']::text[]),
  (201, date '2027-07-20', 'Hosea 1-7', array['HOS.1','HOS.2','HOS.3','HOS.4','HOS.5','HOS.6','HOS.7']::text[]),
  (202, date '2027-07-21', 'Hosea 8-14', array['HOS.8','HOS.9','HOS.10','HOS.11','HOS.12','HOS.13','HOS.14']::text[]),
  (203, date '2027-07-22', 'Isaiah 28-30', array['ISA.28','ISA.29','ISA.30']::text[]),
  (204, date '2027-07-23', 'Isaiah 31-34', array['ISA.31','ISA.32','ISA.33','ISA.34']::text[]),
  (205, date '2027-07-24', 'Isaiah 35-36', array['ISA.35','ISA.36']::text[]),
  (206, date '2027-07-25', 'Isaiah 37-39, Psalm 76', array['ISA.37','ISA.38','ISA.39','PSA.76']::text[]),
  (207, date '2027-07-26', 'Isaiah 40-43', array['ISA.40','ISA.41','ISA.42','ISA.43']::text[]),
  (208, date '2027-07-27', 'Isaiah 44-48', array['ISA.44','ISA.45','ISA.46','ISA.47','ISA.48']::text[]),
  (209, date '2027-07-28', '2 Kings 19, Psalm 46, 80, 135', array['2KI.19','PSA.46','PSA.80','PSA.135']::text[]),
  (210, date '2027-07-29', 'Isaiah 49-53', array['ISA.49','ISA.50','ISA.51','ISA.52','ISA.53']::text[]),
  (211, date '2027-07-30', 'Isaiah 54-58', array['ISA.54','ISA.55','ISA.56','ISA.57','ISA.58']::text[]),
  (212, date '2027-07-31', 'Isaiah 59-63', array['ISA.59','ISA.60','ISA.61','ISA.62','ISA.63']::text[]),
  (213, date '2027-08-01', 'Isaiah 64-66', array['ISA.64','ISA.65','ISA.66']::text[]),
  (214, date '2027-08-02', '2 Kings 20-21', array['2KI.20','2KI.21']::text[]),
  (215, date '2027-08-03', '2 Chronicles 32-33', array['2CH.32','2CH.33']::text[]),
  (216, date '2027-08-04', 'Nahum 1-3', array['NAM.1','NAM.2','NAM.3']::text[]),
  (217, date '2027-08-05', '2 Kings 22-23, 2 Chronicles 34-35', array['2KI.22','2KI.23','2CH.34','2CH.35']::text[]),
  (218, date '2027-08-06', 'Zephaniah 1-3', array['ZEP.1','ZEP.2','ZEP.3']::text[]),
  (219, date '2027-08-07', 'Jeremiah 1-3', array['JER.1','JER.2','JER.3']::text[]),
  (220, date '2027-08-08', 'Jeremiah 4-6', array['JER.4','JER.5','JER.6']::text[]),
  (221, date '2027-08-09', 'Jeremiah 7-9', array['JER.7','JER.8','JER.9']::text[]),
  (222, date '2027-08-10', 'Jeremiah 10-13', array['JER.10','JER.11','JER.12','JER.13']::text[]),
  (223, date '2027-08-11', 'Jeremiah 14-17', array['JER.14','JER.15','JER.16','JER.17']::text[]),
  (224, date '2027-08-12', 'Jeremiah 18-22', array['JER.18','JER.19','JER.20','JER.21','JER.22']::text[]),
  (225, date '2027-08-13', 'Jeremiah 23-25', array['JER.23','JER.24','JER.25']::text[]),
  (226, date '2027-08-14', 'Jeremiah 26-29', array['JER.26','JER.27','JER.28','JER.29']::text[]),
  (227, date '2027-08-15', 'Jeremiah 30-31', array['JER.30','JER.31']::text[]),
  (228, date '2027-08-16', 'Jeremiah 32-34', array['JER.32','JER.33','JER.34']::text[]),
  (229, date '2027-08-17', 'Jeremiah 35-37', array['JER.35','JER.36','JER.37']::text[]),
  (230, date '2027-08-18', 'Jeremiah 38-40, Psalm 74, 79', array['JER.38','JER.39','JER.40','PSA.74','PSA.79']::text[]),
  (231, date '2027-08-19', '2 Kings 24-25, 2 Chronicles 36', array['2KI.24','2KI.25','2CH.36']::text[]),
  (232, date '2027-08-20', 'Habakkuk 1-3', array['HAB.1','HAB.2','HAB.3']::text[]),
  (233, date '2027-08-21', 'Jeremiah 41-45', array['JER.41','JER.42','JER.43','JER.44','JER.45']::text[]),
  (234, date '2027-08-22', 'Jeremiah 46-48', array['JER.46','JER.47','JER.48']::text[]),
  (235, date '2027-08-23', 'Jeremiah 49-50', array['JER.49','JER.50']::text[]),
  (236, date '2027-08-24', 'Jeremiah 51-52', array['JER.51','JER.52']::text[]),
  (237, date '2027-08-25', 'Lamentations 1-2', array['LAM.1','LAM.2']::text[]),
  (238, date '2027-08-26', 'Lamentations 3-5', array['LAM.3','LAM.4','LAM.5']::text[]),
  (239, date '2027-08-27', 'Ezekiel 1-4', array['EZK.1','EZK.2','EZK.3','EZK.4']::text[]),
  (240, date '2027-08-28', 'Ezekiel 5-8', array['EZK.5','EZK.6','EZK.7','EZK.8']::text[]),
  (241, date '2027-08-29', 'Ezekiel 9-12', array['EZK.9','EZK.10','EZK.11','EZK.12']::text[]),
  (242, date '2027-08-30', 'Ezekiel 13-15', array['EZK.13','EZK.14','EZK.15']::text[]),
  (243, date '2027-08-31', 'Ezekiel 16-17', array['EZK.16','EZK.17']::text[]),
  (244, date '2027-09-01', 'Ezekiel 18-20', array['EZK.18','EZK.19','EZK.20']::text[]),
  (245, date '2027-09-02', 'Ezekiel 21-22', array['EZK.21','EZK.22']::text[]),
  (246, date '2027-09-03', 'Ezekiel 23-24', array['EZK.23','EZK.24']::text[]),
  (247, date '2027-09-04', 'Ezekiel 25-27', array['EZK.25','EZK.26','EZK.27']::text[]),
  (248, date '2027-09-05', 'Ezekiel 28-30', array['EZK.28','EZK.29','EZK.30']::text[]),
  (249, date '2027-09-06', 'Ezekiel 31-33', array['EZK.31','EZK.32','EZK.33']::text[]),
  (250, date '2027-09-07', 'Ezekiel 34-36', array['EZK.34','EZK.35','EZK.36']::text[]),
  (251, date '2027-09-08', 'Ezekiel 37-39', array['EZK.37','EZK.38','EZK.39']::text[]),
  (252, date '2027-09-09', 'Ezekiel 40-42', array['EZK.40','EZK.41','EZK.42']::text[]),
  (253, date '2027-09-10', 'Ezekiel 43-45', array['EZK.43','EZK.44','EZK.45']::text[]),
  (254, date '2027-09-11', 'Ezekiel 46-48', array['EZK.46','EZK.47','EZK.48']::text[]),
  (255, date '2027-09-12', 'Joel 1-3', array['JOL.1','JOL.2','JOL.3']::text[]),
  (256, date '2027-09-13', 'Daniel 1-3', array['DAN.1','DAN.2','DAN.3']::text[]),
  (257, date '2027-09-14', 'Daniel 4-6', array['DAN.4','DAN.5','DAN.6']::text[]),
  (258, date '2027-09-15', 'Daniel 7-9', array['DAN.7','DAN.8','DAN.9']::text[]),
  (259, date '2027-09-16', 'Daniel 10-12', array['DAN.10','DAN.11','DAN.12']::text[]),
  (260, date '2027-09-17', 'Ezra 1-3', array['EZR.1','EZR.2','EZR.3']::text[]),
  (261, date '2027-09-18', 'Ezra 4-6, Psalm 137', array['EZR.4','EZR.5','EZR.6','PSA.137']::text[]),
  (262, date '2027-09-19', 'Haggai 1-2', array['HAG.1','HAG.2']::text[]),
  (263, date '2027-09-20', 'Zechariah 1-4', array['ZEC.1','ZEC.2','ZEC.3','ZEC.4']::text[]),
  (264, date '2027-09-21', 'Zechariah 5-9', array['ZEC.5','ZEC.6','ZEC.7','ZEC.8','ZEC.9']::text[]),
  (265, date '2027-09-22', 'Zechariah 10-14', array['ZEC.10','ZEC.11','ZEC.12','ZEC.13','ZEC.14']::text[]),
  (266, date '2027-09-23', 'Esther 1-5', array['EST.1','EST.2','EST.3','EST.4','EST.5']::text[]),
  (267, date '2027-09-24', 'Esther 6-10', array['EST.6','EST.7','EST.8','EST.9','EST.10']::text[]),
  (268, date '2027-09-25', 'Ezra 7-10', array['EZR.7','EZR.8','EZR.9','EZR.10']::text[]),
  (269, date '2027-09-26', 'Nehemiah 1-5', array['NEH.1','NEH.2','NEH.3','NEH.4','NEH.5']::text[]),
  (270, date '2027-09-27', 'Nehemiah 6-7', array['NEH.6','NEH.7']::text[]),
  (271, date '2027-09-28', 'Nehemiah 8-10', array['NEH.8','NEH.9','NEH.10']::text[]),
  (272, date '2027-09-29', 'Nehemiah 11-13, Psalm 126', array['NEH.11','NEH.12','NEH.13','PSA.126']::text[]),
  (273, date '2027-09-30', 'Malachi 1-4', array['MAL.1','MAL.2','MAL.3','MAL.4']::text[]),
  (274, date '2027-10-01', 'Luke 1, John 1', array['LUK.1','JHN.1']::text[]),
  (275, date '2027-10-02', 'Matthew 1, Luke 2', array['MAT.1','LUK.2']::text[]),
  (276, date '2027-10-03', 'Matthew 2', array['MAT.2']::text[]),
  (277, date '2027-10-04', 'Matthew 3, Mark 1, Luke 3', array['MAT.3','MRK.1','LUK.3']::text[]),
  (278, date '2027-10-05', 'Matthew 4, Luke 4-5', array['MAT.4','LUK.4','LUK.5']::text[]),
  (279, date '2027-10-06', 'John 2-4', array['JHN.2','JHN.3','JHN.4']::text[]),
  (280, date '2027-10-07', 'Matthew 8, Mark 2', array['MAT.8','MRK.2']::text[]),
  (281, date '2027-10-08', 'John 5', array['JHN.5']::text[]),
  (282, date '2027-10-09', 'Matthew 12, Mark 3, Luke 6', array['MAT.12','MRK.3','LUK.6']::text[]),
  (283, date '2027-10-10', 'Matthew 5-7', array['MAT.5','MAT.6','MAT.7']::text[]),
  (284, date '2027-10-11', 'Matthew 9, Luke 7', array['MAT.9','LUK.7']::text[]),
  (285, date '2027-10-12', 'Matthew 11', array['MAT.11']::text[]),
  (286, date '2027-10-13', 'Luke 11', array['LUK.11']::text[]),
  (287, date '2027-10-14', 'Matthew 13, Luke 8', array['MAT.13','LUK.8']::text[]),
  (288, date '2027-10-15', 'Mark 4-5', array['MRK.4','MRK.5']::text[]),
  (289, date '2027-10-16', 'Matthew 10', array['MAT.10']::text[]),
  (290, date '2027-10-17', 'Matthew 14, Mark 6, Luke 9', array['MAT.14','MRK.6','LUK.9']::text[]),
  (291, date '2027-10-18', 'John 6', array['JHN.6']::text[]),
  (292, date '2027-10-19', 'Matthew 15, Mark 7', array['MAT.15','MRK.7']::text[]),
  (293, date '2027-10-20', 'Matthew 16, Mark 8', array['MAT.16','MRK.8']::text[]),
  (294, date '2027-10-21', 'Matthew 17, Mark 9', array['MAT.17','MRK.9']::text[]),
  (295, date '2027-10-22', 'Matthew 18', array['MAT.18']::text[]),
  (296, date '2027-10-23', 'John 7-8', array['JHN.7','JHN.8']::text[]),
  (297, date '2027-10-24', 'John 9-10', array['JHN.9','JHN.10']::text[]),
  (298, date '2027-10-25', 'Luke 10', array['LUK.10']::text[]),
  (299, date '2027-10-26', 'Luke 12-13', array['LUK.12','LUK.13']::text[]),
  (300, date '2027-10-27', 'Luke 14-15', array['LUK.14','LUK.15']::text[]),
  (301, date '2027-10-28', 'Luke 16-17', array['LUK.16','LUK.17']::text[]),
  (302, date '2027-10-29', 'John 11', array['JHN.11']::text[]),
  (303, date '2027-10-30', 'Luke 18', array['LUK.18']::text[]),
  (304, date '2027-10-31', 'Matthew 19, Mark 10', array['MAT.19','MRK.10']::text[]),
  (305, date '2027-11-01', 'Matthew 20-21', array['MAT.20','MAT.21']::text[]),
  (306, date '2027-11-02', 'Luke 19', array['LUK.19']::text[]),
  (307, date '2027-11-03', 'Mark 11, John 12', array['MRK.11','JHN.12']::text[]),
  (308, date '2027-11-04', 'Matthew 22, Mark 12', array['MAT.22','MRK.12']::text[]),
  (309, date '2027-11-05', 'Matthew 23, Luke 20-21', array['MAT.23','LUK.20','LUK.21']::text[]),
  (310, date '2027-11-06', 'Mark 13', array['MRK.13']::text[]),
  (311, date '2027-11-07', 'Matthew 24', array['MAT.24']::text[]),
  (312, date '2027-11-08', 'Matthew 25', array['MAT.25']::text[]),
  (313, date '2027-11-09', 'Matthew 26, Mark 14', array['MAT.26','MRK.14']::text[]),
  (314, date '2027-11-10', 'Luke 22, John 13', array['LUK.22','JHN.13']::text[]),
  (315, date '2027-11-11', 'John 14-17', array['JHN.14','JHN.15','JHN.16','JHN.17']::text[]),
  (316, date '2027-11-12', 'Matthew 27, Mark 15', array['MAT.27','MRK.15']::text[]),
  (317, date '2027-11-13', 'Luke 23, John 18-19', array['LUK.23','JHN.18','JHN.19']::text[]),
  (318, date '2027-11-14', 'Matthew 28, Mark 16', array['MAT.28','MRK.16']::text[]),
  (319, date '2027-11-15', 'Luke 24, John 20-21', array['LUK.24','JHN.20','JHN.21']::text[]),
  (320, date '2027-11-16', 'Acts 1-3', array['ACT.1','ACT.2','ACT.3']::text[]),
  (321, date '2027-11-17', 'Acts 4-6', array['ACT.4','ACT.5','ACT.6']::text[]),
  (322, date '2027-11-18', 'Acts 7-8', array['ACT.7','ACT.8']::text[]),
  (323, date '2027-11-19', 'Acts 9-10', array['ACT.9','ACT.10']::text[]),
  (324, date '2027-11-20', 'Acts 11-12', array['ACT.11','ACT.12']::text[]),
  (325, date '2027-11-21', 'Acts 13-14', array['ACT.13','ACT.14']::text[]),
  (326, date '2027-11-22', 'James 1-5', array['JAS.1','JAS.2','JAS.3','JAS.4','JAS.5']::text[]),
  (327, date '2027-11-23', 'Acts 15-16', array['ACT.15','ACT.16']::text[]),
  (328, date '2027-11-24', 'Galatians 1-3', array['GAL.1','GAL.2','GAL.3']::text[]),
  (329, date '2027-11-25', 'Galatians 4-6', array['GAL.4','GAL.5','GAL.6']::text[]),
  (330, date '2027-11-26', 'Acts 17', array['ACT.17']::text[]),
  (331, date '2027-11-27', '1 Thessalonians 1-5, 2 Thessalonians 1-3', array['1TH.1','1TH.2','1TH.3','1TH.4','1TH.5','2TH.1','2TH.2','2TH.3']::text[]),
  (332, date '2027-11-28', 'Acts 18-19', array['ACT.18','ACT.19']::text[]),
  (333, date '2027-11-29', '1 Corinthians 1-4', array['1CO.1','1CO.2','1CO.3','1CO.4']::text[]),
  (334, date '2027-11-30', '1 Corinthians 5-8', array['1CO.5','1CO.6','1CO.7','1CO.8']::text[]),
  (335, date '2027-12-01', '1 Corinthians 9-11', array['1CO.9','1CO.10','1CO.11']::text[]),
  (336, date '2027-12-02', '1 Corinthians 12-14', array['1CO.12','1CO.13','1CO.14']::text[]),
  (337, date '2027-12-03', '1 Corinthians 15-16', array['1CO.15','1CO.16']::text[]),
  (338, date '2027-12-04', '2 Corinthians 1-4', array['2CO.1','2CO.2','2CO.3','2CO.4']::text[]),
  (339, date '2027-12-05', '2 Corinthians 5-9', array['2CO.5','2CO.6','2CO.7','2CO.8','2CO.9']::text[]),
  (340, date '2027-12-06', '2 Corinthians 10-13', array['2CO.10','2CO.11','2CO.12','2CO.13']::text[]),
  (341, date '2027-12-07', 'Romans 1-3', array['ROM.1','ROM.2','ROM.3']::text[]),
  (342, date '2027-12-08', 'Romans 4-7', array['ROM.4','ROM.5','ROM.6','ROM.7']::text[]),
  (343, date '2027-12-09', 'Romans 8-10', array['ROM.8','ROM.9','ROM.10']::text[]),
  (344, date '2027-12-10', 'Romans 11-13', array['ROM.11','ROM.12','ROM.13']::text[]),
  (345, date '2027-12-11', 'Romans 14-16', array['ROM.14','ROM.15','ROM.16']::text[]),
  (346, date '2027-12-12', 'Acts 20-23', array['ACT.20','ACT.21','ACT.22','ACT.23']::text[]),
  (347, date '2027-12-13', 'Acts 24-26', array['ACT.24','ACT.25','ACT.26']::text[]),
  (348, date '2027-12-14', 'Acts 27-28', array['ACT.27','ACT.28']::text[]),
  (349, date '2027-12-15', 'Colossians 1-4, Philemon 1', array['COL.1','COL.2','COL.3','COL.4','PHM.1']::text[]),
  (350, date '2027-12-16', 'Ephesians 1-6', array['EPH.1','EPH.2','EPH.3','EPH.4','EPH.5','EPH.6']::text[]),
  (351, date '2027-12-17', 'Philippians 1-4', array['PHP.1','PHP.2','PHP.3','PHP.4']::text[]),
  (352, date '2027-12-18', '1 Timothy 1-6', array['1TI.1','1TI.2','1TI.3','1TI.4','1TI.5','1TI.6']::text[]),
  (353, date '2027-12-19', 'Titus 1-3', array['TIT.1','TIT.2','TIT.3']::text[]),
  (354, date '2027-12-20', '1 Peter 1-5', array['1PE.1','1PE.2','1PE.3','1PE.4','1PE.5']::text[]),
  (355, date '2027-12-21', 'Hebrews 1-6', array['HEB.1','HEB.2','HEB.3','HEB.4','HEB.5','HEB.6']::text[]),
  (356, date '2027-12-22', 'Hebrews 7-10', array['HEB.7','HEB.8','HEB.9','HEB.10']::text[]),
  (357, date '2027-12-23', 'Hebrews 11-13', array['HEB.11','HEB.12','HEB.13']::text[]),
  (358, date '2027-12-24', '2 Timothy 1-4', array['2TI.1','2TI.2','2TI.3','2TI.4']::text[]),
  (359, date '2027-12-25', '2 Peter 1-3, Jude 1', array['2PE.1','2PE.2','2PE.3','JUD.1']::text[]),
  (360, date '2027-12-26', '1 John 1-5', array['1JN.1','1JN.2','1JN.3','1JN.4','1JN.5']::text[]),
  (361, date '2027-12-27', '2 John 1, 3 John 1', array['2JN.1','3JN.1']::text[]),
  (362, date '2027-12-28', 'Revelation 1-5', array['REV.1','REV.2','REV.3','REV.4','REV.5']::text[]),
  (363, date '2027-12-29', 'Revelation 6-11', array['REV.6','REV.7','REV.8','REV.9','REV.10','REV.11']::text[]),
  (364, date '2027-12-30', 'Revelation 12-18', array['REV.12','REV.13','REV.14','REV.15','REV.16','REV.17','REV.18']::text[]),
  (365, date '2027-12-31', 'Revelation 19-22', array['REV.19','REV.20','REV.21','REV.22']::text[])
on conflict (day) do update set reading_date = excluded.reading_date,
  passages = excluded.passages, chapters = excluded.chapters;
