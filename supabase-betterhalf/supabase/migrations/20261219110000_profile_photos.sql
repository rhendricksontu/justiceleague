-- Profile photos (Better Half uses real photos instead of an avatar set).
-- Stored in the private "profile-photos" bucket under <member_id>/<file>.jpg.
-- members.avatar holds "photo:<path>" to point at the member's current photo.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('profile-photos', 'profile-photos', false, 5242880, array['image/jpeg'])
on conflict (id) do nothing;

-- Any signed-in member can see photos; each member writes only her own folder.
drop policy if exists profile_photos_select on storage.objects;
create policy profile_photos_select on storage.objects
  for select to authenticated
  using (bucket_id = 'profile-photos' and public.current_member_id() is not null);

drop policy if exists profile_photos_insert on storage.objects;
create policy profile_photos_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'profile-photos'
              and (storage.foldername(name))[1] = public.current_member_id()::text);

drop policy if exists profile_photos_update on storage.objects;
create policy profile_photos_update on storage.objects
  for update to authenticated
  using (bucket_id = 'profile-photos'
         and (storage.foldername(name))[1] = public.current_member_id()::text);

drop policy if exists profile_photos_delete on storage.objects;
create policy profile_photos_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'profile-photos'
         and (storage.foldername(name))[1] = public.current_member_id()::text);
