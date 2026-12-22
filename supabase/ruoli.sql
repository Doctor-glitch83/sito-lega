-- =====================================================================
-- Katanè Titans · ruoli: amministratori e club leader
-- Incolla tutto in Supabase > SQL Editor > New query e premi Run (dopo schema.sql).
-- Si può rieseguire senza perdere i ruoli già assegnati.
--
-- · Titolare del sito (tabella site_owner): è l'unico che assegna e toglie i ruoli dalla
--   scheda Gestione > Ruoli, e nessuno può togliergli il ruolo di amministratore.
--   La prima volta diventa titolare l'amministratore registrato per primo.
--   Per cambiarlo si usa solo l'SQL Editor (vedi in fondo).
-- · Amministratori (tabella organizers): gestiscono tutto il sito. Deve restarne sempre almeno uno.
-- · Club leader: creano e gestiscono i tornei del proprio club (iscritti, turni, risultati,
--   chiusura) e possono iscrivere al proprio club giocatori senza account.
-- · Giudici (VAR): scelti torneo per torneo, inseriscono e correggono i risultati mentre è in corso.
-- Contiene anche le arene disponibili dei tornei e il lancio della moneta per scegliere il lato.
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

-- ---------- Titolare del sito ----------
create table if not exists public.site_owner (
  id         boolean primary key default true check (id),   -- una sola riga
  user_id    uuid not null references auth.users on delete restrict,
  created_at timestamptz not null default now()
);
insert into public.site_owner (user_id)
select user_id from public.organizers order by created_at limit 1
on conflict (id) do nothing;
-- il titolare è sempre anche amministratore
insert into public.organizers (user_id) select user_id from public.site_owner on conflict do nothing;

alter table public.site_owner enable row level security;
drop policy if exists owner_read on public.site_owner;
create policy owner_read on public.site_owner for select to authenticated using (true);
grant select on public.site_owner to authenticated;
revoke insert, update, delete on public.site_owner from anon, authenticated;

-- true se l'utente è il titolare E ha fatto l'accesso con la verifica in due passaggi
create or replace function public.is_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_owner where user_id = auth.uid())
     and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;
grant execute on function public.is_owner() to authenticated;

-- ---------- Amministratori: li vedono gli amministratori, li assegna solo il titolare ----------
drop policy if exists org_admin_read   on public.organizers;
drop policy if exists org_admin_insert on public.organizers;
drop policy if exists org_admin_delete on public.organizers;
create policy org_admin_read   on public.organizers for select to authenticated using (public.is_org());
create policy org_admin_insert on public.organizers for insert to authenticated with check (public.is_owner());
create policy org_admin_delete on public.organizers for delete to authenticated using (public.is_owner());

create or replace function public.keep_last_organizer() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.site_owner where user_id = old.user_id) then
    raise exception 'Il titolare del sito non può essere tolto dagli amministratori';
  end if;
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
create policy cl_insert on public.club_leaders for insert to authenticated with check (public.is_owner());
create policy cl_delete on public.club_leaders for delete to authenticated using (public.is_owner());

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

-- ---------- Giudici (VAR) dei tornei ----------
-- Li sceglie chi gestisce il torneo. Un giudice con account può inserire e correggere
-- i risultati dei match di quel torneo mentre è in corso, e nient'altro.
create table if not exists public.tournament_judges (
  tournament_id uuid not null references public.tournaments on delete cascade,
  player_id     uuid not null references public.players on delete cascade,
  created_at    timestamptz not null default now(),
  primary key (tournament_id, player_id)
);
alter table public.tournament_judges enable row level security;
drop policy if exists tj_read   on public.tournament_judges;
drop policy if exists tj_insert on public.tournament_judges;
drop policy if exists tj_delete on public.tournament_judges;
create policy tj_read   on public.tournament_judges for select using (true);
create policy tj_insert on public.tournament_judges for insert to authenticated
  with check (public.is_org() or public.is_tour_leader(tournament_id));
