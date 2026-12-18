do $$
declare r record; any_found boolean := false;
begin
  for r in select display_name, avatar, clown_count from public.members where clown_count > 0 order by clown_count desc loop
    any_found := true;
    raise notice 'CLOWNTALLY name=% avatar=% count=%', r.display_name, r.avatar, r.clown_count;
  end loop;
  if not any_found then raise notice 'CLOWNTALLY none'; end if;
end $$;
