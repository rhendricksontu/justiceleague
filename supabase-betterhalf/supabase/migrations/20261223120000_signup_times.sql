-- Sign-ups get times.
--   Meal Train  one day or a range of days, one or more spots per day (e.g. Dinner,
--               optionally with a drop-off window)
--   Time Slots  one day or a range of days, with timed slots each day (charity
--               shifts, volunteering); replaces the old catch-all "other" kind
--   Event       happens on a date at a time (a potluck); people sign up for items
--               or jobs, which have no times of their own
-- Slots carry an optional start/end time; sheets carry an optional event start/end.

alter table public.signup_slots
  add column if not exists start_time time,
  add column if not exists end_time   time;

alter table public.signup_sheets
  add column if not exists event_time     time,
  add column if not exists event_end_time time;

update public.signup_sheets set kind = 'shifts' where kind = 'other';
alter table public.signup_sheets drop constraint if exists signup_sheets_kind_check;
alter table public.signup_sheets add constraint signup_sheets_kind_check
  check (kind in ('meal_train','shifts','event'));

drop index if exists idx_signup_slots_sheet;
create index if not exists idx_signup_slots_sheet on public.signup_slots (sheet_id, slot_date, start_time, position);

-- Create or edit a sheet and its spots in one step. p_slots is the full, ordered
-- list: [{ "id", "label", "slot_date", "start_time", "end_time", "capacity" }].
-- Spots left out are removed (with their sign-ups). Runs as the caller, so the
-- row policies decide what's allowed.
drop function if exists public.save_signup_sheet(uuid, text, text, text, text, date, jsonb);
create or replace function public.save_signup_sheet(
  p_id uuid, p_kind text, p_title text, p_details text, p_location text,
  p_event_date date, p_event_time time, p_event_end_time time, p_slots jsonb)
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
  if jsonb_array_length(p_slots) > 400 then raise exception 'too_many_slots'; end if;

  if v_id is null then
    insert into public.signup_sheets (member_id, kind, title, details, location,
                                      event_date, event_time, event_end_time)
    values (public.current_member_id(), p_kind, p_title, p_details, p_location,
            p_event_date, p_event_time, p_event_end_time)
    returning id into v_id;
  else
    update public.signup_sheets
       set kind = p_kind, title = p_title, details = p_details, location = p_location,
           event_date = p_event_date, event_time = p_event_time, event_end_time = p_event_end_time
     where id = v_id;
    if not found then raise exception 'not_allowed'; end if;
  end if;

  for v_slot in select * from jsonb_array_elements(p_slots) loop
    v_slot_id := nullif(v_slot->>'id', '')::uuid;
    if v_slot_id is not null then
      update public.signup_slots
         set label = v_slot->>'label',
             slot_date = nullif(v_slot->>'slot_date', '')::date,
             start_time = nullif(v_slot->>'start_time', '')::time,
             end_time = nullif(v_slot->>'end_time', '')::time,
             capacity = coalesce((v_slot->>'capacity')::int, 1),
             position = v_pos
       where id = v_slot_id and sheet_id = v_id;
      if not found then v_slot_id := null; end if;
    end if;
    if v_slot_id is null then
      insert into public.signup_slots (sheet_id, label, slot_date, start_time, end_time, capacity, position)
      values (v_id, v_slot->>'label', nullif(v_slot->>'slot_date', '')::date,
              nullif(v_slot->>'start_time', '')::time, nullif(v_slot->>'end_time', '')::time,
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
revoke execute on function public.save_signup_sheet(uuid, text, text, text, text, date, time, time, jsonb) from public, anon;
grant execute on function public.save_signup_sheet(uuid, text, text, text, text, date, time, time, jsonb) to authenticated;

-- The chat card shows the event's date and time.
create or replace function public.notify_new_signup()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_name text;
begin
  select display_name into v_name from public.members where id = NEW.member_id;
  perform public.post_comms('signup_new', coalesce(v_name, 'Someone') || ' posted a sign-up: ' || NEW.title,
    jsonb_build_object('signup_id', NEW.id, 'title', NEW.title, 'signup_kind', NEW.kind,
                       'event_date', NEW.event_date, 'event_time', NEW.event_time, 'name', v_name),
    NEW.member_id);
  perform public.ping_push(jsonb_build_object(
    'kind', 'signup',
    'push_title', coalesce(v_name, 'Someone') || ' posted a sign-up',
    'push_body', NEW.title,
    'exclude_member', NEW.member_id));
  return NEW;
end;
$$;

create or replace function public.sync_signup_card()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if TG_OP = 'DELETE' then
    delete from public.messages where kind = 'signup_new' and meta->>'signup_id' = OLD.id::text;
    return OLD;
  end if;
  if NEW.title is distinct from OLD.title or NEW.kind is distinct from OLD.kind
     or NEW.event_date is distinct from OLD.event_date or NEW.event_time is distinct from OLD.event_time then
    update public.messages
       set meta = meta || jsonb_build_object('title', NEW.title, 'signup_kind', NEW.kind,
                                             'event_date', NEW.event_date, 'event_time', NEW.event_time)
     where kind = 'signup_new' and meta->>'signup_id' = NEW.id::text;
  end if;
  return NEW;
end;
$$;

-- "Tue, Jan 5, 5:00 PM: Dinner" (date and time when the spot has them).
drop function if exists public.signup_slot_text(text, date);
create or replace function public.signup_slot_text(p_label text, p_date date, p_time time)
returns text language sql immutable as $$
  select concat_ws(': ',
           nullif(concat_ws(', ',
             case when p_date is not null then to_char(p_date, 'Dy, Mon FMDD') end,
             case when p_time is not null then ltrim(to_char(p_time, 'FMHH12:MI AM')) end), ''),
           p_label)
$$;

create or replace function public.notify_signup_claim()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  c record;
  v_owner uuid; v_title text; v_label text; v_date date; v_time time; v_name text;
  v_body text;
begin
  if TG_OP = 'DELETE' then c := OLD; else c := NEW; end if;
  if TG_OP = 'DELETE' and public.current_member_id() is distinct from OLD.member_id then
    return null;
  end if;
  select s.member_id, s.title, sl.label, sl.slot_date, sl.start_time
    into v_owner, v_title, v_label, v_date, v_time
    from public.signup_slots sl join public.signup_sheets s on s.id = sl.sheet_id
   where sl.id = c.slot_id;
  if v_owner is null or v_owner = c.member_id then
    return null;
  end if;
  select display_name into v_name from public.members where id = c.member_id;
  v_body := public.signup_slot_text(v_label, v_date, v_time)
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
