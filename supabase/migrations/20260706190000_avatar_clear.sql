-- Let members clear their avatar back to the default. Tapping your own avatar
-- in the picker sends no argument (nil from the client), so default it to NULL
-- instead of failing the call.
create or replace function public.set_my_avatar(new_avatar text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if public.current_member_id() is null then
    raise exception 'not authenticated';
  end if;
  update public.members set avatar = new_avatar
   where id = public.current_member_id();
end;
$$;

grant execute on function public.set_my_avatar(text) to authenticated;
