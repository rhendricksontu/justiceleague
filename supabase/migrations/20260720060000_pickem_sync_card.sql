-- When a Bookie edits an open matchup, update its "New Pick 'em" Comms card so the
-- announcement reflects the corrected teams/spread/lock time. Realtime propagates the
-- message update and clients re-render the card (no new push — this is an UPDATE).
create or replace function public.sync_pickem_card()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  -- Only while still open (not graded).
  if NEW.result is not null then return NEW; end if;
  update public.messages
     set body = 'New Pick ''em: ' || NEW.side_a || ' vs ' || NEW.side_b,
         meta = jsonb_build_object('matchup_id', NEW.id, 'sport', NEW.sport,
                    'side_a', NEW.side_a, 'side_b', NEW.side_b,
                    'spread_a', NEW.spread_a, 'lock_at', NEW.lock_at, 'note', NEW.note,
                    'neutral_site', NEW.neutral_site)
   where kind = 'pickem_new' and (meta ->> 'matchup_id')::uuid = NEW.id;
  return NEW;
end;
$$;

drop trigger if exists trg_sync_pickem_card on public.pickem_matchups;
create trigger trg_sync_pickem_card
  after update of sport, side_a, side_b, spread_a, neutral_site, lock_at on public.pickem_matchups
  for each row execute function public.sync_pickem_card();
