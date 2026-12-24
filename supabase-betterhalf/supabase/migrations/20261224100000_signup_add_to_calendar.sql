-- Creating a sign-up can also put it on the calendar: save_signup_sheet takes an
-- optional start/end and creates the linked event in the same step. That event
-- skips its own "New event" chat card and push, since the sign-up announces itself.

create or replace function public.notify_new_event()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if coalesce(current_setting('app.quiet_event', true), '') = 'on' then
    return NEW;
  end if;
  perform public.ping_push(jsonb_build_object('event_id', NEW.id));
  perform public.post_comms('event_created', 'New event: ' || NEW.title,
    jsonb_build_object('event_id', NEW.id, 'title', NEW.title, 'starts_at', NEW.starts_at,
                       'ends_at', NEW.ends_at, 'location', NEW.location, 'recurrence', NEW.recurrence),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;

drop function if exists public.save_signup_sheet(uuid, text, text, text, text, date, time, time, uuid, jsonb);
create or replace function public.save_signup_sheet(
  p_id uuid, p_kind text, p_title text, p_details text, p_location text,
  p_event_date date, p_event_time time, p_event_end_time time, p_event_id uuid, p_slots jsonb,
  p_calendar_start timestamptz default null, p_calendar_end timestamptz default null)
returns uuid language plpgsql security invoker set search_path = public
as $$
declare
  v_id uuid := p_id;
  v_event uuid := p_event_id;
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

  -- "Add to the calendar": create the event here, quietly (the sign-up's own chat
  -- card and push announce it), and link the sheet to it.
  if v_event is null and p_calendar_start is not null then
    if p_calendar_end is null or p_calendar_end <= p_calendar_start then
      raise exception 'bad_calendar_time';
    end if;
    perform set_config('app.quiet_event', 'on', true);
    insert into public.events (created_by, title, location, starts_at, ends_at, recurrence)
    values (public.current_member_id(), p_title, p_location, p_calendar_start, p_calendar_end, 'none')
    returning id into v_event;
    perform set_config('app.quiet_event', 'off', true);
  end if;

  if v_id is null then
    insert into public.signup_sheets (member_id, kind, title, details, location,
                                      event_date, event_time, event_end_time, event_id)
    values (public.current_member_id(), p_kind, p_title, p_details, p_location,
            p_event_date, p_event_time, p_event_end_time, v_event)
    returning id into v_id;
  else
    update public.signup_sheets
       set kind = p_kind, title = p_title, details = p_details, location = p_location,
           event_date = p_event_date, event_time = p_event_time, event_end_time = p_event_end_time,
           event_id = v_event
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
revoke execute on function public.save_signup_sheet(uuid, text, text, text, text, date, time, time, uuid, jsonb, timestamptz, timestamptz) from public, anon;
grant execute on function public.save_signup_sheet(uuid, text, text, text, text, date, time, time, uuid, jsonb, timestamptz, timestamptz) to authenticated;

