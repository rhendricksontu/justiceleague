-- Kitchen: each woman posts what she's making for dinner each day, so the group
-- gets ideas for their own homes. One meal per member per day; a recipe is
-- optional (a link from elsewhere and/or typed in).
create table if not exists public.kitchen_meals (
  id          uuid primary key default gen_random_uuid(),
  member_id   uuid not null references public.members(id) on delete cascade,
  meal_date   date not null,
  title       text not null check (char_length(title) between 1 and 120),
  recipe_url  text check (recipe_url is null or char_length(recipe_url) <= 2000),
  recipe_text text check (recipe_text is null or char_length(recipe_text) <= 8000),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (member_id, meal_date)
);

create index if not exists idx_kitchen_meals_date on public.kitchen_meals (meal_date);

alter table public.kitchen_meals enable row level security;

-- Every signed-in member can browse everyone's menus; each edits only her own.
create policy kitchen_meals_select on public.kitchen_meals
  for select to authenticated
  using (public.current_member_id() is not null);
create policy kitchen_meals_insert on public.kitchen_meals
  for insert to authenticated
  with check (member_id = public.current_member_id());
create policy kitchen_meals_update on public.kitchen_meals
  for update to authenticated
  using (member_id = public.current_member_id())
  with check (member_id = public.current_member_id());
create policy kitchen_meals_delete on public.kitchen_meals
  for delete to authenticated
  using (member_id = public.current_member_id());

create or replace function public.kitchen_meals_touch()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists kitchen_meals_touch on public.kitchen_meals;
create trigger kitchen_meals_touch before update on public.kitchen_meals
  for each row execute function public.kitchen_meals_touch();

-- Live updates so the week fills in as people post.
alter publication supabase_realtime add table public.kitchen_meals;
