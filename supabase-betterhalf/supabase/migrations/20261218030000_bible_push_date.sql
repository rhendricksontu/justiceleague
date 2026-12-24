-- Include the reading's date in Bible Recap reminders (send-push formats it).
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
    'bible_day', dday, 'passages', psg,
    'reading_date', public.bible_date_for(y, dday)::text,
    'only_members', to_jsonb(targets)));
end;
$$;
revoke execute on function public.bible_push_tick() from public, anon, authenticated;
