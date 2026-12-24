-- Pick 'em: flag a matchup as played at a neutral site (neither side is home) —
-- e.g. bowl games, March Madness, the MCWS. Purely informational for display.
alter table public.pickem_matchups
  add column if not exists neutral_site boolean not null default false;

-- Carry the flag onto the "New Pick 'em" Comms card meta.
create or replace function public.notify_new_pickem()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.post_comms('pickem_new', 'New Pick ''em: ' || NEW.side_a || ' vs ' || NEW.side_b,
    jsonb_build_object('matchup_id', NEW.id, 'sport', NEW.sport,
                       'side_a', NEW.side_a, 'side_b', NEW.side_b,
                       'spread_a', NEW.spread_a, 'lock_at', NEW.lock_at, 'note', NEW.note,
                       'neutral_site', NEW.neutral_site),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
