-- In-app account deletion (App Store guideline 5.1.1(v)).
-- A signed-in member deletes their own account: the members row goes exactly as
-- it does when an admin deletes a member (the same on-delete cascade / set null
-- rules apply to their chat, picks, RSVPs, reading progress, etc.), and the
-- Supabase auth user anchored to it is removed so the session can't be reused.
-- The last active admin can't delete themselves, so the group is never left
-- without someone who can manage the roster.
create or replace function public.delete_my_account()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.current_member_id();
  my_auth uuid;
  am_admin boolean;
begin
  if me is null then
    raise exception 'not authenticated';
  end if;

  select auth_user_id, is_admin into my_auth, am_admin
    from public.members where id = me;

  if am_admin and not exists (
    select 1 from public.members where is_admin and is_active and id <> me
  ) then
    raise exception 'last_admin';
  end if;

  delete from public.members where id = me;
  delete from auth.users where id = coalesce(my_auth, auth.uid());
end;
$$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
