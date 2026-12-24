-- URGENT FIX: memo_reactions had a composite primary key (memo_id, member_id), which
-- made PostgREST treat it as a junction table. That created an ambiguous many-to-many
-- relationship between army_memos and members, breaking the `member:members(...)` embed
-- the app uses to load the memo board (it started returning an error → an empty board,
-- including for the shipped build). Drop it to restore the board; it's re-added safely
-- (surrogate PK + unique index, so it is not seen as a junction) in the next migration.
drop table if exists public.memo_reactions cascade;
