-- One-off correction: remove 1 tallied clown point from the member using the Cobra
-- avatar (a stray tally). Raises a NOTICE with the before/after so it's verifiable.
do $$
declare
  v_before int;
  v_after  int;
begin
  select clown_count into v_before from public.members where avatar = 'cobra';
  update public.members
     set clown_count = greatest(clown_count - 1, 0)
   where avatar = 'cobra' and clown_count > 0;
  select clown_count into v_after from public.members where avatar = 'cobra';
  raise notice 'Cobra clown_count: % -> %', v_before, v_after;
end $$;
