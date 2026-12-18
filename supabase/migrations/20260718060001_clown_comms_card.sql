-- Post a "<name> is a Clown" Comms card (with their clown avatar) when a member is
-- clowned, and remove it if they're un-clowned — whether the master fixes a mistake,
-- or the day's tally / a restart clears the clowns. kind='clown' so notify_new_message
-- skips it (no push). Realtime propagates the insert/delete so it shows/vanishes live.
create or replace function public.sync_clown_card()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if OLD.clowned = false and NEW.clowned = true then
    perform public.post_comms(
      'clown',
      NEW.display_name || ' is a Clown',
      jsonb_build_object('member_id', NEW.id, 'name', NEW.display_name, 'avatar', NEW.avatar),
      NEW.id);
  elsif OLD.clowned = true and NEW.clowned = false then
    delete from public.messages
     where kind = 'clown' and (meta ->> 'member_id')::uuid = NEW.id;
  end if;
  return null;
end;
$$;

drop trigger if exists trg_sync_clown_card on public.members;
create trigger trg_sync_clown_card
  after update of clowned on public.members
  for each row execute function public.sync_clown_card();
