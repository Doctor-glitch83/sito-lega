-- =====================================================================
-- Katanè Titans · chat: canale generale, canali dei club, gruppi e messaggi privati
-- Incolla tutto in Supabase > SQL Editor > New query e premi Run.
-- Richiede schema.sql e mercatino.sql già eseguiti (usa la dichiarazione dell'età).
-- Si può rieseguire senza perdere i messaggi.
--
-- Regole:
-- · Canale generale: ci scrive chiunque abbia un profilo blader.
-- · Canale del club: lo leggono e ci scrivono solo i membri del club (gli organizzatori lo leggono).
-- · Gruppi (massimo 20 persone) e messaggi privati: solo maggiorenni. Chi non ha dichiarato
--   l'età conta come minorenne. I gruppi si usano solo dopo l'approvazione di un organizzatore.
-- · Gli organizzatori leggono gruppi e privati solo se un messaggio è stato segnalato.
-- =====================================================================

-- ---------- Tabelle ----------
create table if not exists public.chat_channels (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('public','club','group','dm')),
  club_id    uuid references public.clubs on delete cascade,
  name       text check (name is null or char_length(name) between 2 and 40),
  created_by uuid references auth.users on delete set null,
  approved   boolean not null default false,
  last_at    timestamptz not null default now(),
  created_at timestamptz not null default now(),
  check ((kind = 'club') = (club_id is not null))
);
create unique index if not exists chat_club_unique   on public.chat_channels (club_id) where kind = 'club';
create unique index if not exists chat_public_unique on public.chat_channels (kind)    where kind = 'public';

create table if not exists public.chat_members (
  channel_id uuid not null references public.chat_channels on delete cascade,
  user_id    uuid not null references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  primary key (channel_id, user_id)
);
create index if not exists chat_members_user on public.chat_members (user_id);

create table if not exists public.chat_messages (
  id         uuid primary key default gen_random_uuid(),
  channel_id uuid not null references public.chat_channels on delete cascade,
  sender     uuid not null default auth.uid() references auth.users on delete cascade,
  body       text not null check (char_length(btrim(body)) between 1 and 1000),
  created_at timestamptz not null default now()
);
create index if not exists chat_messages_channel on public.chat_messages (channel_id, created_at desc);

create table if not exists public.chat_reads (
  channel_id   uuid not null references public.chat_channels on delete cascade,
  user_id      uuid not null default auth.uid() references auth.users on delete cascade,
  last_read_at timestamptz not null default now(),
  primary key (channel_id, user_id)
);

create table if not exists public.chat_reports (
  id         uuid primary key default gen_random_uuid(),
  message_id uuid references public.chat_messages on delete set null,
  channel_id uuid not null references public.chat_channels on delete cascade,
  reporter   uuid default auth.uid() references auth.users on delete set null,
  reason     text check (char_length(reason) <= 500),
  resolved   boolean not null default false,
  created_at timestamptz not null default now()
);

-- ---------- Canale generale e canali dei club ----------
insert into public.chat_channels (kind, name, approved) values ('public', 'Generale', true)
on conflict (kind) where kind = 'public' do nothing;
insert into public.chat_channels (kind, club_id, approved)
select 'club', c.id, true from public.clubs c where c.approved
on conflict (club_id) where kind = 'club' do nothing;

create or replace function public.chat_club_channel() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.approved then
    insert into public.chat_channels (kind, club_id, approved) values ('club', new.id, true)
    on conflict (club_id) where kind = 'club' do nothing;
  end if;
  return new;
end $$;
drop trigger if exists clubs_chat on public.clubs;
create trigger clubs_chat after insert or update of approved on public.clubs
for each row execute function public.chat_club_channel();

-- ---------- Funzioni di controllo ----------
create or replace function public.chat_my_club() returns uuid
language sql stable security definer set search_path = public as $$
  select club_id from public.players where user_id = auth.uid()
$$;

create or replace function public.chat_has_profile(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.players where user_id = uid)
$$;

create or replace function public.chat_is_member(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.chat_members where channel_id = cid and user_id = auth.uid())
$$;

create or replace function public.chat_reported(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.chat_reports where channel_id = cid)
$$;

