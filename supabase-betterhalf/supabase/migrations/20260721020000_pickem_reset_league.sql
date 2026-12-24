-- Let the Bookie reset a league's leaderboard back to 0-0. Rather than deleting
-- history, we flag existing matchups as excluded from records; the view ignores them,
-- so past pick 'ems stay in Comms but no longer count, and new ones start fresh.
alter table public.pickem_matchups
  add column if not exists exclude_from_records boolean not null default false;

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
where mu.result is not null and not mu.exclude_from_records
group by p.member_id, m.display_name, m.avatar, mu.sport;

grant select on public.v_pickem_records to authenticated;

-- Bookie-only: zero out one league's records.
create or replace function public.reset_pickem_league(p_sport text)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_bookie() then
    raise exception 'Only the Bookie can reset the leaderboard.';
  end if;
  update public.pickem_matchups
     set exclude_from_records = true
   where sport = p_sport;
end;
$$;
grant execute on function public.reset_pickem_league(text) to authenticated;
