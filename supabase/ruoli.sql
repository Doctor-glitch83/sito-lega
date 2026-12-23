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
-- · Vice club leader: stessi permessi del club leader sul suo club. Lo nomina il titolare oppure
--   il club leader del club, scegliendo tra gli iscritti a quel club.
-- · Redattore: articoli, galleria e collegamenti social.
-- · Moderatore: approva i gruppi della chat, gestisce le segnalazioni di chat e mercatino, nasconde gli annunci.
-- · Arbitro di lega: fa da giudice in tutti i tornei del suo club, senza essere aggiunto ogni volta.
-- I ruoli si sommano. Nessuno inserisce i risultati dei propri match come giudice o arbitro,
-- e nessun moderatore chiude le segnalazioni che riguardano un suo messaggio o un suo annuncio.
-- Esegui gli script in quest'ordine: schema.sql, contenuti.sql, mercatino.sql, chat.sql, ruoli.sql.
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
alter table public.club_leaders add column if not exists role text not null default 'leader' check (role in ('leader','vice'));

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
-- il titolare nomina leader e vice; il club leader (non il vice) nomina e toglie i vice del suo club,
-- scegliendo tra chi è iscritto a quel club
create or replace function public.is_club_head(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.club_leaders where club_id = cid and user_id = auth.uid() and role = 'leader')
     and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;
create or replace function public.in_club(uid uuid, cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.players where user_id = uid and club_id = cid)
$$;
create policy cl_insert on public.club_leaders for insert to authenticated with check (
  public.is_owner() or (role = 'vice' and user_id <> auth.uid() and public.is_club_head(club_id) and public.in_club(user_id, club_id)));
create policy cl_delete on public.club_leaders for delete to authenticated using (
  public.is_owner() or (role = 'vice' and public.is_club_head(club_id)));

-- ---------- Redattori, moderatori e arbitri di lega ----------
create table if not exists public.site_roles (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users on delete cascade,
  role       text not null check (role in ('editor','moderator','referee')),
  club_id    uuid references public.clubs on delete cascade,
  created_at timestamptz not null default now(),
  check ((role = 'referee') = (club_id is not null))
);
create unique index if not exists site_roles_unique on public.site_roles (user_id, role, coalesce(club_id, '00000000-0000-0000-0000-000000000000'));
alter table public.site_roles enable row level security;
drop policy if exists sr_read   on public.site_roles;
drop policy if exists sr_insert on public.site_roles;
drop policy if exists sr_delete on public.site_roles;
create policy sr_read   on public.site_roles for select to authenticated using (true);
create policy sr_insert on public.site_roles for insert to authenticated with check (public.is_owner());
create policy sr_delete on public.site_roles for delete to authenticated using (public.is_owner());

-- con la verifica in due passaggi (l'arbitro, come il giudice, non ne ha bisogno)
create or replace function public.is_editor() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_roles where user_id = auth.uid() and role = 'editor')
     and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;
create or replace function public.is_moderator() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_roles where user_id = auth.uid() and role = 'moderator')
     and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;
create or replace function public.is_tour_referee(tid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.tournaments t join public.site_roles r on r.club_id = t.club_id
                 where t.id = tid and r.role = 'referee' and r.user_id = auth.uid())
$$;

-- Redattori: articoli (anche le bozze), galleria, collegamenti social e caricamento delle immagini
drop policy if exists articles_editor_read on public.articles;
drop policy if exists articles_editor      on public.articles;
drop policy if exists gallery_editor       on public.gallery;
drop policy if exists links_editor         on public.links;
drop policy if exists media_editor_insert  on storage.objects;
drop policy if exists media_editor_delete  on storage.objects;
create policy articles_editor_read on public.articles for select to authenticated using (public.is_editor());
create policy articles_editor on public.articles for all to authenticated using (public.is_editor()) with check (public.is_editor());
create policy gallery_editor  on public.gallery  for all to authenticated using (public.is_editor()) with check (public.is_editor());
create policy links_editor    on public.links    for all to authenticated using (public.is_editor()) with check (public.is_editor());
create policy media_editor_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and public.is_editor() and (storage.foldername(name))[1] in ('articoli','galleria','articles','gallery'));
create policy media_editor_delete on storage.objects for delete to authenticated
  using (bucket_id = 'media' and public.is_editor() and (storage.foldername(name))[1] in ('articoli','galleria','articles','gallery'));

