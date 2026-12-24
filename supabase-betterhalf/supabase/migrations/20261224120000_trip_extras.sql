-- Trip details, round two:
--   * phone numbers on trip items (tap to call)
--   * a chat card and push when trip details are added or meaningfully changed
--   * trip costs: expenses split between members, and payments to settle up
--   * attachments (boarding passes, booking PDFs, photos) on trip items
--   * a packing and supplies checklist on events

-- Phone ---------------------------------------------------------------------
alter table public.event_trip_items
  add column if not exists phone text check (char_length(phone) <= 40);

-- Notify the group ------------------------------------------------------------
-- New items always announce. Edits announce only when something people act on
-- changes (name, places, times, address, phone, confirmation), and a burst of
-- edits to the same item within 10 minutes updates the earlier card quietly
-- instead of posting again.
create or replace function public.notify_trip_item()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  v_name   text;
  v_event  text;
  v_noun   text;
  v_verb   text;
  v_body   text;
  v_recent uuid;
  v_meta   jsonb;
begin
  if TG_OP = 'UPDATE' and
     (NEW.title, NEW.from_place, NEW.to_place, NEW.address, NEW.starts_local, NEW.ends_local, NEW.phone, NEW.confirmation)
     is not distinct from
     (OLD.title, OLD.from_place, OLD.to_place, OLD.address, OLD.starts_local, OLD.ends_local, OLD.phone, OLD.confirmation) then
    return NEW;
  end if;

  select display_name into v_name from public.members where id = coalesce(NEW.member_id, public.current_member_id());
  select title into v_event from public.events where id = NEW.event_id;
  v_noun := case NEW.kind when 'flight' then 'a flight' when 'lodging' then 'lodging'
                          when 'reservation' then 'a reservation' else 'a plan' end;
  v_verb := case when TG_OP = 'INSERT' then 'added' else 'updated' end;
  v_body := coalesce(v_name, 'Someone') || ' ' || v_verb || ' ' || v_noun || ': ' || NEW.title;
  v_meta := jsonb_build_object('event_id', NEW.event_id, 'title', v_event, 'trip_item_id', NEW.id,
                               'trip_kind', NEW.kind, 'item_title', NEW.title, 'name', v_name,
                               'action', v_verb, 'starts_local', NEW.starts_local);

  select id into v_recent from public.messages
   where kind = 'trip_update' and meta->>'trip_item_id' = NEW.id::text
     and created_at > now() - interval '10 minutes'
   order by created_at desc limit 1;
  if v_recent is not null then
    update public.messages
       set meta = meta || (v_meta - 'action'), body = v_body
     where id = v_recent;
    return NEW;
  end if;

  perform public.post_comms('trip_update', v_body, v_meta, coalesce(NEW.member_id, public.system_member()));
  perform public.ping_push(jsonb_build_object(
    'kind', 'trip',
    'trip_event_id', NEW.event_id,
    'push_title', coalesce(v_event, 'Trip update'),
    'push_body', v_body,
    'exclude_member', public.current_member_id()));
  return NEW;
end;
$$;

drop trigger if exists trg_notify_trip_item on public.event_trip_items;
create trigger trg_notify_trip_item after insert or update on public.event_trip_items
  for each row execute function public.notify_trip_item();

-- A removed item takes its cards with it; so does a removed event.
create or replace function public.cleanup_trip_cards()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  delete from public.messages where kind = 'trip_update' and meta->>'trip_item_id' = OLD.id::text;
  return OLD;
end;
$$;
drop trigger if exists trg_cleanup_trip_cards on public.event_trip_items;
create trigger trg_cleanup_trip_cards after delete on public.event_trip_items
  for each row execute function public.cleanup_trip_cards();

-- Costs -----------------------------------------------------------------------
create table if not exists public.event_trip_expenses (
  id           uuid primary key default gen_random_uuid(),
  event_id     uuid not null references public.events(id) on delete cascade,
  member_id    uuid references public.members(id) on delete set null,   -- who entered it
  paid_by      uuid not null references public.members(id) on delete cascade,
  description  text not null check (char_length(description) between 1 and 120),
  amount_cents int  not null check (amount_cents > 0 and amount_cents <= 10000000),
  created_at   timestamptz not null default now()
);
create index if not exists idx_trip_expenses_event on public.event_trip_expenses (event_id, created_at);

