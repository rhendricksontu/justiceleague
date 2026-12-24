-- One card per burst: when the same person adds or edits several trip details
-- on one event within 10 minutes, they fold into a single chat card (and the
-- group gets one push, not one per item).

create or replace function public.notify_trip_item()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  v_member uuid;
  v_name   text;
  v_event  text;
  v_noun   text;
  v_verb   text;
  v_body   text;
  v_recent public.messages%rowtype;
  v_items  jsonb;
  v_n      int;
  v_meta   jsonb;
begin
  if TG_OP = 'UPDATE' and
     (NEW.title, NEW.from_place, NEW.to_place, NEW.address, NEW.starts_local, NEW.ends_local, NEW.phone, NEW.confirmation)
     is not distinct from
     (OLD.title, OLD.from_place, OLD.to_place, OLD.address, OLD.starts_local, OLD.ends_local, OLD.phone, OLD.confirmation) then
    return NEW;
  end if;

  v_member := coalesce(public.current_member_id(), NEW.member_id);
  select display_name into v_name from public.members where id = v_member;
  select title into v_event from public.events where id = NEW.event_id;
  v_noun := case NEW.kind when 'flight' then 'a flight' when 'lodging' then 'lodging'
                          when 'reservation' then 'a reservation' else 'a plan' end;
  v_verb := case when TG_OP = 'INSERT' then 'added' else 'updated' end;

  -- A recent card from this person about this trip? Fold into it.
  select * into v_recent from public.messages
   where kind = 'trip_update'
     and meta->>'event_id' = NEW.event_id::text
     and meta->>'actor_id' = v_member::text
     and created_at > now() - interval '10 minutes'
   order by created_at desc limit 1;

  if v_recent.id is not null then
    v_items := coalesce(v_recent.meta->'trip_items',
                        jsonb_build_array(jsonb_build_object('id', v_recent.meta->>'trip_item_id',
                                                             'kind', v_recent.meta->>'trip_kind',
                                                             'title', v_recent.meta->>'item_title')));
    -- Replace this item's entry (keeps its place) or append it.
    if exists (select 1 from jsonb_array_elements(v_items) e where e->>'id' = NEW.id::text) then
      select jsonb_agg(case when e->>'id' = NEW.id::text
                            then jsonb_build_object('id', NEW.id, 'kind', NEW.kind, 'title', NEW.title)
                            else e end)
        into v_items from jsonb_array_elements(v_items) e;
    else
      v_items := v_items || jsonb_build_array(jsonb_build_object('id', NEW.id, 'kind', NEW.kind, 'title', NEW.title));
    end if;
    v_n := jsonb_array_length(v_items);
    if v_n = 1 then
      v_body := coalesce(v_name, 'Someone') || ' ' || (v_recent.meta->>'action') || ' ' || v_noun || ': ' || NEW.title;
      update public.messages
         set meta = meta || jsonb_build_object('trip_items', v_items, 'trip_kind', NEW.kind,
                                               'item_title', NEW.title, 'starts_local', NEW.starts_local),
             body = v_body
       where id = v_recent.id;
    else
      v_body := coalesce(v_name, 'Someone') || ' shared ' || v_n || ' trip details';
      update public.messages
         set meta = meta || jsonb_build_object('trip_items', v_items, 'count', v_n, 'action', 'shared'),
             body = v_body
       where id = v_recent.id;
    end if;
    return NEW;
  end if;

  v_body := coalesce(v_name, 'Someone') || ' ' || v_verb || ' ' || v_noun || ': ' || NEW.title;
  v_meta := jsonb_build_object('event_id', NEW.event_id, 'title', v_event, 'trip_item_id', NEW.id,
                               'trip_kind', NEW.kind, 'item_title', NEW.title, 'name', v_name,
                               'actor_id', v_member, 'action', v_verb, 'starts_local', NEW.starts_local,
                               'trip_items', jsonb_build_array(jsonb_build_object('id', NEW.id, 'kind', NEW.kind, 'title', NEW.title)),
                               'count', 1);
  perform public.post_comms('trip_update', v_body, v_meta, coalesce(v_member, public.system_member()));
  perform public.ping_push(jsonb_build_object(
    'kind', 'trip',
    'trip_event_id', NEW.event_id,
    'push_title', coalesce(v_event, 'Trip update'),
    'push_body', v_body,
    'exclude_member', public.current_member_id()));
  return NEW;
end;
$$;

-- A removed item comes off any card that lists it; a card left empty goes away.
create or replace function public.cleanup_trip_cards()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  r record;
  v_items jsonb;
  v_n int;
  v_first jsonb;
begin
  for r in select id, meta from public.messages
            where kind = 'trip_update'
              and (meta->>'trip_item_id' = OLD.id::text
                   or meta->'trip_items' @> jsonb_build_array(jsonb_build_object('id', OLD.id::text)))
  loop
    select coalesce(jsonb_agg(e), '[]'::jsonb) into v_items
      from jsonb_array_elements(coalesce(r.meta->'trip_items', '[]'::jsonb)) e
     where e->>'id' <> OLD.id::text;
    v_n := jsonb_array_length(v_items);
    if v_n = 0 then
      delete from public.messages where id = r.id;
    else
      v_first := v_items->0;
      update public.messages
         set meta = meta || jsonb_build_object('trip_items', v_items, 'count', v_n,
                                               'trip_item_id', v_first->>'id',
                                               'trip_kind', v_first->>'kind',
                                               'item_title', v_first->>'title'),
             body = coalesce(r.meta->>'name', 'Someone') ||
                    case when v_n > 1 then ' shared ' || v_n || ' trip details'
                         else ' shared a trip detail: ' || (v_first->>'title') end
       where id = r.id;
    end if;
  end loop;
  return OLD;
end;
$$;
