-- Bible Recap: run every year, not only 2027.
--   * Reading dates are computed for the current plan year (Jan 1 to Dec 31) instead
--     of being stored once. In leap years Feb 29 has no reading (a catch-up day), so
--     Day 365 still lands on Dec 31, as The Bible Recap does.
--   * Check-offs are kept per plan year; each January starts fresh.
--   * Streaks count only days checked off on time (on or before that day's date);
--     catching up later reduces "days behind" but does not restore a streak.
--   * Reminders skip anyone who has already checked off today.
--   * Each day can store a podcast audio link (filled by the bible-audio-sync
--     function), so Listen never depends on a new year's upload.

-- ---------------------------------------------------------------------------
-- Calendar helpers
-- ---------------------------------------------------------------------------
create or replace function public.bible_is_leap(y int)
returns boolean language sql immutable
as $$ select (y % 4 = 0 and y % 100 <> 0) or y % 400 = 0 $$;

-- Date of plan day N in a given year (skips Feb 29 in leap years).
create or replace function public.bible_date_for(p_year int, p_day int)
returns date language sql immutable
as $$
  select make_date(p_year, 1, 1) + (p_day - 1)
       + case when public.bible_is_leap(p_year) and p_day >= 60 then 1 else 0 end
$$;

-- The plan year in effect: this year (Central), but never before the 2027 launch.
create or replace function public.bible_plan_year()
returns int language sql stable
as $$ select greatest(extract(year from (now() at time zone 'America/Chicago'))::int, 2027) $$;

-- Today's plan day, or null (before launch, or on a leap-year Feb 29).
create or replace function public.bible_today_day()
returns int language sql stable set search_path = public
as $$
  select d.day from public.bible_plan_days d
  where public.bible_date_for(public.bible_plan_year(), d.day) = (now() at time zone 'America/Chicago')::date
$$;

grant execute on function public.bible_is_leap(int), public.bible_date_for(int, int),
  public.bible_plan_year(), public.bible_today_day() to authenticated;

-- ---------------------------------------------------------------------------
-- Plan table: drop the stored 2027 dates; add the per-day audio link.
-- ---------------------------------------------------------------------------
drop view if exists public.v_bible_progress;
alter table public.bible_plan_days drop column if exists reading_date;
alter table public.bible_plan_days add column if not exists audio_url text;

-- What the app reads: the plan with this plan year's dates.
create or replace view public.v_bible_plan_days as
select p.day,
       public.bible_plan_year() as plan_year,
       public.bible_date_for(public.bible_plan_year(), p.day) as reading_date,
       p.passages, p.chapters, p.video_id, p.audio_url
from public.bible_plan_days p;
revoke all on public.v_bible_plan_days from anon;
grant select on public.v_bible_plan_days to authenticated;

-- ---------------------------------------------------------------------------
-- Check-offs per plan year.
-- ---------------------------------------------------------------------------
alter table public.bible_readings
  add column if not exists plan_year int not null default public.bible_plan_year();
alter table public.bible_readings drop constraint if exists bible_readings_pkey;
alter table public.bible_readings add primary key (member_id, plan_year, day);
create index if not exists idx_bible_readings_year_day on public.bible_readings (plan_year, day);

-- completed_at may come from the app (so a check-off made offline keeps the time it
-- was made), but never in the future and never more than 3 days back.
create or replace function public.bible_readings_clamp()
returns trigger language plpgsql
as $$
begin
  new.completed_at := least(coalesce(new.completed_at, now()), now());
  new.completed_at := greatest(new.completed_at, now() - interval '3 days');
  return new;
end;
$$;
drop trigger if exists bible_readings_clamp on public.bible_readings;
create trigger bible_readings_clamp before insert on public.bible_readings
  for each row execute function public.bible_readings_clamp();

-- ---------------------------------------------------------------------------
-- Progress board (this plan year, as of today Central).
--   today_day   – plan days elapsed so far (0 before launch)
--   read_today  – today's reading is checked off
--   days_behind – past days not checked off at all
--   streak      – consecutive days checked off ON TIME, ending today (or the
--                 previous day, so it isn't shown broken before today's reading)
-- ---------------------------------------------------------------------------
create view public.v_bible_progress as
with t as (
  select public.bible_plan_year() as y, (now() at time zone 'America/Chicago')::date as today
),
d as (
  select p.day, public.bible_date_for(t.y, p.day) as rdate
  from public.bible_plan_days p cross join t
),
td as (
  select t.y, t.today,
         (select count(*) from d where d.rdate <= t.today)::int as today_day,
         (select d.day from d where d.rdate = t.today) as today_plan_day,
         (select count(*) from public.bible_plan_days)::int as total_days
  from t
),
m as (
  select id, display_name, avatar from public.members where is_active
),
rd as (
  select br.member_id, br.day,
         ((br.completed_at at time zone 'America/Chicago')::date <= d.rdate) as on_time
  from public.bible_readings br
  join td on br.plan_year = td.y
  join d on d.day = br.day
),
agg as (
  select m.id as member_id,
         count(rd.day)::int as completed,
         bool_or(rd.day = td.today_plan_day) as read_today,
         bool_or(rd.day = td.today_plan_day and rd.on_time) as on_time_today
  from m cross join td
  left join rd on rd.member_id = m.id
  group by m.id
)
select m.id as member_id,
       m.display_name,
       m.avatar,
       td.today_day,
       td.total_days,
       agg.completed,
       coalesce(agg.read_today, false) as read_today,
       (select count(*) from d
         where d.rdate < td.today
           and not exists (select 1 from rd where rd.member_id = m.id and rd.day = d.day))::int as days_behind,
       s.streak
from m
cross join td
join agg on agg.member_id = m.id
cross join lateral (
  select case when a.anchor <= 0 then 0
              else a.anchor - coalesce((
                select max(g) from generate_series(1, a.anchor) g
                where not exists (select 1 from rd
                                  where rd.member_id = m.id and rd.day = g and rd.on_time)), 0)
         end as streak
  from (select case
                 when td.today_plan_day is null then td.today_day              -- catch-up day / before launch
                 when coalesce(agg.on_time_today, false) then td.today_plan_day
                 else td.today_plan_day - 1
               end as anchor) a
) s;

revoke all on public.v_bible_progress from anon;
grant select on public.v_bible_progress to authenticated;

-- ---------------------------------------------------------------------------
-- Reminders: 6 AM and 7 PM Central, only to members who haven't checked off today.
-- ---------------------------------------------------------------------------
create or replace function public.bible_push_tick()
returns void language plpgsql security definer set search_path = public
as $$
declare
  hr      int := extract(hour from (now() at time zone 'America/Chicago'));
  y       int := public.bible_plan_year();
  dday    int;
  psg     text;
  targets uuid[];
begin
  if hr not in (6, 19) then return; end if;
  dday := public.bible_today_day();
  if dday is null then return; end if;              -- before launch / Feb 29
  select passages into psg from public.bible_plan_days where day = dday;

  select coalesce(array_agg(m.id), '{}') into targets
  from public.members m
  where m.is_active
    and not exists (select 1 from public.bible_readings r
                    where r.member_id = m.id and r.plan_year = y and r.day = dday);
  if coalesce(array_length(targets, 1), 0) = 0 then return; end if;

  perform public.ping_push(jsonb_build_object(
    'kind', case when hr = 6 then 'bible_morning' else 'bible_nudge' end,
    'bible_day', dday, 'passages', psg, 'only_members', to_jsonb(targets)));
end;
$$;
revoke execute on function public.bible_push_tick() from public, anon, authenticated;

-- Tab badge: 1 while today's reading is unchecked for the caller.
create or replace function public.bible_outstanding_count()
returns int language sql stable security definer set search_path = public
as $$
  select case when public.bible_today_day() is not null and not exists (
    select 1 from public.bible_readings r
    where r.member_id = public.current_member_id()
      and r.plan_year = public.bible_plan_year()
      and r.day = public.bible_today_day()
  ) then 1 else 0 end;
$$;
revoke execute on function public.bible_outstanding_count() from public, anon;
grant execute on function public.bible_outstanding_count() to authenticated;

-- ---------------------------------------------------------------------------
-- Pre-launch testing: check-offs made before Jan 1, 2027 are test data. Clear them
-- right after midnight Central on Jan 1 (harmless no-op in later years).
-- ---------------------------------------------------------------------------
do $$ begin
  perform cron.unschedule('bible-clear-test-checkoffs');
exception when others then null;
end $$;
select cron.schedule('bible-clear-test-checkoffs', '5 6 1 1 *', $cmd$
  delete from public.bible_readings
  where plan_year = 2027
    and completed_at < '2027-01-01 00:00:00 America/Chicago'::timestamptz;
$cmd$);
