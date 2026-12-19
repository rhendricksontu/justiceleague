-- "Notify Group" should reach only the members who still have picks to make —
-- i.e. someone who hasn't picked at least one still-open (unlocked, ungraded)
-- matchup. The Bookie (sender) is excluded. If everyone's caught up, no push goes
-- out. The recipient list is computed here and passed to send-push as only_members.
create or replace function public.notify_pickem_slate()
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_members jsonb;
begin
  if not public.is_bookie() then
    raise exception 'Only the Bookie can notify the group.';
  end if;

  select coalesce(jsonb_agg(mid), '[]'::jsonb) into v_members
  from (
    select distinct m.id as mid
    from members m
    cross join pickem_matchups pm
    where m.is_active
      and m.id <> public.current_member_id()
      and pm.result is null
      and pm.lock_at > now()
      and not exists (
        select 1 from pickem_picks pk
        where pk.matchup_id = pm.id and pk.member_id = m.id
      )
  ) s;

  perform public.ping_push(jsonb_build_object(
    'kind', 'pickem_slate',
    'only_members', v_members,
    'exclude_member', public.current_member_id()));
end;
$$;
grant execute on function public.notify_pickem_slate() to authenticated;
