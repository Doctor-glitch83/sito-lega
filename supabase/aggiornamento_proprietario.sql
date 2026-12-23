drop policy if exists tournaments_write on public.tournaments;
drop policy if exists tournaments_insert on public.tournaments;
drop policy if exists tournaments_update on public.tournaments;
create policy tournaments_insert on public.tournaments for insert to authenticated with check (public.is_org());
create policy tournaments_update on public.tournaments for update to authenticated
  using (public.is_org()) with check (public.is_org());
drop policy if exists chc_delete on public.chat_channels;
create policy chc_delete on public.chat_channels for delete to authenticated
  using (kind = 'group' and not approved and public.is_org());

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

select 'OK: eliminazioni riservate al proprietario' as esito;