create or replace function public.chat_can_read(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and exists (select 1 from public.chat_channels c where c.id = cid and (
       c.kind = 'public'
    or (c.kind = 'club' and (c.club_id = public.chat_my_club() or public.is_org()))
    or (c.kind in ('group','dm') and (
          (public.chat_is_member(c.id) and not public.is_minor_user(auth.uid()) and (c.approved or c.created_by = auth.uid()))
          or (public.is_org() and public.chat_reported(c.id))))))
$$;

create or replace function public.chat_can_write(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.chat_has_profile(auth.uid()) and exists (select 1 from public.chat_channels c where c.id = cid and (
       c.kind = 'public'
    or (c.kind = 'club' and c.club_id = public.chat_my_club())
    or (c.kind in ('group','dm') and c.approved and public.chat_is_member(c.id) and not public.is_minor_user(auth.uid()))))
$$;

-- un giocatore che può stare in gruppi e privati: ha un account, un profilo ed è maggiorenne
create or replace function public.chat_adult_user(pid uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select p.user_id from public.players p
  where p.id = pid and p.user_id is not null and not public.is_minor_user(p.user_id)
$$;

-- ---------- Creare gruppi e messaggi privati ----------
-- Crea un gruppo (in attesa di approvazione). Restituisce l'id del gruppo.
-- I giocatori che non possono entrare (senza account o non maggiorenni) vengono saltati.
create or replace function public.chat_create_group(gname text, pids uuid[]) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid; u uuid; pid uuid;
begin
  if auth.uid() is null or not public.chat_has_profile(auth.uid()) then raise exception 'Serve un profilo blader per creare un gruppo'; end if;
  if public.is_minor_user(auth.uid()) then raise exception 'I gruppi sono riservati ai maggiorenni'; end if;
  if char_length(btrim(coalesce(gname,''))) not between 2 and 40 then raise exception 'Il nome del gruppo deve avere da 2 a 40 caratteri'; end if;
  if (select count(*) from public.chat_channels where kind = 'group' and created_by = auth.uid() and not approved) >= 3 then
    raise exception 'Hai già 3 gruppi in attesa di approvazione'; end if;
  insert into public.chat_channels (kind, name, created_by, approved) values ('group', btrim(gname), auth.uid(), false) returning id into cid;
  insert into public.chat_members (channel_id, user_id) values (cid, auth.uid());
  foreach pid in array coalesce(pids, '{}') loop
    exit when (select count(*) from public.chat_members where channel_id = cid) >= 20;
    u := public.chat_adult_user(pid);
    if u is not null then insert into public.chat_members (channel_id, user_id) values (cid, u) on conflict do nothing; end if;
  end loop;
  return cid;
end $$;

-- Aggiunge un giocatore a un gruppo (lo può fare chi ha creato il gruppo o un organizzatore)
create or replace function public.chat_add_member(cid uuid, pid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  if not exists (select 1 from public.chat_channels where id = cid and kind = 'group'
                 and (created_by = auth.uid() or public.is_org())) then
    raise exception 'Solo chi ha creato il gruppo può aggiungere persone'; end if;
  if (select count(*) from public.chat_members where channel_id = cid) >= 20 then raise exception 'Il gruppo è al completo (massimo 20 persone)'; end if;
  u := public.chat_adult_user(pid);
  if u is null then raise exception 'Questo giocatore non può essere aggiunto alle chat di gruppo'; end if;
  insert into public.chat_members (channel_id, user_id) values (cid, u) on conflict do nothing;
end $$;

-- Apre (o ritrova) la chat privata con un giocatore. Restituisce l'id della chat.
create or replace function public.chat_start_dm(pid uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid; u uuid;
begin
  if auth.uid() is null or not public.chat_has_profile(auth.uid()) then raise exception 'Serve un profilo blader per scrivere in privato'; end if;
  if public.is_minor_user(auth.uid()) then raise exception 'I messaggi privati sono riservati ai maggiorenni'; end if;
  u := public.chat_adult_user(pid);
  if u is null or u = auth.uid() then raise exception 'Non puoi scrivere in privato a questo giocatore'; end if;
  select c.id into cid from public.chat_channels c
   where c.kind = 'dm'
     and exists (select 1 from public.chat_members m where m.channel_id = c.id and m.user_id = auth.uid())
     and exists (select 1 from public.chat_members m where m.channel_id = c.id and m.user_id = u)
   limit 1;
  if cid is null then
    insert into public.chat_channels (kind, created_by, approved) values ('dm', auth.uid(), true) returning id into cid;
    insert into public.chat_members (channel_id, user_id) values (cid, auth.uid()), (cid, u);
  end if;
  return cid;
end $$;

-- ---------- Messaggi: anti-spam e ora dell'ultimo messaggio ----------
create or replace function public.chat_before_message() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.sender := auth.uid();
  new.created_at := now();
  new.body := btrim(new.body);
  if (select count(*) from public.chat_messages where sender = new.sender and created_at > now() - interval '15 seconds') >= 5 then
    raise exception 'Stai scrivendo troppo velocemente: aspetta qualche secondo';
  end if;
  return new;
end $$;
drop trigger if exists chat_messages_before on public.chat_messages;
create trigger chat_messages_before before insert on public.chat_messages for each row execute function public.chat_before_message();

create or replace function public.chat_after_message() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.chat_channels set last_at = new.created_at where id = new.channel_id;
  insert into public.chat_reads (channel_id, user_id, last_read_at) values (new.channel_id, new.sender, new.created_at)
  on conflict (channel_id, user_id) do update set last_read_at = excluded.last_read_at;
  return new;
end $$;
drop trigger if exists chat_messages_after on public.chat_messages;
create trigger chat_messages_after after insert on public.chat_messages for each row execute function public.chat_after_message();

-- ---------- Sicurezza (Row Level Security) ----------
alter table public.chat_channels enable row level security;
alter table public.chat_members  enable row level security;
alter table public.chat_messages enable row level security;
alter table public.chat_reads    enable row level security;
alter table public.chat_reports  enable row level security;

drop policy if exists chc_read   on public.chat_channels;
drop policy if exists chc_update on public.chat_channels;
drop policy if exists chc_delete on public.chat_channels;
create policy chc_read on public.chat_channels for select to authenticated
  using (public.chat_can_read(id) or (kind = 'group' and (created_by = auth.uid() or public.is_org())));
create policy chc_update on public.chat_channels for update to authenticated
  using (public.is_org() and kind = 'group') with check (public.is_org() and kind = 'group');
-- un organizzatore può solo rifiutare un gruppo ancora da approvare; eliminare le chat può il proprietario (ruoli.sql)
create policy chc_delete on public.chat_channels for delete to authenticated
  using (kind = 'group' and not approved and public.is_org());

drop policy if exists chm_read   on public.chat_members;
drop policy if exists chm_delete on public.chat_members;
create policy chm_read on public.chat_members for select to authenticated
  using (user_id = auth.uid() or public.chat_can_read(channel_id) or public.is_org());
-- si esce da un gruppo da soli; chi ha creato il gruppo o un organizzatore può togliere le persone
create policy chm_delete on public.chat_members for delete to authenticated
  using (user_id = auth.uid() or public.is_org()
         or exists (select 1 from public.chat_channels c where c.id = channel_id and c.kind = 'group' and c.created_by = auth.uid()));

drop policy if exists chmsg_read   on public.chat_messages;
drop policy if exists chmsg_insert on public.chat_messages;
drop policy if exists chmsg_delete on public.chat_messages;
create policy chmsg_read on public.chat_messages for select to authenticated using (public.chat_can_read(channel_id));
create policy chmsg_insert on public.chat_messages for insert to authenticated
  with check (sender = auth.uid() and public.chat_can_write(channel_id));
create policy chmsg_delete on public.chat_messages for delete to authenticated
  using (sender = auth.uid() or (public.is_org() and public.chat_can_read(channel_id)));

drop policy if exists chr_self on public.chat_reads;
create policy chr_self on public.chat_reads for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists chrep_insert on public.chat_reports;
drop policy if exists chrep_read   on public.chat_reports;
drop policy if exists chrep_update on public.chat_reports;
create policy chrep_insert on public.chat_reports for insert to authenticated with check (
  reporter = auth.uid() and public.chat_can_read(channel_id)
  and (message_id is null or exists (select 1 from public.chat_messages m where m.id = message_id and m.channel_id = chat_reports.channel_id)));
create policy chrep_read   on public.chat_reports for select to authenticated using (public.is_org());
create policy chrep_update on public.chat_reports for update to authenticated using (public.is_org()) with check (public.is_org());

-- ---------- Permessi per l'API del sito ----------
revoke all on public.chat_channels, public.chat_members, public.chat_messages, public.chat_reads, public.chat_reports from anon;
grant select, delete on public.chat_channels to authenticated;
grant update (approved, name) on public.chat_channels to authenticated;
grant select, delete on public.chat_members to authenticated;
grant select, insert, delete on public.chat_messages to authenticated;
grant select, insert, update on public.chat_reads to authenticated;
grant select, insert on public.chat_reports to authenticated;
grant update (resolved) on public.chat_reports to authenticated;
revoke execute on function public.chat_create_group(text, uuid[]), public.chat_add_member(uuid, uuid), public.chat_start_dm(uuid) from public, anon;
grant execute on function public.chat_create_group(text, uuid[]), public.chat_add_member(uuid, uuid), public.chat_start_dm(uuid) to authenticated;

-- ---------- Messaggi in tempo reale ----------
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'chat_messages') then
    alter publication supabase_realtime add table public.chat_messages;
  end if;
end $$;
