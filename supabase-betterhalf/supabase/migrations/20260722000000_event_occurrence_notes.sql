-- Per-occurrence event notes. A recurring event shares one row, so its `description`
-- applied to every occurrence. This table stores notes for a specific occurrence
-- (by date), overriding the shared description for that date only. Editable by the
-- event's creator or an admin (same as editing the event).
create table if not exists public.event_occurrence_notes (
  event_id   uuid not null references public.events(id) on delete cascade,
  occurrence date not null,
  body       text not null,
  updated_at timestamptz not null default now(),
  primary key (event_id, occurrence)
);

alter table public.event_occurrence_notes enable row level security;

create policy eon_select on public.event_occurrence_notes
  for select to authenticated using (public.current_member_id() is not null);

create policy eon_write on public.event_occurrence_notes
  for all to authenticated
  using (exists (select 1 from public.events e
                  where e.id = event_id
                    and (e.created_by = public.current_member_id() or public.is_admin())))
  with check (exists (select 1 from public.events e
                       where e.id = event_id
                         and (e.created_by = public.current_member_id() or public.is_admin())));

grant select, insert, update, delete on public.event_occurrence_notes to authenticated;

alter table public.event_occurrence_notes replica identity full;
alter publication supabase_realtime add table public.event_occurrence_notes;
