-- Clown avatars: while grading, the trivia master can slap a clown avatar on a
-- way-off answer; and if EVERY response is graded correct, the master auto-earns the
-- clown. All clowns clear the moment the next question is posted.

alter table public.members add column if not exists clowned boolean not null default false;

-- Master-only: toggle a member's clown avatar (used per-response during grading).
create or replace function public.set_member_clowned(p_member uuid, p_clowned boolean)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_master() then
    raise exception 'Only the trivia master can clown a member.';
  end if;
  update public.members set clowned = p_clowned where id = p_member;
end;
$$;
grant execute on function public.set_member_clowned(uuid, boolean) to authenticated;

-- Posting the next question wipes the slate clean.
create or replace function public.reset_clowns_on_new_question()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  update public.members set clowned = false where clowned;
  return null;
end;
$$;
drop trigger if exists trg_reset_clowns on public.trivia_questions;
create trigger trg_reset_clowns
  after insert on public.trivia_questions
  for each row execute function public.reset_clowns_on_new_question();

-- Auto-clown the master when every response to their question is graded correct
-- (and un-clown if a re-grade breaks the sweep).
create or replace function public.update_master_clown()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  v_qid    uuid := coalesce(NEW.question_id, OLD.question_id);
  v_master uuid;
  v_sweep  boolean;
begin
  select created_by into v_master from public.trivia_questions where id = v_qid;
  if v_master is null then return null; end if;   -- question gone (e.g. restart)
  select count(*) > 0 and bool_and(is_correct is true)
    into v_sweep
    from public.trivia_responses where question_id = v_qid;
  update public.members set clowned = coalesce(v_sweep, false) where id = v_master;
  return null;
end;
$$;
drop trigger if exists trg_master_clown on public.trivia_responses;
create trigger trg_master_clown
  after insert or update or delete on public.trivia_responses
  for each row execute function public.update_master_clown();
