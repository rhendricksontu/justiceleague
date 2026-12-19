-- Trivia clown rules (added alongside the existing master-sweep clowning, which
-- clowns the question master when everyone answered correctly — see update_master_clown).
--
--   Rule 1: If exactly ONE person answered correctly, clown every active member
--           except the question master and that one correct answerer — including
--           members who never answered at all.
--   Rule 2: If exactly ONE person answered wrong (and at least one got it right),
--           clown that one wrong answerer.
--
-- Evaluated only once a question is FULLY graded (no response left ungraded), so
-- partial grading never clowns anyone prematurely. The rules are ADDITIVE — they set
-- `clowned = true` and never un-clown, so they don't fight the master's manual
-- clowning. Clowns tally into clown_count and clear when the next question posts,
-- exactly like every other clowning.
create or replace function public.apply_trivia_clown_rules()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  v_qid            uuid := coalesce(NEW.question_id, OLD.question_id);
  v_master         uuid;
  v_total          int;
  v_ungraded       int;
  v_correct        int;
  v_wrong          int;
  v_correct_member uuid;
  v_wrong_member   uuid;
begin
  select created_by into v_master from public.trivia_questions where id = v_qid;
  if v_master is null then return null; end if;   -- question gone (e.g. restart)

  select count(*),
         count(*) filter (where is_correct is null),
         count(*) filter (where is_correct is true),
         count(*) filter (where is_correct is false)
    into v_total, v_ungraded, v_correct, v_wrong
    from public.trivia_responses
    where question_id = v_qid;

  -- Only act on a fully-graded question that has at least one response.
  if v_total = 0 or v_ungraded > 0 then
    return null;
  end if;

  -- Rule 1 — exactly one correct → clown every active member but the master and that one.
  if v_correct = 1 then
    select member_id into v_correct_member
      from public.trivia_responses
      where question_id = v_qid and is_correct is true
      limit 1;
    update public.members
       set clowned = true
     where is_active
       and id <> v_master
       and id <> v_correct_member
       and not clowned;
  end if;

  -- Rule 2 — exactly one wrong (and someone got it right) → clown that one.
  if v_wrong = 1 and v_correct >= 1 then
    select member_id into v_wrong_member
      from public.trivia_responses
      where question_id = v_qid and is_correct is false
      limit 1;
    update public.members
       set clowned = true
     where id = v_wrong_member
       and id <> v_master
       and not clowned;
  end if;

  return null;
end;
$$;

drop trigger if exists trg_trivia_clown_rules on public.trivia_responses;
create trigger trg_trivia_clown_rules
  after insert or update or delete on public.trivia_responses
  for each row execute function public.apply_trivia_clown_rules();
