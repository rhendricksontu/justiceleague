-- Trivia in Comms: post announcement messages into the chat when a question is
-- posted, when someone answers, and when answers are revealed — to inform the
-- group and spark discussion right in the conversation.

-- 1) Messages can now be system/announcement rows: no member, a `kind`, and a
--    structured `meta` payload the client renders as a trivia card.
alter table public.messages add column if not exists kind text not null default 'user';
alter table public.messages add column if not exists meta jsonb;
alter table public.messages alter column member_id drop not null;

-- 2) The generic "New Message" push fires only for real user messages — trivia
--    already has its own dedicated push notifications, so we don't double-notify.
create or replace function public.notify_new_message()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if NEW.kind is distinct from 'user' then return NEW; end if;
  perform net.http_post(
    url := 'https://lwapoxbgtfutugdeudgb.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Imx3YXBveGJndGZ1dHVnZGV1ZGdiIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODMyNzUxNTAsImV4cCI6MjA5ODg1MTE1MH0.yUYHKItYH_oiknkr87KzpLw_PxNROsoZ78IbIl6bZI8',
      'x-webhook-secret', '9fa5014faf2228f972553b4a365b28279e766b688f146718'
    ),
    body := jsonb_build_object('message_id', NEW.id)
  );
  return NEW;
end;
$$;

-- 3) Helper: drop an announcement message into comms.
create or replace function public.post_comms(p_kind text, p_body text, p_meta jsonb)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.messages (member_id, kind, body, meta)
  values (null, p_kind, p_body, p_meta);
end;
$$;

-- 4) New question posted → post the question card (plus the existing push).
create or replace function public.notify_new_trivia()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.ping_push(jsonb_build_object('question_id', NEW.id, 'kind', 'new'));
  perform public.post_comms('trivia_new', NEW.prompt,
    jsonb_build_object('question_id', NEW.id, 'prompt', NEW.prompt));
  return NEW;
end;
$$;

-- 5) Answer submitted → "{name} answered" (no answer shown) + existing push.
create or replace function public.notify_answer_submitted()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_name text;
begin
  perform public.ping_push(jsonb_build_object('response_id', NEW.id));
  select display_name into v_name from public.members where id = NEW.member_id;
  perform public.post_comms('trivia_answered', coalesce(v_name, 'Someone') || ' answered',
    jsonb_build_object('question_id', NEW.question_id, 'name', v_name));
  return NEW;
end;
$$;

-- 6) Answers revealed → the correct answer + everyone's answer & grade + push.
create or replace function public.notify_trivia_revealed()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_answer text; v_results jsonb;
begin
  perform public.ping_push(jsonb_build_object('question_id', NEW.id, 'kind', 'revealed'));
  select correct_answer into v_answer from public.trivia_answer_keys where question_id = NEW.id;
  select jsonb_agg(jsonb_build_object('name', m.display_name, 'answer', r.answer, 'correct', r.is_correct)
                   order by m.display_name)
    into v_results
    from public.trivia_responses r
    join public.members m on m.id = r.member_id
    where r.question_id = NEW.id;
  perform public.post_comms('trivia_revealed', 'Trivia answers revealed',
    jsonb_build_object('question_id', NEW.id, 'answer', v_answer, 'results', coalesce(v_results, '[]'::jsonb)));
  return NEW;
end;
$$;
