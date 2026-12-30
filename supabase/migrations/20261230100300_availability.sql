-- =============================================================================
-- PAUSE POUDRÉ — Migration 4 : moteur de disponibilités
--
-- Principe : pour un jour donné et une employée, on calcule l'ensemble des
-- périodes libres sous forme de "multirange" PostgreSQL :
--
--   disponible = (horaires institut ∩ horaires employée)
--                − pauses − absences − fermetures
--   occupé     = réservations actives (préparation + tampon inclus)
--
-- Un créneau de début S est proposé si :
--   [S, S + durée totale + préparation)          ⊂ disponible
--   [S, S + durée + préparation + tampon)        n'intersecte pas occupé
--   S respecte le délai minimum et l'horizon maximum.
--
-- Les fonctions internes vivent dans le schéma "private", non exposé par l'API.
-- =============================================================================

create schema if not exists private;
revoke all on schema private from public;

-- Convertit (jour local, heure locale) en instant absolu.
create or replace function private.local_ts(p_day date, p_time time, p_tz text)
returns timestamptz
language sql
immutable
set search_path = ''
as $$
  select (p_day + p_time) at time zone p_tz;
$$;

-- Plages d'ouverture de l'institut pour un jour (fermetures déduites).
create or replace function private.institute_windows(p_day date)
returns tstzmultirange
language plpgsql
stable
set search_path = ''
as $$
declare
  v_tz  text;
  v_win tstzmultirange;
  v_closed tstzmultirange;
begin
  select timezone into v_tz from public.settings where id = 1;

  if exists (select 1 from public.special_hours where day = p_day) then
    select coalesce(range_agg(tstzrange(private.local_ts(p_day, opens_at, v_tz),
                                        private.local_ts(p_day, closes_at, v_tz), '[)')),
                    '{}'::tstzmultirange)
      into v_win
      from public.special_hours where day = p_day;
  else
    select coalesce(range_agg(tstzrange(private.local_ts(p_day, opens_at, v_tz),
                                        private.local_ts(p_day, closes_at, v_tz), '[)')),
                    '{}'::tstzmultirange)
      into v_win
      from public.business_hours
     where weekday = extract(dow from p_day)::smallint;
  end if;

  select coalesce(range_agg(tstzrange(starts_at, ends_at, '[)')), '{}'::tstzmultirange)
    into v_closed
    from public.closures
   where tstzrange(starts_at, ends_at, '[)') &&
         tstzrange(private.local_ts(p_day, '00:00', v_tz),
                   private.local_ts(p_day + 1, '00:00', v_tz), '[)');

  return v_win - v_closed;
end;
$$;

-- Plages où une employée peut travailler ce jour-là.
create or replace function private.employee_windows(p_employee_id uuid, p_day date)
returns tstzmultirange
language plpgsql
stable
set search_path = ''
as $$
declare
  v_tz     text;
  v_sched  tstzmultirange;
  v_breaks tstzmultirange;
  v_abs    tstzmultirange;
  v_dow    smallint := extract(dow from p_day)::smallint;
begin
  select timezone into v_tz from public.settings where id = 1;

  select coalesce(range_agg(tstzrange(private.local_ts(p_day, starts_at, v_tz),
                                      private.local_ts(p_day, ends_at, v_tz), '[)')),
                  '{}'::tstzmultirange)
    into v_sched
    from public.employee_schedules
   where employee_id = p_employee_id and weekday = v_dow;

  select coalesce(range_agg(tstzrange(private.local_ts(p_day, starts_at, v_tz),
                                      private.local_ts(p_day, ends_at, v_tz), '[)')),
                  '{}'::tstzmultirange)
    into v_breaks
    from public.employee_breaks
   where employee_id = p_employee_id and weekday = v_dow;

  select coalesce(range_agg(tstzrange(starts_at, ends_at, '[)')), '{}'::tstzmultirange)
    into v_abs
    from public.employee_absences
   where employee_id = p_employee_id
     and tstzrange(starts_at, ends_at, '[)') &&
         tstzrange(private.local_ts(p_day, '00:00', v_tz),
                   private.local_ts(p_day + 1, '00:00', v_tz), '[)');

  return (private.institute_windows(p_day) * v_sched) - v_breaks - v_abs;
end;
$$;

-- Périodes déjà occupées par des réservations actives.
-- Une demande 'pending' échue est considérée comme libérée.
create or replace function private.employee_busy(
  p_employee_id uuid, p_day date, p_exclude_booking uuid default null)
returns tstzmultirange
language plpgsql
stable
set search_path = ''
as $$
declare
  v_tz text;
  v_busy tstzmultirange;
begin
  select timezone into v_tz from public.settings where id = 1;

  select coalesce(range_agg(tstzrange(starts_at, occupied_until, '[)')), '{}'::tstzmultirange)
    into v_busy
    from public.bookings
   where employee_id = p_employee_id
     and (status = 'confirmed' or (status = 'pending' and (expires_at is null or expires_at > now())))
     and (p_exclude_booking is null or id <> p_exclude_booking)
     and tstzrange(starts_at, occupied_until, '[)') &&
         tstzrange(private.local_ts(p_day - 1, '00:00', v_tz),
                   private.local_ts(p_day + 2, '00:00', v_tz), '[)');

  return v_busy;
