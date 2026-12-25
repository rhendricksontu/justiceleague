-- Venmo usernames, so shared-cost settle-ups can open Venmo with the amount filled
-- in. Optional, visible to the group like the rest of the member list, and set only
-- by the member themselves.

alter table public.members add column if not exists venmo text;
alter table public.members drop constraint if exists members_venmo_format;
alter table public.members add constraint members_venmo_format
  check (venmo is null or venmo ~ '^[A-Za-z0-9_-]{5,30}$');

create or replace function public.set_my_venmo(p_venmo text)
returns void language plpgsql security definer set search_path = public
as $$
declare
  v text := nullif(btrim(ltrim(btrim(coalesce(p_venmo, '')), '@')), '');
begin
  if public.current_member_id() is null then
    raise exception 'not signed in';
  end if;
  if v is not null and v !~ '^[A-Za-z0-9_-]{5,30}$' then
    raise exception 'Venmo usernames are 5 to 30 letters, numbers, dashes or underscores';
  end if;
  update public.members set venmo = v where id = public.current_member_id();
end;
$$;

revoke all on function public.set_my_venmo(text) from public, anon;
grant execute on function public.set_my_venmo(text) to authenticated;
