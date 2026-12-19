-- Include neutral_site on the Pick 'em final Comms card so the client can show the
-- Neutral Site pill in the corner.
create or replace function public.notify_pickem_result()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_winner text; v_results jsonb; v_verb text;
begin
  v_verb := case when NEW.spread_a = 0 then ' Won' else ' Covered' end;
  v_winner := case NEW.result when 'a' then NEW.side_a || v_verb
                              when 'b' then NEW.side_b || v_verb
                              else 'Push' end;
  select jsonb_agg(jsonb_build_object(
           'name', m.display_name,
           'answer', case when p.side is null then 'No pick'
                          when p.side = 'a' then NEW.side_a else NEW.side_b end,
           'correct', case when p.side is null then null
                           when NEW.result = 'push' then null
                           else (p.side = NEW.result) end)
         order by m.display_name)
    into v_results
    from public.members m
    left join public.pickem_picks p on p.member_id = m.id and p.matchup_id = NEW.id
    where m.is_active;

  perform public.post_comms('pickem_result',
    'Final: ' || NEW.side_a || ' ' || NEW.score_a || ', ' || NEW.side_b || ' ' || NEW.score_b,
    jsonb_build_object('matchup_id', NEW.id, 'sport', NEW.sport,
                       'side_a', NEW.side_a, 'side_b', NEW.side_b, 'spread_a', NEW.spread_a,
                       'neutral_site', NEW.neutral_site,
                       'score_a', NEW.score_a, 'score_b', NEW.score_b,
                       'result', NEW.result, 'winner', v_winner,
                       'results', coalesce(v_results, '[]'::jsonb)),
    coalesce(NEW.created_by, public.system_member()));
  return NEW;
end;
$$;
