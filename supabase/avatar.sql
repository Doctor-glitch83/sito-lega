-- =====================================================================
-- Katanè Titans · foto profilo (avatar) dei giocatori
-- Incolla tutto in Supabase > SQL Editor > New query e premi Run.
-- Richiede schema.sql e contenuti.sql già eseguiti. Si può rieseguire.
-- =====================================================================

alter table public.players add column if not exists avatar_url text;
alter table public.players drop constraint if exists players_avatar_https;
alter table public.players add constraint players_avatar_https check (avatar_url is null or avatar_url ~ '^https://');

-- Ogni utente può caricare, sostituire ed eliminare file solo nella propria cartella avatars/<suo id>/
drop policy if exists avatar_insert on storage.objects;
drop policy if exists avatar_update on storage.objects;
drop policy if exists avatar_delete on storage.objects;
create policy avatar_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and (storage.foldername(name))[1] = 'avatars' and (storage.foldername(name))[2] = auth.uid()::text);
create policy avatar_update on storage.objects for update to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = 'avatars' and (storage.foldername(name))[2] = auth.uid()::text);
create policy avatar_delete on storage.objects for delete to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = 'avatars' and (storage.foldername(name))[2] = auth.uid()::text);
