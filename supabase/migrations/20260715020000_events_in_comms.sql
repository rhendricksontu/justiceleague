-- Ops in Comms: post an announcement card into the chat when an event is created,
-- updated, or cancelled — so calendar activity is visible in the conversation.
-- Created/updated cards carry the event id (navigable to Ops); cancelled does not
-- (the event no longer exists).

-- Fallback member so announcement rows always have a non-null member_id (older
-- clients can't decode a null member). Prefers an admin, else any member.
create or replace function public.system_member()
returns uuid language sql stable security definer set search_path = public
as $$ select id from public.members order by is_admin desc, created_at asc limit 1 $$;

-- Event created → card + existing push.
create or replace function public.notify_new_event()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform net.http_post(
    url := 'https://lwapoxbgtfutugdeudgb.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Imx3YXBveGJndGZ1dHVnZGV1ZGdiIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODMyNzUxNTAsImV4cCI6MjA5ODg1MTE1MH0.yUYHKItYH_oiknkr87KzpLw_PxNROsoZ78IbIl6bZI8',
      'x-webhook-secret', '9fa5014faf2228f972553b4a365b28279e766b688f146718'
    ),
    body := jsonb_build_object('event_id', NEW.id)
  );
  perform public.post_comms('event_created', 'New event: ' || NEW.title,
    jsonb_build_object('event_id', NEW.id, 'title', NEW.title, 'starts_at', NEW.starts_at,
                       'ends_at', NEW.ends_at, 'location', NEW.location),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;

-- Event updated → card + existing push.
create or replace function public.notify_event_updated()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.ping_push(jsonb_build_object('event_id', NEW.id, 'kind', 'updated'));
  perform public.post_comms('event_updated', 'Event updated: ' || NEW.title,
    jsonb_build_object('event_id', NEW.id, 'title', NEW.title, 'starts_at', NEW.starts_at,
                       'ends_at', NEW.ends_at, 'location', NEW.location),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;

-- Event cancelled → card (no event id, not navigable) + existing push.
create or replace function public.notify_event_deleted()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.ping_push(jsonb_build_object(
    'kind', 'deleted', 'event_title', OLD.title, 'starts_at', OLD.starts_at, 'ends_at', OLD.ends_at));
  perform public.post_comms('event_cancelled', 'Event cancelled: ' || OLD.title,
    jsonb_build_object('title', OLD.title, 'starts_at', OLD.starts_at, 'ends_at', OLD.ends_at),
    coalesce(OLD.created_by, public.system_member()));
  return OLD;
end;
$$;
