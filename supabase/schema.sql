-- =====================================================================
-- Sbummetex League · schema del database
-- Incolla tutto in Supabase > SQL Editor > New query e premi Run.
-- Si può rieseguire: ricrea funzioni e regole senza perdere i dati.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- Organizzatori (si aggiungono solo da SQL Editor) ----------
create table if not exists public.organizers (
  user_id    uuid primary key references auth.users on delete cascade,
  created_at timestamptz not null default now()
);

-- true solo se l'utente è organizzatore E ha fatto l'accesso con la verifica in due passaggi
create or replace function public.is_org() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.organizers where user_id = auth.uid())
     and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;

-- ---------- Club ----------
create table if not exists public.clubs (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (char_length(name) between 2 and 80),
  city       text not null check (char_length(city) between 2 and 60),
  prov       text not null check (prov in ('Agrigento','Caltanissetta','Catania','Enna','Messina','Palermo','Ragusa','Siracusa','Trapani')),
  contact    text check (char_length(contact) <= 80),
  insta      text check (char_length(insta) <= 60),
  descr      text check (char_length(descr) <= 500),
  owner      uuid default auth.uid() references auth.users on delete set null,
  approved   boolean not null default false,
  created_at timestamptz not null default now()
);

-- ---------- Giocatori ----------
create table if not exists public.players (
  id         uuid primary key default gen_random_uuid(),
  nick       text not null check (char_length(nick) between 2 and 30),
  city       text check (char_length(city) <= 60),
  club_id    uuid references public.clubs on delete set null,
  user_id    uuid unique references auth.users on delete set null,
  created_at timestamptz not null default now()
);
create unique index if not exists players_nick_unique on public.players (lower(nick));

-- ---------- Tornei ----------
create table if not exists public.tournaments (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 3 and 100),
  starts_at   timestamptz not null,
  place       text not null check (char_length(place) <= 150),
  type        text not null default 'Ranked' check (type in ('Ranked','Amichevole','Underground','Masters')),
  fee         numeric(6,2) not null default 0 check (fee >= 0),
  max_players int not null default 32 check (max_players between 2 and 200),
  rounds      int not null default 0 check (rounds between 0 and 15),
  club_id     uuid references public.clubs on delete set null,
  status      text not null default 'open' check (status in ('open','running','closed')),
  round       int not null default 0,
  final       uuid[] not null default '{}',
  created_by  uuid default auth.uid() references auth.users on delete set null,
  created_at  timestamptz not null default now()
);

-- ---------- Iscrizioni ai tornei ----------
create table if not exists public.registrations (
  tournament_id uuid not null references public.tournaments on delete cascade,
  player_id     uuid not null references public.players on delete cascade,
  created_at    timestamptz not null default now(),
  primary key (tournament_id, player_id)
);

-- ---------- Match (turni alla svizzera) ----------
create table if not exists public.matches (
  id            uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments on delete cascade,
  round         int not null check (round between 1 and 15),
  a             uuid not null references public.players on delete cascade,
  b             uuid references public.players on delete cascade, -- null = turno di riposo
  sa            int check (sa between 0 and 99),
  sb            int check (sb between 0 and 99),
  created_at    timestamptz not null default now()
);
create index if not exists matches_tournament on public.matches (tournament_id);

-- Un giocatore può iscriversi da solo solo se il giocatore è suo e il torneo è aperto e non pieno
create or replace function public.can_self_register(tid uuid, pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.players p where p.id = pid and p.user_id = auth.uid())
     and exists (select 1 from public.tournaments t where t.id = tid and t.status = 'open'
                 and (select count(*) from public.registrations r where r.tournament_id = tid) < t.max_players)
$$;

-- ---------- Sicurezza (Row Level Security) ----------
alter table public.organizers    enable row level security;
alter table public.clubs         enable row level security;
alter table public.players       enable row level security;
alter table public.tournaments   enable row level security;
alter table public.registrations enable row level security;
alter table public.matches       enable row level security;

drop policy if exists org_self on public.organizers;
create policy org_self on public.organizers for select to authenticated using (user_id = auth.uid());

