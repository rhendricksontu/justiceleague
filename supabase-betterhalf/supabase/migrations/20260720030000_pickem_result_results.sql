-- Make the Pick 'em final Comms card resemble the trivia "Answers Revealed" card:
-- include a per-picker results list (name, the side they took, whether they covered)
-- so the client can render check/x rows just like a graded question.
create or replace function public.notify_pickem_result()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_winner text; v_results jsonb;
begin
  v_winner := case NEW.result when 'a' then NEW.side_a || ' Covered'
                              when 'b' then NEW.side_b || ' Covered'
                              else 'Push' end;
  select jsonb_agg(jsonb_build_object(
           'name', m.display_name,
           'answer', case p.side when 'a' then NEW.side_a else NEW.side_b end,
           'correct', case when NEW.result = 'push' then null else (p.side = NEW.result) end)
         order by m.display_name)
    into v_results
    from public.pickem_picks p
    join public.members m on m.id = p.member_id
    where p.matchup_id = NEW.id;

  perform public.post_comms('pickem_result',
    'Final: ' || NEW.side_a || ' ' || NEW.score_a || ', ' || NEW.side_b || ' ' || NEW.score_b,
    jsonb_build_object('matchup_id', NEW.id, 'sport', NEW.sport,
                       'side_a', NEW.side_a, 'side_b', NEW.side_b,
                       'score_a', NEW.score_a, 'score_b', NEW.score_b,
                       'result', NEW.result, 'winner', v_winner,
                       'results', coalesce(v_results, '[]'::jsonb)),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