create table if not exists public.event_trip_expense_shares (
  expense_id  uuid not null references public.event_trip_expenses(id) on delete cascade,
  member_id   uuid not null references public.members(id) on delete cascade,
  share_cents int  not null check (share_cents >= 0),
  primary key (expense_id, member_id)
);

create table if not exists public.event_trip_payments (
  id           uuid primary key default gen_random_uuid(),
  event_id     uuid not null references public.events(id) on delete cascade,
  from_member  uuid not null references public.members(id) on delete cascade,
  to_member    uuid not null references public.members(id) on delete cascade,
  amount_cents int  not null check (amount_cents > 0 and amount_cents <= 10000000),
  created_by   uuid references public.members(id) on delete set null,
  created_at   timestamptz not null default now(),
  check (from_member <> to_member)
);
create index if not exists idx_trip_payments_event on public.event_trip_payments (event_id, created_at);

alter table public.event_trip_expenses enable row level security;
alter table public.event_trip_expense_shares enable row level security;
alter table public.event_trip_payments enable row level security;

drop policy if exists trip_expenses_select on public.event_trip_expenses;
create policy trip_expenses_select on public.event_trip_expenses
  for select to authenticated using (public.current_member_id() is not null);
drop policy if exists trip_expenses_delete on public.event_trip_expenses;
create policy trip_expenses_delete on public.event_trip_expenses
  for delete to authenticated using (member_id = public.current_member_id() or paid_by = public.current_member_id() or public.is_admin());
drop policy if exists trip_shares_select on public.event_trip_expense_shares;
create policy trip_shares_select on public.event_trip_expense_shares
  for select to authenticated using (public.current_member_id() is not null);
drop policy if exists trip_payments_select on public.event_trip_payments;
create policy trip_payments_select on public.event_trip_payments
  for select to authenticated using (public.current_member_id() is not null);
drop policy if exists trip_payments_insert on public.event_trip_payments;
create policy trip_payments_insert on public.event_trip_payments
  for insert to authenticated with check (
    created_by = public.current_member_id()
    and (from_member = public.current_member_id() or to_member = public.current_member_id() or public.is_admin()));
drop policy if exists trip_payments_delete on public.event_trip_payments;
create policy trip_payments_delete on public.event_trip_payments
  for delete to authenticated using (created_by = public.current_member_id() or public.is_admin());

grant select, delete on public.event_trip_expenses to authenticated;
grant select on public.event_trip_expense_shares to authenticated;
grant select, insert, delete on public.event_trip_payments to authenticated;

-- Create or edit an expense and split it evenly (leftover cents go to the first
-- people in the list, so the shares always add up to the total).
create or replace function public.save_trip_expense(
  p_id uuid, p_event uuid, p_description text, p_amount_cents int, p_paid_by uuid, p_members uuid[])
returns uuid language plpgsql security definer set search_path = public
as $$
declare
  v_me    uuid := public.current_member_id();
  v_id    uuid := p_id;
  v_n     int;
  v_base  int;
  v_extra int;
  i       int;
begin
  if v_me is null then raise exception 'not authenticated'; end if;
  v_n := coalesce(array_length(p_members, 1), 0);
  if v_n = 0 then raise exception 'no_members'; end if;
  if p_amount_cents is null or p_amount_cents <= 0 then raise exception 'bad_amount'; end if;
  if not exists (select 1 from public.events where id = p_event) then raise exception 'no_event'; end if;
  if exists (select 1 from unnest(p_members || p_paid_by) m
              where not exists (select 1 from public.members where id = m and is_active)) then
    raise exception 'bad_member';
  end if;

  if v_id is null then
    insert into public.event_trip_expenses (event_id, member_id, paid_by, description, amount_cents)
    values (p_event, v_me, p_paid_by, p_description, p_amount_cents)
    returning id into v_id;
  else
    update public.event_trip_expenses
       set paid_by = p_paid_by, description = p_description, amount_cents = p_amount_cents
     where id = v_id and event_id = p_event
       and (member_id = v_me or paid_by = v_me or public.is_admin());
    if not found then raise exception 'not_allowed'; end if;
    delete from public.event_trip_expense_shares where expense_id = v_id;
  end if;

  v_base := p_amount_cents / v_n;
  v_extra := p_amount_cents - v_base * v_n;
  for i in 1..v_n loop
    insert into public.event_trip_expense_shares (expense_id, member_id, share_cents)
    values (v_id, p_members[i], v_base + case when i <= v_extra then 1 else 0 end)
    on conflict (expense_id, member_id) do update set share_cents = excluded.share_cents;
  end loop;
  return v_id;
