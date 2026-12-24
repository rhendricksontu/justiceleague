-- Push security hardening.
--   1. The send-push webhook secret is no longer written into SQL. It lives in Supabase
--      Vault (name: push_trigger_secret) and is read at run time, so it never appears in
--      this (public) repo. The previously committed value has been rotated and no longer
--      works.
--   2. ping_push can only be called from inside the database (triggers, cron, and the
--      security-definer functions that already use it), not by app users over the API.
--   3. The chat and event triggers go through ping_push instead of carrying their own copy.

create or replace function public.push_trigger_secret()
returns text language sql stable security definer set search_path = public, vault
as $$ select decrypted_secret from vault.decrypted_secrets where name = 'push_trigger_secret' limit 1 $$;
revoke execute on function public.push_trigger_secret() from public, anon, authenticated;

create or replace function public.ping_push(payload jsonb)
returns void language plpgsql security definer set search_path = public
as $$
begin
  perform net.http_post(
    url := 'https://wytyadbseoebundfsftw.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-webhook-secret', coalesce(public.push_trigger_secret(), '')
    ),
    body := payload
  );
end;
$$;
revoke execute on function public.ping_push(jsonb) from public, anon, authenticated;

create or replace function public.notify_new_message()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if NEW.kind is distinct from 'user' then return NEW; end if;
  perform public.ping_push(jsonb_build_object('message_id', NEW.id));
  return NEW;
end;
$$;

create or replace function public.notify_new_event()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.ping_push(jsonb_build_object('event_id', NEW.id));
  perform public.post_comms('event_created', 'New event: ' || NEW.title,
    jsonb_build_object('event_id', NEW.id, 'title', NEW.title, 'starts_at', NEW.starts_at,
                       'ends_at', NEW.ends_at, 'location', NEW.location, 'recurrence', NEW.recurrence),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
