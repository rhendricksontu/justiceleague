-- The "answers revealed" Comms card snapshots each response's grade at reveal time,
-- but grading happens *after* the reveal — so the card was frozen with every grade
-- null (rendered as the dash/ungraded icon). Keep the card's results in sync with the
-- responses so it shows who was right/wrong as the master grades (live), and backfill
-- the existing revealed cards from current grades.

create or replace function public.sync_revealed_card()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_qid uuid := coalesce(NEW.question_id, OLD.question_id);
  v_results jsonb;
begin
  select jsonb_agg(
           jsonb_build_object('name', m.display_name, 'answer', r.answer, 'correct', r.is_correct)
           order by m.display_name)
    into v_results
    from public.trivia_responses r
    join public.members m on m.id = r.member_id
   where r.question_id = v_qid;

  -- Only touches a card if this question has actually been revealed.
  update public.messages
     set meta = jsonb_set(coalesce(meta, '{}'::jsonb), '{results}', coalesce(v_results, '[]'::jsonb))
   where kind = 'trivia_revealed'
     and (meta ->> 'question_id')::uuid = v_qid;

  return null;
end;
$$;

drop trigger if exists trg_sync_revealed_card on public.trivia_responses;
create trigger trg_sync_revealed_card
  after insert or update or delete on public.trivia_responses
  for each row execute function public.sync_revealed_card();

-- Backfill: rebuild every existing revealed card's results from current grades.
update public.messages msg
   set meta = jsonb_set(
     coalesce(msg.meta, '{}'::jsonb),
     '{results}',
     coalesce((
       select jsonb_agg(
                jsonb_build_object('name', m.display_name, 'answer', r.answer, 'correct', r.is_correct)
                order by m.display_name)
         from public.trivia_responses r
         join public.members m on m.id = r.member_id
        where r.question_id = (msg.meta ->> 'question_id')::uuid
     ), '[]'::jsonb))
 where msg.kind = 'trivia_revealed'
   and msg.meta ? 'question_id';
