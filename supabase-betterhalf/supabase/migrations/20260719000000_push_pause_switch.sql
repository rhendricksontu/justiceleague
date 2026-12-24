-- Server-side kill switch for push notifications. The send-push edge function checks
-- this flag and returns early when paused — so pushes can be paused/resumed instantly
-- with no app update or redeploy (just flip the flag). Starts PAUSED per request.
create table if not exists public.app_config (
  id            int primary key default 1,
  pushes_paused boolean not null default false,
  check (id = 1)
);

alter table public.app_config enable row level security;
-- No policies: only the service role (which bypasses RLS, used by the edge function)
-- can read or change it.

insert into public.app_config (id, pushes_paused)
values (1, true)
on conflict (id) do update set pushes_paused = excluded.pushes_paused;