create policy tj_delete on public.tournament_judges for delete to authenticated
  using (public.is_org() or public.is_tour_leader(tournament_id));

create or replace function public.judge_save_result(mid uuid, a_score int, b_score int) returns void
language plpgsql security definer set search_path = public as $$
declare m public.matches;
begin
  select * into m from public.matches where id = mid;
  if m.id is null then raise exception 'Match non trovato'; end if;
  if not exists (select 1 from public.tournament_judges j join public.players p on p.id = j.player_id
                 where j.tournament_id = m.tournament_id and p.user_id = auth.uid()) then
    raise exception 'Non sei giudice di questo torneo'; end if;
  if not exists (select 1 from public.tournaments where id = m.tournament_id and status = 'running') then
    raise exception 'Il torneo non è in corso'; end if;
  if m.b is null then raise exception 'Il turno di riposo non ha un risultato da inserire'; end if;
  if a_score is null or b_score is null or a_score not between 0 and 99 or b_score not between 0 and 99 then
    raise exception 'Punteggio non valido'; end if;
  if a_score = b_score then raise exception 'Il match non può finire in parità'; end if;
  update public.matches set sa = a_score, sb = b_score where id = mid;
end $$;

-- ---------- Arene disponibili e lancio della moneta ----------
-- arenas: quante arene ha il torneo (vuoto = una per match). coin: chi sceglie il lato ('a' o 'b').
alter table public.tournaments add column if not exists arenas int check (arenas between 1 and 50);
alter table public.matches     add column if not exists coin   text check (coin in ('a','b'));

-- Lancia la moneta per un match: la tira il database, una volta sola, e il risultato resta salvato.
-- Possono lanciarla gli amministratori, il club leader del torneo e i giudici, a torneo in corso.
create or replace function public.match_coin(mid uuid) returns text
language plpgsql security definer set search_path = public as $$
declare m public.matches; res text;
begin
  select * into m from public.matches where id = mid;
  if m.id is null then raise exception 'Match non trovato'; end if;
  if not (public.is_org() or public.is_tour_leader(m.tournament_id)
          or exists (select 1 from public.tournament_judges j join public.players p on p.id = j.player_id
                     where j.tournament_id = m.tournament_id and p.user_id = auth.uid())) then
    raise exception 'Non puoi lanciare la moneta per questo match'; end if;
  if not exists (select 1 from public.tournaments where id = m.tournament_id and status = 'running') then
    raise exception 'Il torneo non è in corso'; end if;
  if m.b is null then raise exception 'Nel turno di riposo non serve la moneta'; end if;
  if m.coin is not null then return m.coin; end if;
  update public.matches set coin = case when random() < 0.5 then 'a' else 'b' end
   where id = mid and coin is null returning coin into res;
  return coalesce(res, (select coin from public.matches where id = mid));
end $$;

-- ---------- Permessi per l'API del sito ----------
grant select on public.club_leaders to anon, authenticated;
grant insert, delete on public.club_leaders to authenticated;
grant insert, delete on public.organizers to authenticated;
grant execute on function public.is_club_leader(uuid), public.is_tour_leader(uuid) to anon, authenticated;
grant select on public.tournament_judges to anon, authenticated;
grant insert, delete on public.tournament_judges to authenticated;
revoke execute on function public.judge_save_result(uuid, int, int) from public, anon;
grant execute on function public.judge_save_result(uuid, int, int) to authenticated;
revoke execute on function public.match_coin(uuid) from public, anon;
grant execute on function public.match_coin(uuid) to authenticated;

-- =====================================================================
-- Per controllare chi è il titolare:
--   select u.email from public.site_owner o join auth.users u on u.id = o.user_id;
-- Per cambiarlo (sostituisci l'email) esegui solo queste righe:
--   insert into public.organizers (user_id) select id from auth.users where email = 'nuovo@email.it' on conflict do nothing;
--   update public.site_owner set user_id = (select id from auth.users where email = 'nuovo@email.it');
-- =====================================================================
