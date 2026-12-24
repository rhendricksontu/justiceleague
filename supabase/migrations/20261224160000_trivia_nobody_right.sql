-- Trivia clown rule 3: if a fully graded question has answers but NOBODY got it
-- right, every active member except the question master is clowned (same as rule 1
-- with zero correct answerers). Additive, like the other rules.
--
-- Also applies the rule once to the current question, if it already qualifies
-- (Dec 24, 2026: six answers, none correct, nobody clowned).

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

  -- Rule 3 — nobody got it right → clown every active member but the master.
  if v_correct = 0 then
    update public.members
       set clowned = true
     where is_active
       and id <> v_master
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


-- One-time catch-up for the current question.
do $$
declare
  v_q uuid; v_master uuid; v_total int; v_ungraded int; v_correct int;
begin
  select id, created_by into v_q, v_master from public.trivia_questions order by created_at desc limit 1;
  if v_q is null or v_master is null then return; end if;
  select count(*), count(*) filter (where is_correct is null), count(*) filter (where is_correct is true)
    into v_total, v_ungraded, v_correct
    from public.trivia_responses where question_id = v_q;
  if v_total > 0 and v_ungraded = 0 and v_correct = 0 then
    update public.members set clowned = true where is_active and id <> v_master and not clowned;
  end if;
end;
$$;
