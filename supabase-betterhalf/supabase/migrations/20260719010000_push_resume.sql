-- Resume push notifications (flip the kill switch back off).
update public.app_config set pushes_paused = false where id = 1;