-- Moderatori: mercatino (annunci, conversazioni segnalate o con minorenni, segnalazioni) e chat
do $$ begin
  if to_regclass('public.listings') is not null then
    execute 'drop policy if exists l_mod_read on public.listings';
    execute 'drop policy if exists l_mod_update on public.listings';
    execute 'drop policy if exists l_mod_delete on public.listings';
    execute 'drop policy if exists c_mod_read on public.conversations';
    execute 'drop policy if exists m_mod_read on public.messages';
    execute 'drop policy if exists m_mod_delete on public.messages';
    execute 'drop policy if exists r_mod_read on public.reports';
    execute 'drop policy if exists r_mod_update on public.reports';
    execute 'create policy l_mod_read on public.listings for select to authenticated using (public.is_moderator())';
    execute 'create policy l_mod_update on public.listings for update to authenticated using (public.is_moderator() and owner <> auth.uid()) with check (public.is_moderator() and owner <> auth.uid())';
    execute 'create policy l_mod_delete on public.listings for delete to authenticated using (public.is_moderator())';
    execute 'create policy c_mod_read on public.conversations for select to authenticated using (public.is_moderator() and (public.conv_has_minor(id) or public.conv_reported(id)))';
    execute 'create policy m_mod_read on public.messages for select to authenticated using (public.is_moderator() and (public.conv_has_minor(conversation_id) or public.conv_reported(conversation_id)))';
    execute 'create policy m_mod_delete on public.messages for delete to authenticated using (public.is_moderator() and sender <> auth.uid())';
    execute 'create policy r_mod_read on public.reports for select to authenticated using (public.is_moderator())';
    -- non chiude le segnalazioni sui propri annunci o sulle proprie conversazioni
    execute $p$create policy r_mod_update on public.reports for update to authenticated
      using (public.is_moderator()
             and not exists (select 1 from public.listings l where l.id = listing_id and l.owner = auth.uid())
             and not exists (select 1 from public.conversations c where c.id = conversation_id and auth.uid() in (c.buyer, c.seller)))
      with check (public.is_moderator())$p$;
  end if;
  if to_regclass('public.chat_messages') is not null then
    execute 'drop policy if exists chc_mod_read on public.chat_channels';
    execute 'drop policy if exists chc_mod_update on public.chat_channels';
    execute 'drop policy if exists chc_mod_delete on public.chat_channels';
    execute 'drop policy if exists chm_mod_read on public.chat_members';
    execute 'drop policy if exists chmsg_mod_read on public.chat_messages';
    execute 'drop policy if exists chmsg_mod_delete on public.chat_messages';
    execute 'drop policy if exists chrep_mod_read on public.chat_reports';
    execute 'drop policy if exists chrep_mod_update on public.chat_reports';
    execute $p$create policy chc_mod_read on public.chat_channels for select to authenticated using (public.is_moderator() and kind in ('club','group'))$p$;
    execute $p$create policy chc_mod_update on public.chat_channels for update to authenticated using (public.is_moderator() and kind = 'group') with check (public.is_moderator() and kind = 'group')$p$;
    execute $p$create policy chc_mod_delete on public.chat_channels for delete to authenticated using (public.is_moderator() and kind = 'group')$p$;
    execute 'create policy chm_mod_read on public.chat_members for select to authenticated using (public.is_moderator())';
    execute $p$create policy chmsg_mod_read on public.chat_messages for select to authenticated using (public.is_moderator() and exists (
      select 1 from public.chat_channels c where c.id = channel_id and (c.kind = 'club' or (c.kind in ('group','dm') and public.chat_reported(c.id)))))$p$;
    execute $p$create policy chmsg_mod_delete on public.chat_messages for delete to authenticated using (public.is_moderator() and sender <> auth.uid() and exists (
      select 1 from public.chat_channels c where c.id = channel_id and (c.kind in ('public','club') or public.chat_reported(c.id))))$p$;
    execute 'create policy chrep_mod_read on public.chat_reports for select to authenticated using (public.is_moderator())';
    execute $p$create policy chrep_mod_update on public.chat_reports for update to authenticated
      using (public.is_moderator() and not exists (select 1 from public.chat_messages m where m.id = message_id and m.sender = auth.uid()))
      with check (public.is_moderator())$p$;
    -- vale anche per gli amministratori: nessuno chiude la segnalazione di un proprio messaggio
    execute 'drop policy if exists chrep_update on public.chat_reports';
    execute $p$create policy chrep_update on public.chat_reports for update to authenticated
      using (public.is_org() and not exists (select 1 from public.chat_messages m where m.id = message_id and m.sender = auth.uid()))
      with check (public.is_org())$p$;
  end if;
