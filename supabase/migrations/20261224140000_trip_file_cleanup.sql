-- Attachments can be cleaned up by whoever is removing the thing they hang on:
-- the uploader, an admin, the person who added the plan, or the event's creator
-- (deleting an event removes its attachment files first).

drop policy if exists trip_files_delete on storage.objects;
create policy trip_files_delete on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'trip-files' and (
      (storage.foldername(name))[1] = public.current_member_id()::text
      or public.is_admin()
      or exists (
        select 1
          from public.event_trip_files f
          join public.event_trip_items i on i.id = f.item_id
          join public.events e on e.id = i.event_id
         where f.path = storage.objects.name
           and (i.member_id = public.current_member_id() or e.created_by = public.current_member_id())
      )
    )
  );
