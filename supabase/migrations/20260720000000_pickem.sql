-- Sportsbook · Pick 'em (for fun only, never for money).
--
-- A new "Bookie" role posts matchups (two sides + a point spread + a lock time).
-- Members pick a side before lock; after lock everyone's picks are visible. The
-- Bookie enters the final score and the server grades each pick against the spread
-- (side A covers / side B covers / push). Records are all-time W-L, sliceable by
-- sport. Comms cards announce new matchups + final results (no push — card only).

-- ---------------------------------------------------------------------------
-- Bookie role
-- ---------------------------------------------------------------------------
alter table public.members add column if not exists is_bookie boolean not null default false;

create or replace function public.is_bookie()
returns boolean language sql stable security definer set search_path = public
as $$
  select exists(
    select 1 from public.members
    where id = public.current_member_id() and is_bookie and is_active
  )
$$;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------
create table if not exists public.pickem_matchups (
  id          uuid primary key default gen_random_uuid(),
  sport       text not null
                check (sport in ('NCAAF','NFL','NBA','NHL','MLB','MCWS','MADNESS')),
  side_a      text not null check (char_length(side_a) between 1 and 80),
  side_b      text not null check (char_length(side_b) between 1 and 80),
  -- Side A's line: negative means A is favored (e.g. -3.5 → A must win by 4+).
  spread_a    numeric not null default 0,
  note        text,
  lock_at     timestamptz not null,
  result      text check (result in ('a','b','push')),   -- null until resolved
  score_a     integer,
  score_b     integer,
  created_by  uuid references public.members(id) on delete set null,
  created_at  timestamptz not null default now(),
  resolved_at timestamptz
);
create index if not exists idx_pickem_matchups_lock on public.pickem_matchups (lock_at);

