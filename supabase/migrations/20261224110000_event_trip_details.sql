-- Trip details on calendar events: flights, lodging, reservations and anything else
-- a group trip needs. Any member can add an item; whoever added it (or an admin)
-- can change or remove it. Confirmation numbers are visible to the whole group.
--
-- Times are stored as local wall-clock times (timestamp without time zone), so a
-- flight that leaves Dallas at 8:00 AM and lands in Las Vegas at 9:15 AM reads
-- exactly that way for everyone, wherever they are.

create table if not exists public.event_trip_items (
  id            uuid primary key default gen_random_uuid(),
  event_id      uuid not null references public.events(id) on delete cascade,
  member_id     uuid references public.members(id) on delete set null,
  kind          text not null check (kind in ('flight','lodging','reservation','other')),
  title         text not null check (char_length(title) between 1 and 120),
  from_place    text check (char_length(from_place) <= 120),
  to_place      text check (char_length(to_place) <= 120),
  address       text check (char_length(address) <= 300),
  starts_local  timestamp,
  ends_local    timestamp,
  confirmation  text check (char_length(confirmation) <= 80),
  link          text check (char_length(link) <= 600),
  notes         text check (char_length(notes) <= 1000),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index if not exists idx_event_trip_items_event on public.event_trip_items (event_id, kind, starts_local);

-- "I'm on this flight": who is on each item.
create table if not exists public.event_trip_travelers (
  item_id    uuid not null references public.event_trip_items(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (item_id, member_id)
);

alter table public.event_trip_items enable row level security;
alter table public.event_trip_travelers enable row level security;

drop policy if exists trip_items_select on public.event_trip_items;
create policy trip_items_select on public.event_trip_items
  for select to authenticated using (public.current_member_id() is not null);
drop policy if exists trip_items_insert on public.event_trip_items;
create policy trip_items_insert on public.event_trip_items
  for insert to authenticated with check (member_id = public.current_member_id());
drop policy if exists trip_items_update on public.event_trip_items;
create policy trip_items_update on public.event_trip_items
  for update to authenticated
  using (member_id = public.current_member_id() or public.is_admin())
  with check (member_id = public.current_member_id() or public.is_admin());
drop policy if exists trip_items_delete on public.event_trip_items;
create policy trip_items_delete on public.event_trip_items
  for delete to authenticated
  using (member_id = public.current_member_id() or public.is_admin());

drop policy if exists trip_travelers_select on public.event_trip_travelers;
create policy trip_travelers_select on public.event_trip_travelers
  for select to authenticated using (public.current_member_id() is not null);
drop policy if exists trip_travelers_insert on public.event_trip_travelers;
create policy trip_travelers_insert on public.event_trip_travelers
  for insert to authenticated with check (member_id = public.current_member_id());
drop policy if exists trip_travelers_delete on public.event_trip_travelers;
create policy trip_travelers_delete on public.event_trip_travelers
  for delete to authenticated using (member_id = public.current_member_id() or public.is_admin());

grant select, insert, update, delete on public.event_trip_items to authenticated;
grant select, insert, delete on public.event_trip_travelers to authenticated;

create or replace function public.touch_trip_item()
returns trigger language plpgsql as $$
begin NEW.updated_at := now(); return NEW; end;
$$;
drop trigger if exists trg_touch_trip_item on public.event_trip_items;
create trigger trg_touch_trip_item before update on public.event_trip_items
  for each row execute function public.touch_trip_item();

-- Live updates while an event is open.
do $$ begin
  alter publication supabase_realtime add table public.event_trip_items;
exception when duplicate_object then null; end $$;
do $$ begin
  alter publication supabase_realtime add table public.event_trip_travelers;
exception when duplicate_object then null; end $$;
