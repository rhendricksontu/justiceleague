-- One-time data fix: the weekly Bible Study's notes were stored on the shared event
-- description (pre per-occurrence notes), so they showed on every Wednesday. Move them
-- onto the July 22 occurrence only, then clear the shared description so later
-- occurrences start clean.
insert into public.event_occurrence_notes (event_id, occurrence, body)
select id, date '2026-07-22', description
from public.events
where title ilike '%bible study%' and coalesce(description, '') <> ''
on conflict (event_id, occurrence) do update set body = excluded.body;

update public.events
set description = null
where title ilike '%bible study%';