end;
$$;
revoke execute on function public.save_trip_expense(uuid, uuid, text, int, uuid, uuid[]) from public, anon;
grant execute on function public.save_trip_expense(uuid, uuid, text, int, uuid, uuid[]) to authenticated;

-- Attachments ---------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('trip-files', 'trip-files', false)
on conflict (id) do nothing;

drop policy if exists trip_files_select on storage.objects;
create policy trip_files_select on storage.objects
  for select to authenticated
  using (bucket_id = 'trip-files' and public.current_member_id() is not null);
drop policy if exists trip_files_insert on storage.objects;
create policy trip_files_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'trip-files' and (storage.foldername(name))[1] = public.current_member_id()::text);
drop policy if exists trip_files_delete on storage.objects;
create policy trip_files_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'trip-files' and ((storage.foldername(name))[1] = public.current_member_id()::text or public.is_admin()));

create table if not exists public.event_trip_files (
  id         uuid primary key default gen_random_uuid(),
  item_id    uuid not null references public.event_trip_items(id) on delete cascade,
  member_id  uuid references public.members(id) on delete set null,
  path       text not null,
  name       text not null check (char_length(name) <= 200),
  mime       text not null,
  size_bytes int  not null check (size_bytes > 0 and size_bytes <= 26214400),
  created_at timestamptz not null default now()
);
create index if not exists idx_trip_files_item on public.event_trip_files (item_id, created_at);
alter table public.event_trip_files enable row level security;
drop policy if exists trip_files_rows_select on public.event_trip_files;
create policy trip_files_rows_select on public.event_trip_files
  for select to authenticated using (public.current_member_id() is not null);
drop policy if exists trip_files_rows_insert on public.event_trip_files;
create policy trip_files_rows_insert on public.event_trip_files
  for insert to authenticated with check (member_id = public.current_member_id());
drop policy if exists trip_files_rows_delete on public.event_trip_files;
create policy trip_files_rows_delete on public.event_trip_files
  for delete to authenticated using (member_id = public.current_member_id() or public.is_admin());
grant select, insert, delete on public.event_trip_files to authenticated;

-- Packing and supplies checklist ------------------------------------------------
create table if not exists public.event_checklist (
  id         uuid primary key default gen_random_uuid(),
  event_id   uuid not null references public.events(id) on delete cascade,
  member_id  uuid references public.members(id) on delete set null,   -- who added it
  label      text not null check (char_length(label) between 1 and 120),
  claimed_by uuid references public.members(id) on delete set null,   -- "I'll bring it"
  done       boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists idx_event_checklist_event on public.event_checklist (event_id, created_at);
alter table public.event_checklist enable row level security;
drop policy if exists checklist_select on public.event_checklist;
create policy checklist_select on public.event_checklist
  for select to authenticated using (public.current_member_id() is not null);
drop policy if exists checklist_insert on public.event_checklist;
create policy checklist_insert on public.event_checklist
  for insert to authenticated with check (member_id = public.current_member_id());
-- Anyone in the group can claim or check things off (a small, trusted group).
drop policy if exists checklist_update on public.event_checklist;
create policy checklist_update on public.event_checklist
  for update to authenticated using (public.current_member_id() is not null)
  with check (public.current_member_id() is not null);
drop policy if exists checklist_delete on public.event_checklist;
create policy checklist_delete on public.event_checklist
  for delete to authenticated using (member_id = public.current_member_id() or public.is_admin());
grant select, insert, update, delete on public.event_checklist to authenticated;

-- Live updates ----------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['event_trip_expenses','event_trip_expense_shares','event_trip_payments',
                           'event_trip_files','event_checklist'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null;
    end;
  end loop;
end $$;