create table if not exists public.pickem_picks (
  matchup_id uuid not null references public.pickem_matchups(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  side       text not null check (side in ('a','b')),
  created_at timestamptz not null default now(),
  primary key (matchup_id, member_id)
);
create index if not exists idx_pickem_picks_member on public.pickem_picks (member_id);

alter table public.pickem_matchups enable row level security;
alter table public.pickem_picks enable row level security;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
-- Matchups: every member reads; only the Bookie creates / edits / removes.
create policy pickem_matchups_select on public.pickem_matchups
  for select to authenticated using (public.current_member_id() is not null);
create policy pickem_matchups_insert on public.pickem_matchups
  for insert to authenticated with check (public.is_bookie());
create policy pickem_matchups_update on public.pickem_matchups
  for update to authenticated using (public.is_bookie()) with check (public.is_bookie());
create policy pickem_matchups_delete on public.pickem_matchups
  for delete to authenticated using (public.is_bookie());

-- Picks: you always see your own; everyone's become visible once the matchup
-- locks. You may only place/change/remove your own pick before lock.
create policy pickem_picks_select on public.pickem_picks
  for select to authenticated using (
    member_id = public.current_member_id()
    or exists (select 1 from public.pickem_matchups m
                where m.id = matchup_id and m.lock_at <= now())
  );
create policy pickem_picks_insert on public.pickem_picks
  for insert to authenticated with check (
    member_id = public.current_member_id()
    and exists (select 1 from public.pickem_matchups m
                 where m.id = matchup_id and m.lock_at > now())
  );
create policy pickem_picks_update on public.pickem_picks
  for update to authenticated using (
    member_id = public.current_member_id()
    and exists (select 1 from public.pickem_matchups m
                 where m.id = matchup_id and m.lock_at > now())
  ) with check (member_id = public.current_member_id());
create policy pickem_picks_delete on public.pickem_picks
  for delete to authenticated using (
    member_id = public.current_member_id()
    and exists (select 1 from public.pickem_matchups m
                 where m.id = matchup_id and m.lock_at > now())
  );

grant select, insert, update, delete on public.pickem_matchups to authenticated;
grant select, insert, update, delete on public.pickem_picks    to authenticated;

-- Realtime (REPLICA IDENTITY FULL so deletes carry enough columns for RLS + apply).
alter table public.pickem_matchups replica identity full;
alter table public.pickem_picks    replica identity full;
alter publication supabase_realtime add table public.pickem_matchups;
alter publication supabase_realtime add table public.pickem_picks;

-- ---------------------------------------------------------------------------
-- Resolve: Bookie enters the final score; the server grades against the spread.
-- ---------------------------------------------------------------------------
create or replace function public.resolve_pickem(p_matchup uuid, p_score_a int, p_score_b int)
returns void language plpgsql security definer set search_path = public
as $$
declare v_spread numeric; v_adj numeric; v_result text;
begin
  if not public.is_bookie() then
    raise exception 'Only the Bookie can resolve matchups.';
  end if;
  select spread_a into v_spread from public.pickem_matchups where id = p_matchup;
  if v_spread is null then raise exception 'Matchup not found.'; end if;
  -- A covers when its margin beats the line; ties on the number are a push.
  v_adj := (p_score_a - p_score_b) + v_spread;
  v_result := case when v_adj > 0 then 'a' when v_adj < 0 then 'b' else 'push' end;
  update public.pickem_matchups
     set score_a = p_score_a, score_b = p_score_b, result = v_result, resolved_at = now()
   where id = p_matchup;
end;
$$;
grant execute on function public.resolve_pickem(uuid, int, int) to authenticated;

-- Reopen a matchup (clears the result) so the Bookie can fix a mistake.
create or replace function public.unresolve_pickem(p_matchup uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_bookie() then
    raise exception 'Only the Bookie can reopen matchups.';
  end if;
  update public.pickem_matchups
     set result = null, score_a = null, score_b = null, resolved_at = null
   where id = p_matchup;
end;
$$;
grant execute on function public.unresolve_pickem(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- All-time records, one row per (member, sport). The app filters by sport or
-- sums across sports for "All". Owner-run view → only resolved matchups feed it,
-- and those are always past lock, so no pre-lock pick leaks.
-- ---------------------------------------------------------------------------
create or replace view public.v_pickem_records as
select
  p.member_id,
  m.display_name,
  m.avatar,
  mu.sport,
  count(*) filter (where mu.result <> 'push' and mu.result =  p.side) as wins,
  count(*) filter (where mu.result <> 'push' and mu.result <> p.side) as losses,
  count(*) filter (where mu.result =  'push')                          as pushes
from public.pickem_picks p
join public.pickem_matchups mu on mu.id = p.matchup_id
join public.members m         on m.id  = p.member_id
where mu.result is not null
group by p.member_id, m.display_name, m.avatar, mu.sport;

grant select on public.v_pickem_records to authenticated;

-- ---------------------------------------------------------------------------
-- Comms cards (card only — kind is not 'user', so notify_new_message skips push).
-- ---------------------------------------------------------------------------
create or replace function public.notify_new_pickem()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.post_comms('pickem_new', 'New Pick ''em: ' || NEW.side_a || ' vs ' || NEW.side_b,
    jsonb_build_object('matchup_id', NEW.id, 'sport', NEW.sport,
                       'side_a', NEW.side_a, 'side_b', NEW.side_b,
                       'spread_a', NEW.spread_a, 'lock_at', NEW.lock_at, 'note', NEW.note),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
drop trigger if exists trg_notify_new_pickem on public.pickem_matchups;
create trigger trg_notify_new_pickem
  after insert on public.pickem_matchups
  for each row execute function public.notify_new_pickem();

create or replace function public.notify_pickem_result()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_winner text;
begin
  v_winner := case NEW.result when 'a' then NEW.side_a || ' covered'
                              when 'b' then NEW.side_b || ' covered'
                              else 'Push' end;
  perform public.post_comms('pickem_result',
    'Final: ' || NEW.side_a || ' ' || NEW.score_a || ', ' || NEW.side_b || ' ' || NEW.score_b,
    jsonb_build_object('matchup_id', NEW.id, 'sport', NEW.sport,
                       'side_a', NEW.side_a, 'side_b', NEW.side_b,
                       'score_a', NEW.score_a, 'score_b', NEW.score_b,
                       'result', NEW.result, 'winner', v_winner),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
drop trigger if exists trg_notify_pickem_result on public.pickem_matchups;
create trigger trg_notify_pickem_result
  after update of result on public.pickem_matchups
  for each row when (old.result is null and new.result is not null)
  execute function public.notify_pickem_result();
