-- Backward compatibility: attribute trivia announcement messages to a real
-- member (the trivia master) instead of a null member. Clients that predate the
-- "kind/meta" cards then still decode the row and show its readable body text,
-- rather than failing to decode a null member_id.

create or replace function public.post_comms(p_kind text, p_body text, p_meta jsonb, p_member uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.messages (member_id, kind, body, meta)
  values (p_member, p_kind, p_body, p_meta);
end;
$$;

-- New question → attribute to its creator (the master).
create or replace function public.notify_new_trivia()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.ping_push(jsonb_build_object('question_id', NEW.id, 'kind', 'new'));
  perform public.post_comms('trivia_new', NEW.prompt,
    jsonb_build_object('question_id', NEW.id, 'prompt', NEW.prompt), NEW.created_by);
  return NEW;
end;
$$;

-- Answer submitted → attribute to the question's master (body names the answerer).
create or replace function public.notify_answer_submitted()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_name text; v_master uuid;
begin
  perform public.ping_push(jsonb_build_object('response_id', NEW.id));
  select display_name into v_name from public.members where id = NEW.member_id;
  select created_by into v_master from public.trivia_questions where id = NEW.question_id;
  perform public.post_comms('trivia_answered', coalesce(v_name, 'Someone') || ' answered',
    jsonb_build_object('question_id', NEW.question_id, 'name', v_name), v_master);
  return NEW;
end;
$$;

-- Answers revealed → attribute to the master; include answer + everyone's grade.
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
    jsonb_build_object('question_id', NEW.id, 'answer', v_answer, 'results', coalesce(v_results, '[]'::jsonb)),
    NEW.created_by);
  return NEW;
end;
$$;
