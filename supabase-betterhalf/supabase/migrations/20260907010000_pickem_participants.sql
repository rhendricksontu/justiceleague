-- Who has picked each matchup (member only, NOT which side) so the app can show
-- who still needs to pick without leaking picks before lock. Owner-run view bypasses
-- the per-side RLS on pickem_picks; it exposes only participation.
create or replace view public.v_pickem_participants as
select matchup_id, member_id from public.pickem_picks;

grant select on public.v_pickem_participants to authenticated;