end $$;

-- ---------- Permessi dei club leader (si aggiungono a quelli degli amministratori) ----------
drop policy if exists t_leader_insert on public.tournaments;
drop policy if exists t_leader_update on public.tournaments;
drop policy if exists t_leader_delete on public.tournaments;
create policy t_leader_insert on public.tournaments for insert to authenticated with check (public.is_club_leader(club_id));
create policy t_leader_update on public.tournaments for update to authenticated
  using (public.is_club_leader(club_id)) with check (public.is_club_leader(club_id));
-- i club leader non eliminano i tornei: lo fa solo il proprietario del sito (vedi sotto)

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
-- arena assegnata al giudice (vuota = tutte le arene)
alter table public.tournament_judges add column if not exists arena int check (arena between 1 and 50);
drop policy if exists tj_update on public.tournament_judges;
create policy tj_update on public.tournament_judges for update to authenticated
  using (public.is_org() or public.is_tour_leader(tournament_id)) with check (public.is_org() or public.is_tour_leader(tournament_id));
grant update (arena) on public.tournament_judges to authenticated;

-- in quale arena si gioca un match: come sul sito, i match del turno si distribuiscono a giro sulle arene
create or replace function public.match_arena(mid uuid) returns int
language plpgsql stable security definer set search_path = public as $$
declare m public.matches; n int; k int; cnt int;
begin
  select * into m from public.matches where id = mid;
  if m.id is null or m.b is null then return null; end if;
  if m.stage = 'ko' then
    select count(*) filter (where x.slot < m.slot), count(*) into k, cnt from public.matches x
     where x.tournament_id = m.tournament_id and x.stage = 'ko' and x.round = m.round;
  else
    select count(*) filter (where (x.created_at, x.id) < (m.created_at, m.id)), count(*) into k, cnt from public.matches x
     where x.tournament_id = m.tournament_id and coalesce(x.stage, 'swiss') <> 'ko' and x.round = m.round and x.b is not null;
  end if;
  select coalesce(t.arenas, nullif(cnt, 0), 1) into n from public.tournaments t where t.id = m.tournament_id;
  return k % greatest(n, 1) + 1;
end $$;

-- l'utente è giudice di questo match: giudice del torneo su tutte le arene o su quella del match.
-- Se nessun VAR assegnato a quell'arena è libero (per esempio il VAR gioca proprio quel match), lo può segnare
-- qualsiasi altro VAR del torneo. Che non sia un suo match lo controllano le funzioni che chiamano questa.
create or replace function public.is_match_judge(mid uuid) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare m public.matches; ar int;
begin
  select * into m from public.matches where id = mid;
  if m.id is null then return false; end if;
  ar := public.match_arena(mid);
  return exists (select 1 from public.tournament_judges j join public.players p on p.id = j.player_id
                 where j.tournament_id = m.tournament_id and p.user_id = auth.uid()
                   and (j.arena is null or j.arena = ar
                        or not exists (select 1 from public.tournament_judges k
                                        where k.tournament_id = m.tournament_id and k.arena = ar
                                          and k.player_id <> m.a and k.player_id is distinct from m.b)));
end $$;
revoke execute on function public.match_arena(uuid), public.is_match_judge(uuid) from public, anon;
grant execute on function public.match_arena(uuid), public.is_match_judge(uuid) to authenticated;

create or replace function public.judge_save_result(mid uuid, a_score int, b_score int) returns void
language plpgsql security definer set search_path = public as $$
declare m public.matches;
begin
  select * into m from public.matches where id = mid;
  if m.id is null then raise exception 'Match non trovato'; end if;
  if not (public.is_match_judge(m.id) or public.is_tour_referee(m.tournament_id)) then
    if exists (select 1 from public.tournament_judges j join public.players p on p.id = j.player_id
               where j.tournament_id = m.tournament_id and p.user_id = auth.uid()) then
      raise exception 'Questo match si gioca in un''altra arena: lo segna il giudice di quell''arena'; end if;
    raise exception 'Non sei giudice di questo torneo'; end if;
  if exists (select 1 from public.players p where p.user_id = auth.uid() and p.id in (m.a, m.b)) then
    raise exception 'Non puoi inserire il risultato di un tuo match: chiedi a un altro giudice o all''organizzatore'; end if;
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
  if not (public.is_org() or public.is_tour_leader(m.tournament_id) or public.is_tour_referee(m.tournament_id)
          or public.is_match_judge(m.id)) then
    raise exception 'Non puoi lanciare la moneta per questo match'; end if;
  if not exists (select 1 from public.tournaments where id = m.tournament_id and status = 'running') then
    raise exception 'Il torneo non è in corso'; end if;
  if m.b is null then raise exception 'Nel turno di riposo non serve la moneta'; end if;
  if m.coin is not null then return m.coin; end if;
  update public.matches set coin = case when random() < 0.5 then 'a' else 'b' end
   where id = mid and coin is null returning coin into res;
  return coalesce(res, (select coin from public.matches where id = mid));
