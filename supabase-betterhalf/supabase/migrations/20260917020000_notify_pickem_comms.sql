-- Notify Group (missing picks) now also drops an announcement card into Comms that
-- everyone sees — a durable record that the Bookie warned the group who was behind.
-- Same recipient logic as the push; if nobody's missing, neither the push nor the
-- card goes out. The card is a system message (kind <> 'user'), so notify_new_message
-- suppresses a redundant chat push.
--
-- TEMP (testing): the sender is NOT excluded, so the Bookie can see the push + card
-- on their own device. To ship, restore `and m.id <> public.current_member_id()`.
create or replace function public.notify_pickem_slate()
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_ids   uuid[];
  v_names text;
begin
  if not public.is_bookie() then
    raise exception 'Only the Bookie can notify the group.';
  end if;

  select array_agg(id order by display_name),
         string_agg(display_name, ', ' order by display_name)
    into v_ids, v_names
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

  -- Push only to the members who still owe a pick.
  perform public.ping_push(jsonb_build_object(
    'kind', 'pickem_slate',
    'only_members', to_jsonb(v_ids),
    'exclude_member', public.current_member_id()));

  -- Evidence card in Comms for the whole group.
  perform public.post_comms(
    'pickem_missing',
    'Still missing picks: ' || v_names,
    jsonb_build_object('names', v_names));
end;
$$;
grant execute on function public.notify_pickem_slate() to authenticated;
