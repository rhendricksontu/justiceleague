-- Per-section "last seen" markers so Ops (events) and Intel (trivia) can show
-- unread badges the same way Comms (chat) already does, and so the home-screen
-- app-icon badge can clear once the member is caught up on everything.
--
-- Existing rows get now() (via the column default), so members are treated as
-- caught up as of this migration instead of being badged for the whole backlog.
alter table public.members
  add column if not exists events_last_seen_at timestamptz not null default now();
alter table public.members
  add column if not exists trivia_last_seen_at timestamptz not null default now();

-- ---------------------------------------------------------------------------
-- Events: how many events (from someone else) landed since the caller last
-- opened the Ops tab.
create or replace function public.mark_events_read()
returns void language plpgsql security definer set search_path = public
as $$
begin
  if public.current_member_id() is null then raise exception 'not authenticated'; end if;
  update public.members set events_last_seen_at = now() where id = public.current_member_id();
end;
$$;

grant execute on function public.mark_events_read() to authenticated;

create or replace function public.events_unread_count()
returns integer language sql stable security definer set search_path = public
as $$
  select count(*)::int
  from public.events e
  where e.created_by is distinct from public.current_member_id()
    and e.created_at > coalesce(
      (select events_last_seen_at from public.members where id = public.current_member_id()),
      'epoch'::timestamptz
    )
$$;

grant execute on function public.events_unread_count() to authenticated;

-- ---------------------------------------------------------------------------
-- Trivia: how many questions (posted by someone else, i.e. the master) landed
-- since the caller last opened the Intel tab.
create or replace function public.mark_trivia_read()
returns void language plpgsql security definer set search_path = public
as $$
begin
  if public.current_member_id() is null then raise exception 'not authenticated'; end if;
  update public.members set trivia_last_seen_at = now() where id = public.current_member_id();
end;
$$;

grant execute on function public.mark_trivia_read() to authenticated;

create or replace function public.trivia_unread_count()
returns integer language sql stable security definer set search_path = public
as $$
  select count(*)::int
  from public.trivia_questions q
  where q.created_by is distinct from public.current_member_id()
    and q.created_at > coalesce(
      (select trivia_last_seen_at from public.members where id = public.current_member_id()),
      'epoch'::timestamptz
    )
$$;

grant execute on function public.trivia_unread_count() to authenticated;

-- Let the client watch new questions in real time (events + messages already are).
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'trivia_questions'
  ) then
    alter publication supabase_realtime add table public.trivia_questions;
  end if;
end$$;
