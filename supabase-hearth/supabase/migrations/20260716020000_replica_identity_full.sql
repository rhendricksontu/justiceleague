-- Realtime DELETE events only carry the row's primary key under the default replica
-- identity, so Realtime's RLS authorization can't confirm a subscriber may see the
-- deleted row and drops the event — clients never learn about deletes live (they only
-- see them after a reload). REPLICA IDENTITY FULL makes deletes (and update old-records)
-- carry the whole previous row, so deletions propagate instantly across Comms, Ops, and
-- Intel. Harmless for this app's volume (slightly larger WAL on update/delete).
alter table public.messages          replica identity full;
alter table public.message_reactions replica identity full;
alter table public.events            replica identity full;
alter table public.event_rsvps       replica identity full;
alter table public.trivia_questions  replica identity full;
