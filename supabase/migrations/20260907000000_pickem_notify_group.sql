-- Bookie-only: send a single push to the group announcing new pick 'ems (the Bookie
-- taps "Notify Group" after posting a slate). Excludes the Bookie themselves.
create or replace function public.notify_pickem_slate()
returns void language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_bookie() then
    raise exception 'Only the Bookie can notify the group.';
  end if;
  perform public.ping_push(jsonb_build_object(
    'kind', 'pickem_slate',
    'exclude_member', public.current_member_id()));
end;
$$;
grant execute on function public.notify_pickem_slate() to authenticated;
