-- =====================================================================
-- Katanè Titans · ruoli: amministratori e club leader
-- Incolla tutto in Supabase > SQL Editor > New query e premi Run (dopo schema.sql).
-- Si può rieseguire senza perdere i ruoli già assegnati.
--
-- · Amministratori (tabella organizers): gestiscono tutto il sito e assegnano i ruoli
--   dalla scheda Gestione > Ruoli. Deve restarne sempre almeno uno.
-- · Club leader: creano e gestiscono i tornei del proprio club (iscritti, turni, risultati,
--   chiusura) e possono iscrivere al proprio club giocatori senza account.
-- Come per gli amministratori, i permessi valgono solo con la verifica in due passaggi attiva.
-- =====================================================================

create table if not exists public.club_leaders (
  club_id    uuid not null references public.clubs on delete cascade,
  user_id    uuid not null references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  primary key (club_id, user_id)
);
create index if not exists club_leaders_user on public.club_leaders (user_id);

-- true se l'utente è club leader di quel club E ha fatto l'accesso con la verifica in due passaggi
create or replace function public.is_club_leader(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select cid is not null
     and exists (select 1 from public.club_leaders where club_id = cid and user_id = auth.uid())
     and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;

-- true se l'utente è club leader del club che organizza il torneo
create or replace function public.is_tour_leader(tid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.tournaments t where t.id = tid and public.is_club_leader(t.club_id))
$$;

-- ---------- Amministratori: gli amministratori vedono, aggiungono e tolgono gli altri ----------
drop policy if exists org_admin_read   on public.organizers;
drop policy if exists org_admin_insert on public.organizers;
drop policy if exists org_admin_delete on public.organizers;
create policy org_admin_read   on public.organizers for select to authenticated using (public.is_org());
create policy org_admin_insert on public.organizers for insert to authenticated with check (public.is_org());
create policy org_admin_delete on public.organizers for delete to authenticated using (public.is_org());

create or replace function public.keep_last_organizer() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.organizers) <= 1 then
    raise exception 'Deve restare almeno un amministratore';
  end if;
  return old;
end $$;
drop trigger if exists organizers_keep_last on public.organizers;
create trigger organizers_keep_last before delete on public.organizers for each row execute function public.keep_last_organizer();

-- ---------- Club leader ----------
alter table public.club_leaders enable row level security;
drop policy if exists cl_read   on public.club_leaders;
drop policy if exists cl_insert on public.club_leaders;
drop policy if exists cl_delete on public.club_leaders;
create policy cl_read   on public.club_leaders for select using (true);
create policy cl_insert on public.club_leaders for insert to authenticated with check (public.is_org());
create policy cl_delete on public.club_leaders for delete to authenticated using (public.is_org());

-- ---------- Permessi dei club leader (si aggiungono a quelli degli amministratori) ----------
drop policy if exists t_leader_insert on public.tournaments;
drop policy if exists t_leader_update on public.tournaments;
drop policy if exists t_leader_delete on public.tournaments;
create policy t_leader_insert on public.tournaments for insert to authenticated with check (public.is_club_leader(club_id));
create policy t_leader_update on public.tournaments for update to authenticated
  using (public.is_club_leader(club_id)) with check (public.is_club_leader(club_id));
create policy t_leader_delete on public.tournaments for delete to authenticated using (public.is_club_leader(club_id));

drop policy if exists reg_leader_insert on public.registrations;
drop policy if exists reg_leader_delete on public.registrations;
create policy reg_leader_insert on public.registrations for insert to authenticated with check (public.is_tour_leader(tournament_id));
create policy reg_leader_delete on public.registrations for delete to authenticated using (public.is_tour_leader(tournament_id));

drop policy if exists matches_leader on public.matches;
create policy matches_leader on public.matches for all to authenticated
  using (public.is_tour_leader(tournament_id)) with check (public.is_tour_leader(tournament_id));

drop policy if exists players_leader_insert on public.players;
create policy players_leader_insert on public.players for insert to authenticated
  with check (user_id is null and public.is_club_leader(club_id));

-- ---------- Permessi per l'API del sito ----------
grant select on public.club_leaders to anon, authenticated;
grant insert, delete on public.club_leaders to authenticated;
grant insert, delete on public.organizers to authenticated;
grant execute on function public.is_club_leader(uuid), public.is_tour_leader(uuid) to anon, authenticated;
