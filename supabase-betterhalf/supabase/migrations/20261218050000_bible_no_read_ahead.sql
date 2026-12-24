-- No reading ahead: a day can only be checked off once its date has arrived (Central).
-- Catching up on past days is still allowed. (The app disables the button too; this
-- enforces it for every client, including offline check-offs synced later.)
drop policy if exists bible_readings_insert on public.bible_readings;
create policy bible_readings_insert on public.bible_readings
  for insert to authenticated
  with check (
    member_id = public.current_member_id()
    and public.bible_date_for(plan_year, day) <= (now() at time zone 'America/Chicago')::date
  );

-- Pre-launch test check-offs are no longer possible, so the Jan 1 cleanup job is retired.
do $$ begin
  perform cron.unschedule('bible-clear-test-checkoffs');
exception when others then null;
end $$;
