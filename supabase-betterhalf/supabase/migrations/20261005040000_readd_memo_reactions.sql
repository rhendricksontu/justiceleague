-- Re-add memo reactions WITHOUT making the table look like a junction to PostgREST.
-- Surrogate primary key + a plain unique INDEX on (memo_id, member_id) gives us the
-- "one reaction per member per memo" rule (and ON CONFLICT target for upsert) without a
-- composite PK/unique-constraint, so PostgREST keeps the army_memos↔members relationship
-- unambiguous and the memo board's member embed keeps working.
create table if not exists public.memo_reactions (
  id         uuid primary key default gen_random_uuid(),
  memo_id    uuid not null references public.army_memos(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  emoji      text not null,
  created_at timestamptz not null default now()
);
create unique index if not exists memo_reactions_memo_member_uniq
  on public.memo_reactions (memo_id, member_id);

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
