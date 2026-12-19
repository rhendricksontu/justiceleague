-- Count of pick 'ems the current member still needs to pick — open matchups
-- (ungraded and not yet locked) with no pick from them. Drives the MWR tab badge,
-- mirroring the chat/events/trivia unread counts. Clears as they make their picks.
create or replace function public.pickem_outstanding_count()
returns int language sql stable security definer set search_path = public
as $$
  select count(*)::int
  from public.pickem_matchups pm
  where pm.result is null
    and pm.lock_at > now()
    and not exists (
      select 1 from public.pickem_picks pk
      where pk.matchup_id = pm.id and pk.member_id = public.current_member_id()
    );
$$;
grant execute on function public.pickem_outstanding_count() to authenticated;
