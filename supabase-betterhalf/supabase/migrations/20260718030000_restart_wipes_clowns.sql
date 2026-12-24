-- Restarting trivia throws the round out, so it should also clear any clowns WITHOUT
-- counting them — otherwise a clown left on from the disputed question would score
-- when the fresh question is posted (easy for the master to forget). Since points are
-- only tallied at next-question time, clearing the flags here means nothing is counted.
create or replace function public.restart_trivia(p_day date)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me  uuid;
  v_qid uuid;
begin
  v_me := public.current_member_id();
  if not exists (select 1 from public.members where id = v_me and is_trivia_master) then
    raise exception 'Only the trivia master can restart trivia.';
  end if;
  if p_day < (now() at time zone 'America/Chicago')::date then
    raise exception 'Only today''s trivia can be restarted.';
  end if;

  select id into v_qid from public.trivia_questions where question_date = p_day;
  if v_qid is null then
    return;
  end if;

  -- Clear the day's clowns without tallying (a restart doesn't score).
  update public.members set clowned = false where clowned;

  -- Remove the trivia Comms cards for this question (realtime propagates the delete).
  delete from public.messages
   where kind in ('trivia_new', 'trivia_answered', 'trivia_revealed')
     and (meta ->> 'question_id')::uuid = v_qid;

  -- Delete the question; the answer key and responses cascade away.
  delete from public.trivia_questions where id = v_qid;
end;
$$;
