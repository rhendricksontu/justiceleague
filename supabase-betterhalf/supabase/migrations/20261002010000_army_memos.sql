-- Army Memo: a daily check-in each member writes describing what they have going on
-- that day. Shared with the whole group (everyone reads everyone's). A member must
-- submit the day's memo before they can answer that day's trivia.

create table if not exists public.army_memos (
  id         uuid primary key default gen_random_uuid(),
  member_id  uuid not null references public.members(id) on delete cascade,
  memo_date  date not null,
  body       text not null check (char_length(body) between 1 and 2000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (member_id, memo_date)
);

create index if not exists idx_army_memos_date on public.army_memos (memo_date);

alter table public.army_memos enable row level security;

-- Shared: any signed-in member reads the whole board.
create policy army_memos_select on public.army_memos
  for select to authenticated
  using (public.current_member_id() is not null);

-- You may write / edit / remove only your own memo.
create policy army_memos_insert on public.army_memos
  for insert to authenticated
  with check (member_id = public.current_member_id());
create policy army_memos_update on public.army_memos
  for update to authenticated
  using (member_id = public.current_member_id())
  with check (member_id = public.current_member_id());
create policy army_memos_delete on public.army_memos
  for delete to authenticated
  using (member_id = public.current_member_id());

grant select, insert, update, delete on public.army_memos to authenticated;

-- Realtime so the Memo tab updates live as the group checks in.
alter publication supabase_realtime add table public.army_memos;
alter table public.army_memos replica identity full;

-- ---------------------------------------------------------------------------
-- Gate: a member must have submitted the day's memo before answering that day's
-- trivia. Enforced in the responses_insert policy (the app also gates in the UI).
-- ---------------------------------------------------------------------------
create or replace function public.has_memo_for_question(p_question uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (
    select 1
    from public.army_memos am
    join public.trivia_questions q on q.id = p_question
    where am.member_id = public.current_member_id()
      and am.memo_date = q.question_date
  );
$$;
grant execute on function public.has_memo_for_question(uuid) to authenticated;

-- NOTE: the hard server-side gate (adding has_memo_for_question to the responses_insert
-- policy) is deliberately NOT applied here — it would block trivia answers for anyone
-- still on a build without the memo UI. It ships as a separate migration once the new
-- build is live. Until then, the app's popup enforces the memo in the UI.
