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

select 'OK: VAR per arena pronti' as esito;
