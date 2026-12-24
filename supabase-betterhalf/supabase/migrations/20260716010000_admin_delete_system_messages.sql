-- Let an admin delete system-generated Comms cards (the Ops/Intel announcements:
-- trivia_new/answered/revealed, event_created/updated/cancelled) when one is wrong
-- or too noisy. Regular chat messages are unaffected — admins still only delete
-- their own of those; moderation of member messages stays via report/block.
drop policy if exists messages_delete_own on public.messages;
create policy messages_delete_own on public.messages
  for delete to authenticated
  using (
    member_id = public.current_member_id()
    or (public.is_admin() and kind is distinct from 'user')
  );
