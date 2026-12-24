-- All-time clown tally per member (never resets — carries across months). Bumped
-- every time a member transitions into the clown (manual clowning during grading, or
-- the auto-clown when everyone gets it right).
alter table public.members add column if not exists clown_count integer not null default 0;

create or replace function public.bump_clown_count()
returns trigger
language plpgsql
as $$
begin
  if OLD.clowned = false and NEW.clowned = true then
    NEW.clown_count := OLD.clown_count + 1;
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_bump_clown_count on public.members;
create trigger trg_bump_clown_count
  before update of clowned on public.members
  for each row execute function public.bump_clown_count();

-- Anyone currently wearing the clown counts as (at least) one.
update public.members set clown_count = 1 where clowned and clown_count = 0;
