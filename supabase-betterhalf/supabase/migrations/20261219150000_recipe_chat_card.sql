-- New recipe → a "New Recipe" card in Front Porch (tap opens the recipe) plus a
-- push to everyone but the member who shared it. Edits don't post again.

create or replace function public.notify_new_recipe()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_name text;
begin
  select display_name into v_name from public.members where id = NEW.member_id;
  perform public.post_comms('recipe_new', coalesce(v_name, 'Someone') || ' shared a recipe: ' || NEW.title,
    jsonb_build_object('recipe_id', NEW.id, 'title', NEW.title, 'category', NEW.category,
                       'photo_path', NEW.photo_path, 'name', v_name),
    NEW.member_id);
  perform public.ping_push(jsonb_build_object('recipe_id', NEW.id));
  return NEW;
end;
$$;
revoke execute on function public.notify_new_recipe() from public, anon, authenticated;

drop trigger if exists recipes_notify_new on public.recipes;
create trigger recipes_notify_new after insert on public.recipes
  for each row execute function public.notify_new_recipe();

-- The card's thumbnail is read from meta. If the recipe's photo changes or the
-- recipe is deleted, keep its card in step (photo swapped, or card removed).
create or replace function public.sync_recipe_card()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if TG_OP = 'DELETE' then
    delete from public.messages where kind = 'recipe_new' and meta->>'recipe_id' = OLD.id::text;
    return OLD;
  end if;
  if NEW.title is distinct from OLD.title or NEW.photo_path is distinct from OLD.photo_path
     or NEW.category is distinct from OLD.category then
    update public.messages
       set meta = meta || jsonb_build_object('title', NEW.title, 'category', NEW.category,
                                             'photo_path', NEW.photo_path)
     where kind = 'recipe_new' and meta->>'recipe_id' = NEW.id::text;
  end if;
  return NEW;
end;
$$;
revoke execute on function public.sync_recipe_card() from public, anon, authenticated;

drop trigger if exists recipes_sync_card on public.recipes;
create trigger recipes_sync_card after update or delete on public.recipes
  for each row execute function public.sync_recipe_card();
