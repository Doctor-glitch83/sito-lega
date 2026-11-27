-- =====================================================================
-- Katanè Titans · contenuti del sito (impostazioni, articoli, galleria, link)
-- Incolla tutto in Supabase > SQL Editor > New query e premi Run.
-- Richiede che schema.sql sia già stato eseguito (usa public.is_org()).
-- Si può rieseguire senza perdere i dati.
-- =====================================================================

-- ---------- Impostazioni del sito (una sola riga) ----------
create table if not exists public.site_settings (
  id               int primary key default 1 check (id = 1),
  name             text not null default 'Katanè Titans' check (char_length(name) between 2 and 60),
  subtitle         text default 'Club Beyblade Catania' check (char_length(subtitle) <= 80),
  hero_title       text default 'Lancia. Gira. Vinci.' check (char_length(hero_title) <= 80),
  hero_text        text check (char_length(hero_text) <= 400),
  c_accent         text not null default '#9bd94a' check (c_accent ~* '^#[0-9a-f]{6}$'),
  c_brand          text not null default '#5b2a91' check (c_brand  ~* '^#[0-9a-f]{6}$'),
  c_dark           text not null default '#160b24' check (c_dark   ~* '^#[0-9a-f]{6}$'),
  c_second         text not null default '#a83bd1' check (c_second ~* '^#[0-9a-f]{6}$'),
  logo_url         text check (logo_url is null or logo_url ~ '^https://'),
  hero_url         text check (hero_url is null or hero_url ~ '^https://'),
  articles_enabled boolean not null default false,
  gallery_enabled  boolean not null default true,
  footer_note      text check (char_length(footer_note) <= 300),
  updated_at       timestamptz not null default now()
);
insert into public.site_settings (id, hero_text, footer_note) values (1,
  'Il club Beyblade X di Catania: tornei ranked, sfide libere e una community che si ritrova ogni settimana attorno allo stadio.',
  'Club amatoriale di Catania, non affiliato a Takara Tomy, Hasbro né ai titolari del marchio Beyblade.')
on conflict (id) do nothing;

-- ---------- Articoli ----------
create table if not exists public.articles (
  id           uuid primary key default gen_random_uuid(),
  title        text not null check (char_length(title) between 3 and 140),
  summary      text check (char_length(summary) <= 300),
  body         text check (char_length(body) <= 20000),
  cover_url    text check (cover_url is null or cover_url ~ '^https://'),
  published    boolean not null default false,
  published_at timestamptz,
  created_by   uuid default auth.uid() references auth.users on delete set null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

-- ---------- Galleria ----------
create table if not exists public.gallery (
  id         uuid primary key default gen_random_uuid(),
  image_url  text not null check (image_url ~ '^https://'),
  caption    text check (char_length(caption) <= 140),
  link_url   text check (link_url is null or link_url ~ '^https://'),
  sort       int not null default 0,
  created_at timestamptz not null default now()
);

-- ---------- Collegamenti (Instagram, WhatsApp, pagine esterne) ----------
create table if not exists public.links (
  id         uuid primary key default gen_random_uuid(),
  label      text not null check (char_length(label) between 2 and 40),
  url        text not null check (url ~ '^https://'),
  sort       int not null default 0,
  created_at timestamptz not null default now()
);

-- ---------- Sicurezza ----------
alter table public.site_settings enable row level security;
alter table public.articles      enable row level security;
alter table public.gallery       enable row level security;
alter table public.links         enable row level security;

drop policy if exists settings_read on public.site_settings;
drop policy if exists settings_write on public.site_settings;
create policy settings_read  on public.site_settings for select using (true);
create policy settings_write on public.site_settings for update to authenticated using (public.is_org()) with check (public.is_org());

drop policy if exists articles_read on public.articles;
drop policy if exists articles_write on public.articles;
create policy articles_read  on public.articles for select using (published or public.is_org());
create policy articles_write on public.articles for all to authenticated using (public.is_org()) with check (public.is_org());

drop policy if exists gallery_read on public.gallery;
drop policy if exists gallery_write on public.gallery;
create policy gallery_read  on public.gallery for select using (true);
create policy gallery_write on public.gallery for all to authenticated using (public.is_org()) with check (public.is_org());

drop policy if exists links_read on public.links;
drop policy if exists links_write on public.links;
create policy links_read  on public.links for select using (true);
create policy links_write on public.links for all to authenticated using (public.is_org()) with check (public.is_org());

grant select on public.site_settings, public.articles, public.gallery, public.links to anon, authenticated;
grant update on public.site_settings to authenticated;
grant insert, update, delete on public.articles, public.gallery, public.links to authenticated;

-- ---------- Spazio per le immagini (bucket "media") ----------
-- Pubblico in lettura, solo immagini, massimo 5 MB a file. Caricano solo gli organizzatori.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('media', 'media', true, 5242880, array['image/png','image/jpeg','image/webp','image/gif'])
on conflict (id) do update set public = true, file_size_limit = 5242880,
  allowed_mime_types = array['image/png','image/jpeg','image/webp','image/gif'];

drop policy if exists media_read on storage.objects;
drop policy if exists media_insert on storage.objects;
drop policy if exists media_update on storage.objects;
drop policy if exists media_delete on storage.objects;
create policy media_read   on storage.objects for select using (bucket_id = 'media');
create policy media_insert on storage.objects for insert to authenticated with check (bucket_id = 'media' and public.is_org());
create policy media_update on storage.objects for update to authenticated using (bucket_id = 'media' and public.is_org());
create policy media_delete on storage.objects for delete to authenticated using (bucket_id = 'media' and public.is_org());