end;
$$;

-- Vérifie et totalise une sélection de prestations.
-- Renvoie : durée de travail (durée + préparation), durée visible, prix.
create or replace function private.service_totals(
  p_service_ids uuid[], p_require_active boolean,
  out work_min int, out visible_min int, out price_dzd int, out price_is_estimate boolean)
language plpgsql
stable
set search_path = ''
as $$
declare
  v_count int;
begin
  if p_service_ids is null or cardinality(p_service_ids) = 0 then
    raise exception 'no_services' using errcode = 'P0001';
  end if;
  if cardinality(p_service_ids) > 10 then
    raise exception 'too_many_services' using errcode = 'P0001';
  end if;
  if (select count(distinct x) from unnest(p_service_ids) x) <> cardinality(p_service_ids) then
    raise exception 'duplicate_services' using errcode = 'P0001';
  end if;

  select count(*),
         sum(s.duration_min + s.prep_min),
         sum(s.duration_min),
         sum(s.price_dzd),
         bool_or(s.price_type <> 'fixed')
    into v_count, work_min, visible_min, price_dzd, price_is_estimate
    from public.services s
    join public.service_categories c on c.id = s.category_id
   where s.id = any (p_service_ids)
     and (not p_require_active or (s.is_active and c.is_active));

  if v_count <> cardinality(p_service_ids) then
    raise exception 'service_unavailable' using errcode = 'P0001';
  end if;
end;
$$;

-- Cœur du moteur : liste des (employée, début de créneau) possibles.
--   p_enforce_rules : true pour le public (délai minimum, horizon, prestations actives),
--                     false pour l'admin (peut saisir un rendez-vous rétroactif).
create or replace function private.compute_slots(
  p_service_ids uuid[],
  p_day date,
  p_employee_id uuid default null,
  p_enforce_rules boolean default true,
  p_exclude_booking uuid default null)
returns table (employee_id uuid, slot_start timestamptz)
language plpgsql
stable
set search_path = ''
as $$
declare
  s          public.settings%rowtype;
  t          record;
  v_today    date;
  v_emp      uuid;
  v_avail    tstzmultirange;
  v_busy     tstzmultirange;
  v_day_from timestamptz;
  v_day_to   timestamptz;
begin
  select * into s from public.settings where id = 1;
  select * into t from private.service_totals(p_service_ids, p_enforce_rules);

  v_today := (now() at time zone s.timezone)::date;
  if p_enforce_rules and (p_day < v_today or p_day > v_today + s.max_horizon_days) then
    return;
  end if;

  v_day_from := private.local_ts(p_day, '00:00', s.timezone);
  v_day_to   := private.local_ts(p_day + 1, '00:00', s.timezone);

  for v_emp in
    select e.id
      from public.employees e
     where e.is_active
       and (p_employee_id is null or e.id = p_employee_id)
       -- l'employée doit savoir réaliser TOUTES les prestations choisies
       and (select count(*) from public.employee_services es
             where es.employee_id = e.id and es.service_id = any (p_service_ids))
           = cardinality(p_service_ids)
     order by e.sort_order, e.id
  loop
    v_avail := private.employee_windows(v_emp, p_day);
    continue when isempty(v_avail);
    v_busy := private.employee_busy(v_emp, p_day, p_exclude_booking);

    return query
      select v_emp, g.slot
        from generate_series(v_day_from,
                             v_day_to - make_interval(mins => s.slot_interval_min),
                             make_interval(mins => s.slot_interval_min)) as g(slot)
       where tstzrange(g.slot, g.slot + make_interval(mins => t.work_min), '[)') <@ v_avail
         and not (tstzrange(g.slot, g.slot + make_interval(mins => t.work_min + s.buffer_min), '[)')
                  && v_busy)
         and (not p_enforce_rules or g.slot >= now() + make_interval(mins => s.min_notice_min));
  end loop;
end;
$$;

revoke all on all functions in schema private from public;

-- -----------------------------------------------------------------------------
-- API publique : créneaux d'un jour, regroupés par heure.
-- Ne révèle que des heures libres et des identifiants d'employées publiques.
-- -----------------------------------------------------------------------------
create or replace function public.get_available_slots(
  p_service_ids uuid[], p_day date, p_employee_id uuid default null)
returns table (slot_start timestamptz, employee_ids uuid[])
language sql
stable
security definer
set search_path = ''
as $$
  select c.slot_start, array_agg(c.employee_id order by c.employee_id)
    from private.compute_slots(p_service_ids, p_day, p_employee_id, true, null) c
   group by c.slot_start
   order by c.slot_start;
$$;

-- Jours ayant au moins un créneau libre (pour griser le calendrier). Max 62 jours.
create or replace function public.get_available_days(
  p_service_ids uuid[], p_from date, p_to date, p_employee_id uuid default null)
returns setof date
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  d date;
begin
  if p_to < p_from or p_to - p_from > 62 then
    raise exception 'invalid_range' using errcode = 'P0001';
  end if;
  d := p_from;
  while d <= p_to loop
    if exists (select 1 from private.compute_slots(p_service_ids, d, p_employee_id, true, null)) then
      return next d;
    end if;
    d := d + 1;
  end loop;
end;
$$;
