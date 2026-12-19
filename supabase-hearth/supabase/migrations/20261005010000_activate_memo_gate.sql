-- The group is now on a build with the League Memo UI, so enforce the memo gate
-- server-side: a member cannot insert a trivia answer until they've filed that day's
-- memo. (The has_memo_for_question helper was deployed earlier but intentionally not
-- wired into the policy until everyone could file a memo in-app.)
drop policy if exists responses_insert on public.trivia_responses;
create policy responses_insert on public.trivia_responses
  for insert to authenticated
  with check (
    member_id = public.current_member_id()
    and not public.question_revealed(question_id)
    and public.has_memo_for_question(question_id)
  );
