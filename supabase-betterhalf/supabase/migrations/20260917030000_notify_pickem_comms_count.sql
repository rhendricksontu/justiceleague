-- The Comms reminder card now reads "Get your picks in." with a trophy and a badge
-- showing how many pick 'ems are still awaiting a result (result is null). Same
-- recipient logic as the push; nothing goes out if nobody's behind.
--
-- TEMP (testing): the sender is NOT excluded, so the Bookie can see the push + card
-- on their own device. To ship, restore `and m.id <> public.current_member_id()`.
create or replace function public.notify_pickem_slate()
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_ids   uuid[];
  v_count int;
begin
  if not public.is_bookie() then
    raise exception 'Only the Bookie can notify the group.';
  end if;

  -- Members who still owe a pick on a still-open matchup (the push recipients).
  select array_agg(id order by display_name)
    into v_ids
  from (
    select distinct m.id, m.display_name
    from members m
    cross join pickem_matchups pm
    where m.is_active
      -- TEMP: sender NOT excluded for testing.
      and pm.result is null
      and pm.lock_at > now()
      and not exists (
        select 1 from pickem_picks pk
        where pk.matchup_id = pm.id and pk.member_id = m.id
      )
  ) s;

  -- Nobody's behind — send nothing (no push, no card).
  if v_ids is null or array_length(v_ids, 1) = 0 then
    return;
  end if;

  -- Pick 'ems that haven't had a result posted yet.
  select count(*) into v_count from pickem_matchups where result is null;

  -- Push only to the members who still owe a pick.
  perform public.ping_push(jsonb_build_object(
    'kind', 'pickem_slate',
    'only_members', to_jsonb(v_ids),
    'exclude_member', public.current_member_id()));

  -- Reminder card in Comms for the whole group.
  perform public.post_comms(
    'pickem_missing',
    'Get your picks in.',
    jsonb_build_object('count', v_count));
end;
$$;
grant execute on function public.notify_pickem_slate() to authenticated;
