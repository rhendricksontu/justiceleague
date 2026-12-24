-- Production: exclude the sender (the Bookie) from the missing-picks push. The push
-- goes only to members who still owe a pick on a still-open matchup; if nobody else
-- is behind, nothing goes out. The Comms reminder card ("Get your picks in." + the
-- open pick 'em count) is unchanged.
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

  -- Members (not the sender) who still owe a pick on a still-open matchup.
  select array_agg(id order by display_name)
    into v_ids
  from (
    select distinct m.id, m.display_name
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

  -- Nobody else is behind — send nothing (no push, no card).
  if v_ids is null or array_length(v_ids, 1) = 0 then
    return;
  end if;

  -- Pick 'ems that haven't had a result posted yet.
  select count(*) into v_count from pickem_matchups where result is null;

  perform public.ping_push(jsonb_build_object(
    'kind', 'pickem_slate',
    'only_members', to_jsonb(v_ids),
    'exclude_member', public.current_member_id()));

  perform public.post_comms(
    'pickem_missing',
    'Get your picks in.',
    jsonb_build_object('count', v_count));
end;
$$;
grant execute on function public.notify_pickem_slate() to authenticated;
