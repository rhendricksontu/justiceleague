-- Sign-Ups: meal trains, special events and anything else where the ladies
-- coordinate who does what and who brings what.
--
--   signup_sheets  one sign-up (a meal train, an event, or other), posted by a member
--   signup_slots   the spots on it: a day of a meal train, or an item/job with N spots
--   signup_claims  a member taking a spot, with an optional note ("Lasagna")
--
-- Anyone in the group can see every sheet and sign up for open spots. The member
-- who posted a sheet (or an admin) edits it, removes spots, and can take someone
-- off a spot. New sheets post a Front Porch card and push to everyone; the
-- organizer gets a push when someone signs up or drops out.

create table if not exists public.signup_sheets (
  id          uuid primary key default gen_random_uuid(),
  member_id   uuid not null references public.members(id) on delete cascade,
  kind        text not null check (kind in ('meal_train','event','other')),
  title       text not null check (char_length(title) between 1 and 120),
  details     text check (details is null or char_length(details) <= 4000),
  location    text check (location is null or char_length(location) <= 300),
  event_date  date,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists idx_signup_sheets_created on public.signup_sheets (created_at desc);

create table if not exists public.signup_slots (
  id          uuid primary key default gen_random_uuid(),
  sheet_id    uuid not null references public.signup_sheets(id) on delete cascade,
  label       text not null check (char_length(label) between 1 and 120),
  slot_date   date,
  capacity    int not null default 1 check (capacity between 1 and 99),
  position    int not null default 0
);
create index if not exists idx_signup_slots_sheet on public.signup_slots (sheet_id, position);

create table if not exists public.signup_claims (
  id          uuid primary key default gen_random_uuid(),
  slot_id     uuid not null references public.signup_slots(id) on delete cascade,
  member_id   uuid not null references public.members(id) on delete cascade,
  note        text check (note is null or char_length(note) <= 300),
  created_at  timestamptz not null default now(),
  unique (slot_id, member_id)
);
create index if not exists idx_signup_claims_slot on public.signup_claims (slot_id);

-- Is the current member allowed to manage this sheet (its poster, or an admin)?
create or replace function public.can_manage_signup(p_sheet uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select public.is_admin() or exists (
    select 1 from public.signup_sheets
     where id = p_sheet and member_id = public.current_member_id())
$$;

alter table public.signup_sheets enable row level security;
alter table public.signup_slots  enable row level security;
alter table public.signup_claims enable row level security;

create policy signup_sheets_select on public.signup_sheets for select to authenticated
  using (public.current_member_id() is not null);
create policy signup_sheets_insert on public.signup_sheets for insert to authenticated
  with check (member_id = public.current_member_id());
create policy signup_sheets_update on public.signup_sheets for update to authenticated
  using (public.can_manage_signup(id)) with check (public.can_manage_signup(id));
create policy signup_sheets_delete on public.signup_sheets for delete to authenticated
  using (public.can_manage_signup(id));

create policy signup_slots_select on public.signup_slots for select to authenticated
  using (public.current_member_id() is not null);
create policy signup_slots_insert on public.signup_slots for insert to authenticated
  with check (public.can_manage_signup(sheet_id));
create policy signup_slots_update on public.signup_slots for update to authenticated
  using (public.can_manage_signup(sheet_id)) with check (public.can_manage_signup(sheet_id));
create policy signup_slots_delete on public.signup_slots for delete to authenticated
  using (public.can_manage_signup(sheet_id));

create policy signup_claims_select on public.signup_claims for select to authenticated
  using (public.current_member_id() is not null);
create policy signup_claims_insert on public.signup_claims for insert to authenticated
  with check (member_id = public.current_member_id());
create policy signup_claims_update on public.signup_claims for update to authenticated
  using (member_id = public.current_member_id())
  with check (member_id = public.current_member_id());
create policy signup_claims_delete on public.signup_claims for delete to authenticated
  using (member_id = public.current_member_id()
         or public.can_manage_signup((select sheet_id from public.signup_slots where id = slot_id)));

create or replace function public.signup_sheets_touch()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end;
$$;
drop trigger if exists signup_sheets_touch on public.signup_sheets;
create trigger signup_sheets_touch before update on public.signup_sheets
  for each row execute function public.signup_sheets_touch();

-- A spot can't take more people than it has room for. The slot row is locked so
-- two ladies tapping the last spot at the same moment can't both get it.
create or replace function public.signup_claim_capacity()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_cap int; v_taken int;
begin
  select capacity into v_cap from public.signup_slots where id = NEW.slot_id for update;
  if v_cap is null then raise exception 'slot_not_found'; end if;
  select count(*) into v_taken from public.signup_claims where slot_id = NEW.slot_id;
  if v_taken >= v_cap then raise exception 'slot_full'; end if;
  return NEW;
end;
$$;
revoke execute on function public.signup_claim_capacity() from public, anon, authenticated;
drop trigger if exists signup_claims_capacity on public.signup_claims;
create trigger signup_claims_capacity before insert on public.signup_claims
  for each row execute function public.signup_claim_capacity();

-- Create or edit a sheet and its spots in one step. p_slots is the full, ordered
-- list: [{ "id": <existing or null>, "label", "slot_date", "capacity" }]. Spots left
-- out are removed (with their sign-ups). Runs as the caller, so the policies above
-- decide what's allowed.
create or replace function public.save_signup_sheet(
  p_id uuid, p_kind text, p_title text, p_details text, p_location text,
  p_event_date date, p_slots jsonb)
returns uuid language plpgsql security invoker set search_path = public
as $$
declare
  v_id uuid := p_id;
  v_slot jsonb;
  v_pos int := 0;
  v_keep uuid[] := '{}';
  v_slot_id uuid;
begin
  if public.current_member_id() is null then raise exception 'not authenticated'; end if;
  if jsonb_typeof(p_slots) <> 'array' or jsonb_array_length(p_slots) = 0 then
    raise exception 'no_slots';
  end if;

  if v_id is null then
    insert into public.signup_sheets (member_id, kind, title, details, location, event_date)
    values (public.current_member_id(), p_kind, p_title, p_details, p_location, p_event_date)
    returning id into v_id;
  else
    update public.signup_sheets
       set kind = p_kind, title = p_title, details = p_details,
           location = p_location, event_date = p_event_date
     where id = v_id;
    if not found then raise exception 'not_allowed'; end if;
  end if;

  for v_slot in select * from jsonb_array_elements(p_slots) loop
    v_slot_id := nullif(v_slot->>'id', '')::uuid;
    if v_slot_id is not null then
      update public.signup_slots
         set label = v_slot->>'label',
             slot_date = nullif(v_slot->>'slot_date', '')::date,
             capacity = coalesce((v_slot->>'capacity')::int, 1),
             position = v_pos
       where id = v_slot_id and sheet_id = v_id;
      if not found then v_slot_id := null; end if;
    end if;
    if v_slot_id is null then
      insert into public.signup_slots (sheet_id, label, slot_date, capacity, position)
      values (v_id, v_slot->>'label', nullif(v_slot->>'slot_date', '')::date,
              coalesce((v_slot->>'capacity')::int, 1), v_pos)
      returning id into v_slot_id;
    end if;
    v_keep := v_keep || v_slot_id;
    v_pos := v_pos + 1;
  end loop;

  delete from public.signup_slots where sheet_id = v_id and not (id = any(v_keep));
  return v_id;
end;
$$;
revoke execute on function public.save_signup_sheet(uuid, text, text, text, text, date, jsonb) from public, anon;
grant execute on function public.save_signup_sheet(uuid, text, text, text, text, date, jsonb) to authenticated;

-- New sheet: a "New Sign-Up" card in Front Porch (tap opens it) and a push to
-- everyone but the organizer.
create or replace function public.notify_new_signup()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_name text;
begin
  select display_name into v_name from public.members where id = NEW.member_id;
  perform public.post_comms('signup_new', coalesce(v_name, 'Someone') || ' posted a sign-up: ' || NEW.title,
    jsonb_build_object('signup_id', NEW.id, 'title', NEW.title, 'signup_kind', NEW.kind,
                       'event_date', NEW.event_date, 'name', v_name),
    NEW.member_id);
  perform public.ping_push(jsonb_build_object(
    'kind', 'signup',
    'push_title', coalesce(v_name, 'Someone') || ' posted a sign-up',
    'push_body', NEW.title,
    'exclude_member', NEW.member_id));
  return NEW;
end;
$$;
revoke execute on function public.notify_new_signup() from public, anon, authenticated;
drop trigger if exists signup_sheets_notify_new on public.signup_sheets;
create trigger signup_sheets_notify_new after insert on public.signup_sheets
  for each row execute function public.notify_new_signup();

-- Keep the Front Porch card in step with edits, and remove it with the sheet.
create or replace function public.sync_signup_card()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if TG_OP = 'DELETE' then
    delete from public.messages where kind = 'signup_new' and meta->>'signup_id' = OLD.id::text;
    return OLD;
  end if;
  if NEW.title is distinct from OLD.title or NEW.kind is distinct from OLD.kind
     or NEW.event_date is distinct from OLD.event_date then
    update public.messages
       set meta = meta || jsonb_build_object('title', NEW.title, 'signup_kind', NEW.kind,
                                             'event_date', NEW.event_date)
     where kind = 'signup_new' and meta->>'signup_id' = NEW.id::text;
  end if;
  return NEW;
end;
$$;
revoke execute on function public.sync_signup_card() from public, anon, authenticated;
drop trigger if exists signup_sheets_sync_card on public.signup_sheets;
create trigger signup_sheets_sync_card after update or delete on public.signup_sheets
  for each row execute function public.sync_signup_card();

-- "Tue, Jan 5: Dinner" for a dated spot, or just the label.
create or replace function public.signup_slot_text(p_label text, p_date date)
returns text language sql immutable as $$
  select case when p_date is null then p_label
              else to_char(p_date, 'Dy, Mon FMDD') || ': ' || p_label end
$$;

-- Tell the organizer when someone signs up, or takes herself off a spot. (When the
-- organizer removes a person, or a whole spot or sheet goes, nobody is pinged.)
create or replace function public.notify_signup_claim()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  c record;
  v_owner uuid; v_title text; v_label text; v_date date; v_name text;
  v_body text;
begin
  if TG_OP = 'DELETE' then c := OLD; else c := NEW; end if;
  if TG_OP = 'DELETE' and public.current_member_id() is distinct from OLD.member_id then
    return OLD;
  end if;
  select s.member_id, s.title, sl.label, sl.slot_date
    into v_owner, v_title, v_label, v_date
    from public.signup_slots sl join public.signup_sheets s on s.id = sl.sheet_id
   where sl.id = c.slot_id;
  if v_owner is null or v_owner = c.member_id then
    return null;
  end if;
  select display_name into v_name from public.members where id = c.member_id;
  v_body := public.signup_slot_text(v_label, v_date)
            || case when TG_OP = 'INSERT' and nullif(trim(c.note), '') is not null
                    then ' (' || trim(c.note) || ')' else '' end
            || '. ' || v_title;
  perform public.ping_push(jsonb_build_object(
    'kind', 'signup',
    'push_title', coalesce(v_name, 'Someone')
                  || case when TG_OP = 'INSERT' then ' signed up' else ' dropped out' end,
    'push_body', v_body,
    'only_members', jsonb_build_array(v_owner)));
  return null;
end;
$$;
revoke execute on function public.notify_signup_claim() from public, anon, authenticated;
drop trigger if exists signup_claims_notify on public.signup_claims;
create trigger signup_claims_notify after insert or delete on public.signup_claims
  for each row execute function public.notify_signup_claim();

alter publication supabase_realtime add table public.signup_sheets;
alter publication supabase_realtime add table public.signup_slots;
alter publication supabase_realtime add table public.signup_claims;
