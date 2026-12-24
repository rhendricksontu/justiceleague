-- Home-screen app-icon badge = a member's real unread total across Comms,
-- Ops, and Intel. Mirrors the client's chat/events/trivia_unread_count logic
-- but takes the member as a parameter so the push sender (service role) can
-- compute the right number for each recipient.
create or replace function public.unread_badge_for(p_member uuid)
returns integer language sql stable security definer set search_path = public
as $$
  with me as (
    select chat_last_read_at, events_last_seen_at, trivia_last_seen_at
    from public.members where id = p_member
  )
  select (
      (select count(*) from public.messages m
         where m.member_id <> p_member
           and m.created_at > coalesce((select chat_last_read_at from me), 'epoch'::timestamptz))
    + (select count(*) from public.events e
         where e.created_by is distinct from p_member
           and e.created_at > coalesce((select events_last_seen_at from me), 'epoch'::timestamptz))
    + (select count(*) from public.trivia_questions q
         where q.created_by is distinct from p_member
           and q.created_at > coalesce((select trivia_last_seen_at from me), 'epoch'::timestamptz))
  )::int
$$;

grant execute on function public.unread_badge_for(uuid) to service_role;
