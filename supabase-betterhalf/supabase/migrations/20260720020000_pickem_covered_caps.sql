-- Capitalize "Covered" in the Pick 'em final Comms card winner line.
create or replace function public.notify_pickem_result()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_winner text;
begin
  v_winner := case NEW.result when 'a' then NEW.side_a || ' Covered'
                              when 'b' then NEW.side_b || ' Covered'
                              else 'Push' end;
  perform public.post_comms('pickem_result',
    'Final: ' || NEW.side_a || ' ' || NEW.score_a || ', ' || NEW.side_b || ' ' || NEW.score_b,
    jsonb_build_object('matchup_id', NEW.id, 'sport', NEW.sport,
                       'side_a', NEW.side_a, 'side_b', NEW.side_b,
                       'score_a', NEW.score_a, 'score_b', NEW.score_b,
                       'result', NEW.result, 'winner', v_winner),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
