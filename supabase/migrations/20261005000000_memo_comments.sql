-- Comments + reactions on League Memos. Mirrors the Comms messages/message_reactions
-- design but on its own tables, so memo discussion never leaks into the group chat or
-- its unread badge.

create table if not exists public.memo_comments (
  id         uuid primary key default gen_random_uuid(),
  memo_id    uuid not null references public.army_memos(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 4000),
  created_at timestamptz not null default now(),
  edited_at  timestamptz
);
create index if not exists idx_memo_comments_memo on public.memo_comments (memo_id, created_at);

alter table public.memo_comments enable row level security;
create policy memo_comments_select on public.memo_comments
  for select to authenticated using (public.current_member_id() is not null);
create policy memo_comments_insert on public.memo_comments
  for insert to authenticated with check (member_id = public.current_member_id());
create policy memo_comments_update_own on public.memo_comments
  for update to authenticated using (member_id = public.current_member_id())
  with check (member_id = public.current_member_id());
create policy memo_comments_delete_own on public.memo_comments
  for delete to authenticated using (member_id = public.current_member_id());
grant select, insert, update, delete on public.memo_comments to authenticated;

alter publication supabase_realtime add table public.memo_comments;
alter table public.memo_comments replica identity full;

-- One reaction per member per comment (upsert replaces it), like message_reactions.
create table if not exists public.memo_comment_reactions (
  comment_id uuid not null references public.memo_comments(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  emoji      text not null,
  created_at timestamptz not null default now(),
  primary key (comment_id, member_id)
);

alter table public.memo_comment_reactions enable row level security;
create policy memo_reactions_select on public.memo_comment_reactions
  for select to authenticated using (public.current_member_id() is not null);
create policy memo_reactions_insert_own on public.memo_comment_reactions
  for insert to authenticated with check (member_id = public.current_member_id());
create policy memo_reactions_update_own on public.memo_comment_reactions
  for update to authenticated using (member_id = public.current_member_id())
  with check (member_id = public.current_member_id());
create policy memo_reactions_delete_own on public.memo_comment_reactions
  for delete to authenticated using (member_id = public.current_member_id());
grant select, insert, update, delete on public.memo_comment_reactions to authenticated;

alter publication supabase_realtime add table public.memo_comment_reactions;
alter table public.memo_comment_reactions replica identity full;
