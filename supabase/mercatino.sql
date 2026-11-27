-- =====================================================================
-- Katanè Titans · Mercatino vendo/scambio con messaggi interni
-- Incolla tutto in Supabase > SQL Editor > New query e premi Run.
-- Richiede schema.sql, contenuti.sql e avatar.sql già eseguiti. Si può rieseguire.
--
-- Regole di sicurezza principali:
--  * l'età dichiarata (maggiorenne / minorenne) è privata: la vedono solo l'utente e gli organizzatori;
--  * chi non ha dichiarato l'età è trattato come minorenne;
--  * se in una conversazione c'è un minorenne, si possono inviare SOLO messaggi predefiniti;
--  * gli organizzatori leggono le conversazioni con un minorenne e quelle segnalate.
-- =====================================================================

-- ---------- Interruttore della sezione ----------
alter table public.site_settings add column if not exists market_enabled boolean not null default false;

-- ---------- Dichiarazione dell'età (privata) ----------
create table if not exists public.user_private (
  user_id    uuid primary key default auth.uid() references auth.users on delete cascade,
  is_minor   boolean not null,
  updated_at timestamptz not null default now()
);
alter table public.user_private enable row level security;
drop policy if exists up_self on public.user_private;
drop policy if exists up_org on public.user_private;
create policy up_self on public.user_private for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy up_org  on public.user_private for select to authenticated using (public.is_org());
grant select, insert, update on public.user_private to authenticated;

create or replace function public.is_minor_user(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_minor from public.user_private where user_id = uid), true)
$$;

