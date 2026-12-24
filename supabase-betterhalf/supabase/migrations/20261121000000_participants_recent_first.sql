-- Fix "missing picks" showing on current games: the client fetches v_pickem_participants
-- unbounded, and PostgREST caps that at 1000 rows. With >1000 all-time picks, the OLDEST
-- 1000 were returned (physical order) and the newest picks (the current slate) were
-- dropped — so members who had picked recent games looked "missing". Ordering the view
-- newest-first makes that 1000-row window land on the recent picks instead, which fixes
-- it for the already-shipped app. (The next build also scopes the query, belt-and-braces.)
create or replace view public.v_pickem_participants as
  select matchup_id, member_id
  from public.pickem_picks
  order by created_at desc;

grant select on public.v_pickem_participants to authenticated;
