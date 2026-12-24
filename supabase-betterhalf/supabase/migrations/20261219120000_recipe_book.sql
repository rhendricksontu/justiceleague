-- Kitchen becomes a shared recipe book (replaces the weekly dinner board, which
-- never held data). Each woman adds recipes she loves, typed in or linked from
-- elsewhere, optionally with a photo; everyone can browse and search them.
alter publication supabase_realtime drop table public.kitchen_meals;
drop table if exists public.kitchen_meals;
drop function if exists public.kitchen_meals_touch();

create table if not exists public.recipes (
  id           uuid primary key default gen_random_uuid(),
  member_id    uuid not null references public.members(id) on delete cascade,
  title        text not null check (char_length(title) between 1 and 120),
  category     text not null check (category in (
                 'breakfast','lunch','dinner','appetizer','side','snack',
                 'dessert','baking','cocktail','juice','shake','other')),
  source_url   text check (source_url is null or char_length(source_url) <= 2000),
  ingredients  text check (ingredients is null or char_length(ingredients) <= 8000),
  instructions text check (instructions is null or char_length(instructions) <= 12000),
  photo_path   text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

create index if not exists idx_recipes_category on public.recipes (category);
create index if not exists idx_recipes_created on public.recipes (created_at desc);

alter table public.recipes enable row level security;

create policy recipes_select on public.recipes
  for select to authenticated
  using (public.current_member_id() is not null);
create policy recipes_insert on public.recipes
  for insert to authenticated
  with check (member_id = public.current_member_id());
create policy recipes_update on public.recipes
  for update to authenticated
  using (member_id = public.current_member_id())
  with check (member_id = public.current_member_id());
create policy recipes_delete on public.recipes
  for delete to authenticated
  using (member_id = public.current_member_id());

create or replace function public.recipes_touch()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists recipes_touch on public.recipes;
create trigger recipes_touch before update on public.recipes
  for each row execute function public.recipes_touch();

alter publication supabase_realtime add table public.recipes;

-- Recipe photos: private bucket, <member_id>/<file>.jpg, same rules as profile photos.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('recipe-photos', 'recipe-photos', false, 5242880, array['image/jpeg'])
on conflict (id) do nothing;

drop policy if exists recipe_photos_select on storage.objects;
create policy recipe_photos_select on storage.objects
  for select to authenticated
  using (bucket_id = 'recipe-photos' and public.current_member_id() is not null);

drop policy if exists recipe_photos_insert on storage.objects;
create policy recipe_photos_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'recipe-photos'
              and (storage.foldername(name))[1] = public.current_member_id()::text);

drop policy if exists recipe_photos_delete on storage.objects;
create policy recipe_photos_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'recipe-photos'
         and (storage.foldername(name))[1] = public.current_member_id()::text);