-- ---------- Annunci ----------
create table if not exists public.listings (
  id         uuid primary key default gen_random_uuid(),
  owner      uuid not null default auth.uid() references auth.users on delete cascade,
  title      text not null check (char_length(title) between 3 and 80),
  descr      text check (char_length(descr) <= 1500),
  kind       text not null check (kind in ('vendo','scambio','entrambi')),
  price      numeric(7,2) check (price is null or (price >= 0 and price <= 5000)),
  condition  text not null default 'usato' check (condition in ('nuovo','come nuovo','usato')),
  city       text check (char_length(city) <= 60),
  photos     text[] not null default '{}' check (cardinality(photos) <= 3),
  status     text not null default 'attivo' check (status in ('attivo','riservato','chiuso')),
  hidden     boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists listings_owner on public.listings (owner);
alter table public.listings enable row level security;
drop policy if exists l_read on public.listings;
drop policy if exists l_insert on public.listings;
drop policy if exists l_update on public.listings;
drop policy if exists l_delete on public.listings;
create policy l_read on public.listings for select using (not hidden or owner = auth.uid() or public.is_org());
create policy l_insert on public.listings for insert to authenticated with check (
  owner = auth.uid() and hidden = false
  and exists (select 1 from public.players p where p.user_id = auth.uid())
  and exists (select 1 from public.user_private u where u.user_id = auth.uid()));
create policy l_update on public.listings for update to authenticated
  using (public.is_org() or (owner = auth.uid() and hidden = false))
  with check (public.is_org() or (owner = auth.uid() and hidden = false));
create policy l_delete on public.listings for delete to authenticated using (owner = auth.uid() or public.is_org());
grant select on public.listings to anon, authenticated;
grant insert, update, delete on public.listings to authenticated;

-- ---------- Conversazioni ----------
create table if not exists public.conversations (
  id             uuid primary key default gen_random_uuid(),
  listing_id     uuid not null references public.listings on delete cascade,
  buyer          uuid not null default auth.uid() references auth.users on delete cascade,
  seller         uuid not null references auth.users on delete cascade,
  created_at     timestamptz not null default now(),
  last_at        timestamptz not null default now(),
  buyer_read_at  timestamptz,
  seller_read_at timestamptz,
  unique (listing_id, buyer),
  check (buyer <> seller)
);

create table if not exists public.reports (
  id              uuid primary key default gen_random_uuid(),
  listing_id      uuid references public.listings on delete cascade,
  conversation_id uuid references public.conversations on delete cascade,
  reporter        uuid not null default auth.uid() references auth.users on delete cascade,
  reason          text not null check (char_length(reason) between 3 and 500),
  resolved        boolean not null default false,
  created_at      timestamptz not null default now(),
  check (listing_id is not null or conversation_id is not null)
);

create or replace function public.is_participant(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.conversations c where c.id = cid and auth.uid() in (c.buyer, c.seller))
$$;
create or replace function public.conv_has_minor(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.conversations c where c.id = cid
                 and (public.is_minor_user(c.buyer) or public.is_minor_user(c.seller)))
$$;
create or replace function public.conv_reported(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.reports r where r.conversation_id = cid)
$$;
-- true se lo scrivente può usare il testo libero in questa conversazione (entrambi maggiorenni)
create or replace function public.conv_free_text(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select not public.conv_has_minor(cid)
$$;

alter table public.conversations enable row level security;
drop policy if exists c_read on public.conversations;
drop policy if exists c_insert on public.conversations;
drop policy if exists c_update on public.conversations;
create policy c_read on public.conversations for select to authenticated
  using (auth.uid() in (buyer, seller) or (public.is_org() and (public.conv_has_minor(id) or public.conv_reported(id))));
create policy c_insert on public.conversations for insert to authenticated with check (
  buyer = auth.uid()
  and exists (select 1 from public.listings l where l.id = listing_id and l.owner = seller and l.status <> 'chiuso' and not l.hidden)
  and exists (select 1 from public.user_private u where u.user_id = auth.uid()));
create policy c_update on public.conversations for update to authenticated using (auth.uid() in (buyer, seller)) with check (auth.uid() in (buyer, seller));
grant select, insert on public.conversations to authenticated;
grant update (buyer_read_at, seller_read_at) on public.conversations to authenticated;

-- ---------- Messaggi ----------
-- template: messaggio predefinito (1-7), obbligatorio se nella conversazione c'è un minorenne
create table if not exists public.messages (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations on delete cascade,
  sender          uuid not null default auth.uid() references auth.users on delete cascade,
  template        smallint check (template between 1 and 7),
  body            text check (char_length(body) between 1 and 1000),
  created_at      timestamptz not null default now(),
  check ((template is not null and body is null) or (template is null and body is not null))
);
create index if not exists messages_conv on public.messages (conversation_id, created_at);
alter table public.messages enable row level security;
drop policy if exists m_read on public.messages;
drop policy if exists m_insert on public.messages;
drop policy if exists m_delete on public.messages;
create policy m_read on public.messages for select to authenticated
  using (public.is_participant(conversation_id) or (public.is_org() and (public.conv_has_minor(conversation_id) or public.conv_reported(conversation_id))));
create policy m_insert on public.messages for insert to authenticated with check (
  sender = auth.uid() and public.is_participant(conversation_id)
  and (template is not null or public.conv_free_text(conversation_id)));
create policy m_delete on public.messages for delete to authenticated using (public.is_org());
grant select, insert, delete on public.messages to authenticated;

-- aggiorna l'ora dell'ultimo messaggio nella conversazione
create or replace function public.touch_conversation() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.conversations set last_at = new.created_at,
    buyer_read_at  = case when new.sender = buyer  then new.created_at else buyer_read_at end,
    seller_read_at = case when new.sender = seller then new.created_at else seller_read_at end
  where id = new.conversation_id;
  return new;
end $$;
drop trigger if exists messages_touch on public.messages;
create trigger messages_touch after insert on public.messages for each row execute function public.touch_conversation();

-- ---------- Segnalazioni ----------
alter table public.reports enable row level security;
drop policy if exists r_insert on public.reports;
drop policy if exists r_read on public.reports;
drop policy if exists r_update on public.reports;
drop policy if exists r_delete on public.reports;
create policy r_insert on public.reports for insert to authenticated with check (
  reporter = auth.uid() and (conversation_id is null or public.is_participant(conversation_id)));
create policy r_read   on public.reports for select to authenticated using (public.is_org() or reporter = auth.uid());
create policy r_update on public.reports for update to authenticated using (public.is_org()) with check (public.is_org());
create policy r_delete on public.reports for delete to authenticated using (public.is_org());
grant select, insert, update, delete on public.reports to authenticated;
grant execute on function public.is_minor_user(uuid), public.is_participant(uuid), public.conv_has_minor(uuid),
  public.conv_reported(uuid), public.conv_free_text(uuid) to authenticated;

-- ---------- Foto degli annunci: cartella personale mercatino/<id utente>/ ----------
drop policy if exists market_insert on storage.objects;
drop policy if exists market_delete on storage.objects;
create policy market_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and (storage.foldername(name))[1] = 'mercatino' and (storage.foldername(name))[2] = auth.uid()::text);
create policy market_delete on storage.objects for delete to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = 'mercatino' and (storage.foldername(name))[2] = auth.uid()::text);
