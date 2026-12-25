-- Whoever added a plan (or an admin) can choose who's on it, not just themselves.
create or replace function public.owns_trip_item(p_item uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.event_trip_items i
                 where i.id = p_item and i.member_id = public.current_member_id());
$$;
grant execute on function public.owns_trip_item(uuid) to authenticated;

drop policy if exists trip_travelers_insert on public.event_trip_travelers;
create policy trip_travelers_insert on public.event_trip_travelers
  for insert to authenticated with check (
    public.current_member_id() is not null
    and (member_id = public.current_member_id() or public.owns_trip_item(item_id) or public.is_admin()));

drop policy if exists trip_travelers_delete on public.event_trip_travelers;
create policy trip_travelers_delete on public.event_trip_travelers
  for delete to authenticated using (
    member_id = public.current_member_id() or public.owns_trip_item(item_id) or public.is_admin());
