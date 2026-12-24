-- Deleting a single occurrence of a recurring event: record the skipped date so the
-- client stops generating that occurrence. Whole-series delete still just removes the
-- event row (occurrences, RSVPs, notes, exceptions all cascade).
create table if not exists public.event_exceptions (
  event_id   uuid not null references public.events(id) on delete cascade,
  occurrence date not null,
  created_at timestamptz not null default now(),
  primary key (event_id, occurrence)
);

alter table public.event_exceptions enable row level security;

create policy eex_select on public.event_exceptions
  for select to authenticated using (public.current_member_id() is not null);

create policy eex_write on public.event_exceptions
  for all to authenticated
  using (exists (select 1 from public.events e
                  where e.id = event_id
                    and (e.created_by = public.current_member_id() or public.is_admin())))
  with check (exists (select 1 from public.events e
                       where e.id = event_id
                         and (e.created_by = public.current_member_id() or public.is_admin())));

grant select, insert, update, delete on public.event_exceptions to authenticated;
alter table public.event_exceptions replica identity full;
alter publication supabase_realtime add table public.event_exceptions;

-- Delete one occurrence: add the exception and clear that date's RSVPs + notes
-- (across all members, so a security-definer function does it). Creator/admin only.
create or replace function public.delete_event_occurrence(p_event uuid, p_occurrence date)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if not exists (select 1 from public.events e
                  where e.id = p_event
                    and (e.created_by = public.current_member_id() or public.is_admin())) then
    raise exception 'Not allowed to delete this event.';
  end if;
  insert into public.event_exceptions (event_id, occurrence)
    values (p_event, p_occurrence) on conflict do nothing;
  delete from public.event_rsvps            where event_id = p_event and occurrence = p_occurrence;
  delete from public.event_occurrence_notes where event_id = p_event and occurrence = p_occurrence;
end;
$$;
grant execute on function public.delete_event_occurrence(uuid, date) to authenticated;
