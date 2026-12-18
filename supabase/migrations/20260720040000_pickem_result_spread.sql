-- Include the spread on the Pick 'em final Comms card so the client can stack each
-- team with its line next to its score.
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
                       'side_a', NEW.side_a, 'side_b', NEW.side_b, 'spread_a', NEW.spread_a,
                       'score_a', NEW.score_a, 'score_b', NEW.score_b,
                       'result', NEW.result, 'winner', v_winner,
                       'results', coalesce(v_results, '[]'::jsonb)),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
