-- TEMP (testing): include the sender in the recipient list so the Bookie can see
-- the push land on their own device. Revert to 20260917000000 (which excludes the
-- sender via `m.id <> current_member_id()`) once styling/delivery is confirmed.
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
      -- TEMP: sender NOT excluded for testing.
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
