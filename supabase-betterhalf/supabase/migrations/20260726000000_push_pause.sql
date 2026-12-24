-- Pause all push notifications (server-side kill switch in send-push).
update public.app_config set pushes_paused = true;