end $$;

-- ---------- Eliminazione diretta (top cut) e limite di 200 giocatori ----------
-- top_cut: quanti passano dalla svizzera all'eliminazione diretta (0 = nessuna). ko_round: turno a eliminazione in corso.
-- stage: 'swiss' o 'ko'; slot: posizione del match nel tabellone.
alter table public.tournaments add column if not exists top_cut  int not null default 0 check (top_cut in (0,4,8,16,32));
alter table public.tournaments add column if not exists ko_round int not null default 0 check (ko_round between 0 and 5);
alter table public.matches     add column if not exists stage    text not null default 'swiss' check (stage in ('swiss','ko'));
alter table public.matches     add column if not exists slot     int check (slot between 0 and 15);
create unique index if not exists matches_ko_slot on public.matches (tournament_id, round, slot) where stage = 'ko';

update public.tournaments set max_players = 200 where max_players > 200;
alter table public.tournaments drop constraint if exists tournaments_max_players_check;
alter table public.tournaments add constraint tournaments_max_players_check check (max_players between 2 and 200);

-- Punteggi validi (regolamento PBI): in svizzera vince chi arriva a 4 (si segna fino a 6) e lo sconfitto
-- ha al massimo 3; in eliminazione diretta vince chi arriva a 7 (si segna fino a 9) e lo sconfitto ha al massimo 6.
create or replace function public.match_score_check() returns trigger
language plpgsql as $$
declare w int; l int;
begin
  if new.b is null or (new.sa is null and new.sb is null) then return new; end if;
  if new.sa is null or new.sb is null then raise exception 'Inserisci i punti di entrambi i blader'; end if;
  if new.sa = new.sb then raise exception 'Il match non può finire in parità'; end if;
  w := greatest(new.sa, new.sb); l := least(new.sa, new.sb);
  if new.stage = 'ko' then
    if w not between 7 and 9 or l > 6 then
      raise exception 'In eliminazione diretta vince chi arriva a 7 punti (si segna fino a 9) e lo sconfitto ne ha al massimo 6'; end if;
  elsif w not between 4 and 6 or l > 3 then
    raise exception 'In svizzera vince chi arriva a 4 punti (si segna fino a 6) e lo sconfitto ne ha al massimo 3';
  end if;
  return new;
end $$;
drop trigger if exists matches_score_check on public.matches;
create trigger matches_score_check before insert or update of sa, sb on public.matches
for each row execute function public.match_score_check();

-- ---------- Diretta dei match (pagina Live) ----------
-- Punteggio in tempo reale di un match. Lo aggiornano solo chi gestisce il torneo, i giudici e gli arbitri
-- (mai sui propri match); lo vedono tutti. A 4 punti (7 in eliminazione diretta) il risultato si salva nel torneo.
create table if not exists public.match_live (
  match_id   uuid primary key references public.matches on delete cascade,
  sa         int not null default 0,
  sb         int not null default 0,
  wa         int not null default 0,   -- ammonizioni
  wb         int not null default 0,
  events     jsonb not null default '[]',
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users on delete set null
);
alter table public.match_live enable row level security;
drop policy if exists live_read on public.match_live;
create policy live_read on public.match_live for select using (true);
grant select on public.match_live to anon, authenticated;

create or replace function public.can_score(mid uuid) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare m public.matches;
begin
  select * into m from public.matches where id = mid;
  if m.id is null or m.b is null then return false; end if;
  if not exists (select 1 from public.tournaments where id = m.tournament_id and status = 'running') then return false; end if;
  if public.is_org() or public.is_tour_leader(m.tournament_id) then return true; end if;
  if exists (select 1 from public.players p where p.user_id = auth.uid() and p.id in (m.a, m.b)) then return false; end if;
  return public.is_tour_referee(m.tournament_id) or public.is_match_judge(mid);
