-- Revise clown scoring: points are tallied at END OF DAY — the moment the next
-- question is posted, everyone who is a clown *at that moment* earns one point (and
-- their clown clears for the new round). This gives the trivia master all-day runway
-- to add/remove clowns while grading without the totals moving until it's locked in.

-- Stop counting on every clown toggle.
drop trigger if exists trg_bump_clown_count on public.members;
drop function if exists public.bump_clown_count();

-- Tally the day's clowns when the next question is posted, then clear them.
create or replace function public.reset_clowns_on_new_question()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  update public.members
     set clown_count = clown_count + 1,
         clowned = false
   where clowned;
  return null;
end;
$$;

-- Counts accrued under the old per-toggle rule aren't end-of-day tallies, so reset
-- them. Current clown flags are kept and will be tallied at the next question.
update public.members set clown_count = 0;
