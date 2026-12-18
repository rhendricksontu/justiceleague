-- Resume push notifications (clear the server-side kill switch).
update public.app_config set pushes_paused = false;