end $$;

-- ricalcola punti e ammonizioni dagli eventi e, se qualcuno ha vinto, salva il risultato nel torneo
create or replace function public.live_apply(mid uuid) returns public.match_live
language plpgsql security definer set search_path = public as $$
declare m public.matches; l public.match_live; tgt int; e jsonb; pa int := 0; pb int := 0; xa int := 0; xb int := 0;
begin
  select * into m from public.matches where id = mid;
  select * into l from public.match_live where match_id = mid for update;
  tgt := case when m.stage = 'ko' then 7 else 4 end;
  for e in select * from jsonb_array_elements(l.events) loop
    if e->>'k' = 'warn' then
      if e->>'s' = 'a' then xa := xa + 1; else xb := xb + 1; end if;
    elsif e->>'s' = 'a' then pa := pa + (e->>'p')::int; else pb := pb + (e->>'p')::int; end if;
  end loop;
  update public.match_live set sa = pa, sb = pb, wa = xa, wb = xb, updated_at = now(), updated_by = auth.uid()
   where match_id = mid returning * into l;
  if xa >= 2 then update public.matches set sa = least(pa, tgt - 1), sb = greatest(pb, tgt) where id = mid;      -- due ammonizioni: perde A
  elsif xb >= 2 then update public.matches set sa = greatest(pa, tgt), sb = least(pb, tgt - 1) where id = mid; -- due ammonizioni: perde B
  elsif pa >= tgt or pb >= tgt then update public.matches set sa = pa, sb = pb where id = mid;
  else update public.matches set sa = null, sb = null where id = mid and sa is not null;
  end if;
  return l;
end $$;

-- aggiunge un finish (spin 1, over 2, burst 2, xtreme 3) o un'ammonizione al lato 'a' o 'b'
create or replace function public.live_event(mid uuid, side text, kind text) returns public.match_live
language plpgsql security definer set search_path = public as $$
declare m public.matches; pts int; v_nick text;
begin
  if not public.can_score(mid) then raise exception 'Non puoi aggiornare questo match'; end if;
  if side not in ('a','b') then raise exception 'Lato non valido'; end if;
  pts := case kind when 'spin' then 1 when 'over' then 2 when 'burst' then 2 when 'xtreme' then 3 when 'warn' then 0 else null end;
  if pts is null then raise exception 'Tipo di punto non valido'; end if;
  select * into m from public.matches where id = mid;
  if m.sa is not null then raise exception 'Il match è già concluso: per correggerlo usa Annulla ultimo'; end if;
  select p.nick into v_nick from public.players p where p.user_id = auth.uid();
  insert into public.match_live (match_id) values (mid) on conflict do nothing;
  update public.match_live set events = events || jsonb_build_object('s', side, 'k', kind, 'p', pts, 't', now(), 'by', coalesce(v_nick, 'Giudice'))
   where match_id = mid;
  return public.live_apply(mid);
end $$;

create or replace function public.live_undo(mid uuid) returns public.match_live
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_score(mid) then raise exception 'Non puoi aggiornare questo match'; end if;
  if not exists (select 1 from public.match_live where match_id = mid and jsonb_array_length(events) > 0) then
    raise exception 'Non c''è niente da annullare'; end if;
  update public.match_live set events = events - (jsonb_array_length(events) - 1) where match_id = mid;
  return public.live_apply(mid);
end $$;

revoke execute on function public.can_score(uuid), public.live_apply(uuid), public.live_event(uuid, text, text), public.live_undo(uuid) from public, anon;
grant execute on function public.can_score(uuid), public.live_event(uuid, text, text), public.live_undo(uuid) to authenticated;

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'match_live') then
    alter publication supabase_realtime add table public.match_live;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'matches') then
    alter publication supabase_realtime add table public.matches;
  end if;
end $$;

-- ---------- Dirette video dei tornei ----------
-- Un link per arena (arena 0 = diretta generale del torneo), per esempio YouTube o Twitch.
-- Li gestisce chi gestisce il torneo; li vedono tutti nella pagina Live e sullo schermo della sala.
create table if not exists public.tournament_streams (
  tournament_id uuid not null references public.tournaments on delete cascade,
  arena         int not null check (arena between 0 and 50),
  url           text not null check (url ~ '^https://' and char_length(url) <= 300),
  created_at    timestamptz not null default now(),
  primary key (tournament_id, arena)
);
alter table public.tournament_streams enable row level security;
drop policy if exists ts_read  on public.tournament_streams;
drop policy if exists ts_write on public.tournament_streams;
create policy ts_read  on public.tournament_streams for select using (true);
create policy ts_write on public.tournament_streams for all to authenticated
  using (public.is_org() or public.is_tour_leader(tournament_id)) with check (public.is_org() or public.is_tour_leader(tournament_id));
