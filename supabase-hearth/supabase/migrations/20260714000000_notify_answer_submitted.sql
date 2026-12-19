-- Push everyone (except the submitter) when a member locks in a trivia answer.
create or replace function public.notify_answer_submitted()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.ping_push(jsonb_build_object('response_id', NEW.id));
  return NEW;
end;
$$;

drop trigger if exists on_answer_submitted on public.trivia_responses;
create trigger on_answer_submitted
  after insert on public.trivia_responses
  for each row execute function public.notify_answer_submitted();
