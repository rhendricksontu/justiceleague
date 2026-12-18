-- Reactions on a League Memo itself (not just its comments). One per member per memo.
create table if not exists public.memo_reactions (
  memo_id    uuid not null references public.army_memos(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  emoji      text not null,
  created_at timestamptz not null default now(),
  primary key (memo_id, member_id)
);

alter table public.memo_reactions enable row level security;
create policy memo_react_select on public.memo_reactions
  for select to authenticated using (public.current_member_id() is not null);
create policy memo_react_insert_own on public.memo_reactions
  for insert to authenticated with check (member_id = public.current_member_id());
create policy memo_react_update_own on public.memo_reactions
  for update to authenticated using (member_id = public.current_member_id())
  with check (member_id = public.current_member_id());
create policy memo_react_delete_own on public.memo_reactions
  for delete to authenticated using (member_id = public.current_member_id());
grant select, insert, update, delete on public.memo_reactions to authenticated;

alter publication supabase_realtime add table public.memo_reactions;
alter table public.memo_reactions replica identity full;