drop policy if exists clubs_read on public.clubs;
drop policy if exists clubs_insert on public.clubs;
drop policy if exists clubs_update on public.clubs;
drop policy if exists clubs_delete on public.clubs;
create policy clubs_read   on public.clubs for select using (approved or owner = auth.uid() or public.is_org());
create policy clubs_insert on public.clubs for insert to authenticated
  with check (public.is_org() or (owner = auth.uid() and approved = false));
create policy clubs_update on public.clubs for update to authenticated
  using (public.is_org() or (owner = auth.uid() and approved = false))
  with check (public.is_org() or (owner = auth.uid() and approved = false));
create policy clubs_delete on public.clubs for delete to authenticated using (public.is_org());

drop policy if exists players_read on public.players;
drop policy if exists players_insert on public.players;
drop policy if exists players_update on public.players;
drop policy if exists players_delete on public.players;
create policy players_read   on public.players for select using (true);
create policy players_insert on public.players for insert to authenticated
  with check (user_id = auth.uid() or (public.is_org() and user_id is null));
create policy players_update on public.players for update to authenticated
  using (user_id = auth.uid() or public.is_org())
  with check (user_id = auth.uid() or public.is_org());
create policy players_delete on public.players for delete to authenticated using (public.is_org());

drop policy if exists tournaments_read on public.tournaments;
drop policy if exists tournaments_write on public.tournaments;
create policy tournaments_read  on public.tournaments for select using (true);
-- gli organizzatori creano e modificano i tornei; eliminarli può solo il proprietario del sito (ruoli.sql)
drop policy if exists tournaments_insert on public.tournaments;
drop policy if exists tournaments_update on public.tournaments;
create policy tournaments_insert on public.tournaments for insert to authenticated with check (public.is_org());
create policy tournaments_update on public.tournaments for update to authenticated
  using (public.is_org()) with check (public.is_org());

drop policy if exists reg_read on public.registrations;
drop policy if exists reg_insert on public.registrations;
drop policy if exists reg_delete on public.registrations;
create policy reg_read   on public.registrations for select using (true);
create policy reg_insert on public.registrations for insert to authenticated
  with check (public.is_org() or public.can_self_register(tournament_id, player_id));
create policy reg_delete on public.registrations for delete to authenticated
  using (public.is_org() or (
    exists (select 1 from public.players p where p.id = player_id and p.user_id = auth.uid())
    and exists (select 1 from public.tournaments t where t.id = tournament_id and t.status = 'open')));

drop policy if exists matches_read on public.matches;
drop policy if exists matches_write on public.matches;
create policy matches_read  on public.matches for select using (true);
create policy matches_write on public.matches for all to authenticated
  using (public.is_org()) with check (public.is_org());

-- ---------- Permessi per l'API del sito ----------
grant usage on schema public to anon, authenticated;
grant select on public.clubs, public.players, public.tournaments, public.registrations, public.matches to anon, authenticated;
grant insert, update, delete on public.clubs, public.players, public.tournaments, public.registrations, public.matches to authenticated;
grant select on public.organizers to authenticated;
grant execute on function public.is_org() to anon, authenticated;
grant execute on function public.can_self_register(uuid, uuid) to authenticated;

-- Tipo "Underground" (ripristinato dopo essere stato chiamato per un periodo "Sfida libera")
alter table public.tournaments drop constraint if exists tournaments_type_check;
update public.tournaments set type = 'Underground' where type = 'Sfida libera';
alter table public.tournaments add constraint tournaments_type_check
  check (type in ('Ranked','Amichevole','Underground','Masters'));

-- =====================================================================
-- DOPO esserti registrato sul sito, renditi organizzatore così
-- (sostituisci l'email con la tua) e riesegui solo queste righe:
--
-- insert into public.organizers (user_id)
-- select id from auth.users where email = 'tua@email.it'
-- on conflict do nothing;
--
-- Gli altri amministratori e i club leader si assegnano poi dal sito,
-- in Gestione > Ruoli (serve aver eseguito ruoli.sql).
-- =====================================================================