grant select on public.tournament_streams to anon, authenticated;
grant insert, update, delete on public.tournament_streams to authenticated;

-- ---------- Solo il proprietario del sito elimina i tornei e le chat ----------
drop policy if exists tournaments_write on public.tournaments;
drop policy if exists t_leader_delete on public.tournaments;
drop policy if exists t_owner_delete on public.tournaments;
create policy t_owner_delete on public.tournaments for delete to authenticated using (public.is_owner());

drop policy if exists chc_owner_delete on public.chat_channels;
create policy chc_owner_delete on public.chat_channels for delete to authenticated using (public.is_owner() and kind in ('group','dm'));

-- elenco di tutte le chat per il proprietario: nomi, persone e numero di messaggi, senza il testo dei messaggi
create or replace function public.owner_chat_list()
returns table (id uuid, kind text, name text, club_id uuid, people text, msgs bigint, last_at timestamptz, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'Solo il proprietario del sito'; end if;
  return query
    select c.id, c.kind, c.name, c.club_id,
           (select string_agg(coalesce(p.nick, 'Blader'), ', ' order by p.nick)
              from public.chat_members m left join public.players p on p.user_id = m.user_id where m.channel_id = c.id),
           (select count(*) from public.chat_messages x where x.channel_id = c.id),
           c.last_at, c.created_at
      from public.chat_channels c
     order by case c.kind when 'public' then 0 when 'club' then 1 when 'group' then 2 else 3 end, c.last_at desc;
end $$;

-- svuota una chat (anche il canale pubblico o di un club): cancella tutti i messaggi e restituisce quanti erano
create or replace function public.owner_chat_clear(cid uuid) returns bigint
language plpgsql security definer set search_path = public as $$
declare n bigint;
begin
  if not public.is_owner() then raise exception 'Solo il proprietario del sito'; end if;
  delete from public.chat_messages where channel_id = cid;
  get diagnostics n = row_count;
  delete from public.chat_reports where channel_id = cid;
  return n;
end $$;
revoke execute on function public.owner_chat_list(), public.owner_chat_clear(uuid) from public, anon;
grant execute on function public.owner_chat_list(), public.owner_chat_clear(uuid) to authenticated;

-- elimina un gruppo o una chat privata (il proprietario non è dentro le chat private, quindi serve una funzione)
create or replace function public.owner_chat_delete(cid uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  if not public.is_owner() then raise exception 'Solo il proprietario del sito'; end if;
  select kind into k from public.chat_channels where id = cid;
  if k is null then return false; end if;
  if k not in ('group','dm') then raise exception 'Il canale pubblico e quelli dei club non si eliminano: puoi svuotarli'; end if;
  delete from public.chat_channels where id = cid;
  return true;
end $$;
revoke execute on function public.owner_chat_delete(uuid) from public, anon;
grant execute on function public.owner_chat_delete(uuid) to authenticated;

-- ---------- Etichette dei ruoli visibili a tutti (sotto i nomi dei blader) ----------
-- Restituisce solo chi ha quale ruolo, niente altri dati. Il titolare compare come 'owner'.
create or replace function public.public_role_badges() returns table (user_id uuid, role text, club_id uuid)
language sql stable security definer set search_path = public as $$
  select o.user_id, 'owner', null::uuid from public.site_owner o
  union all
  select g.user_id, 'org', null::uuid from public.organizers g where g.user_id not in (select user_id from public.site_owner)
  union all
  select l.user_id, coalesce(l.role, 'leader'), l.club_id from public.club_leaders l
  union all
  select r.user_id, r.role, r.club_id from public.site_roles r
$$;
revoke execute on function public.public_role_badges() from public;
grant execute on function public.public_role_badges() to anon, authenticated;

-- ---------- Permessi per l'API del sito ----------
grant select on public.club_leaders to anon, authenticated;
grant select, insert, delete on public.site_roles to authenticated;
grant execute on function public.is_editor(), public.is_moderator(), public.is_tour_referee(uuid), public.is_club_head(uuid), public.in_club(uuid, uuid) to authenticated;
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
