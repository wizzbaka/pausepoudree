-- =============================================================================
-- PAUSE POUDRÉ — Migration 2 : horaires, pauses, absences, fermetures
-- Heures locales (Africa/Algiers) pour les règles hebdomadaires,
-- timestamptz pour les événements datés. Non destructive.
-- weekday : 0 = dimanche … 6 = samedi (convention PostgreSQL extract(dow)).
-- =============================================================================

-- Horaires d'ouverture de l'institut : plusieurs périodes possibles par jour.
create table public.business_hours (
  id        uuid primary key default gen_random_uuid(),
  weekday   smallint not null check (weekday between 0 and 6),
  opens_at  time not null,
  closes_at time not null,
  check (closes_at > opens_at)
);
create index business_hours_weekday_idx on public.business_hours (weekday);

-- Horaires exceptionnels pour une date : s'ils existent, ils REMPLACENT
-- les horaires hebdomadaires de ce jour-là.
create table public.special_hours (
  id        uuid primary key default gen_random_uuid(),
  day       date not null,
  opens_at  time not null,
  closes_at time not null,
  note      text check (length(note) <= 200),
  check (closes_at > opens_at)
);
create index special_hours_day_idx on public.special_hours (day);

-- Fermetures (jour férié, congés, créneau bloqué) : intervalle quelconque.
create table public.closures (
  id          uuid primary key default gen_random_uuid(),
  starts_at   timestamptz not null,
  ends_at     timestamptz not null,
  reason      text check (length(reason) <= 200),
  created_at  timestamptz not null default now(),
  check (ends_at > starts_at)
);
create index closures_range_idx on public.closures using gist (tstzrange(starts_at, ends_at, '[)'));

-- Horaires de travail hebdomadaires de chaque employée.
create table public.employee_schedules (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references public.employees (id) on delete cascade,
  weekday      smallint not null check (weekday between 0 and 6),
  starts_at    time not null,
  ends_at      time not null,
  check (ends_at > starts_at)
);
create index employee_schedules_emp_idx on public.employee_schedules (employee_id, weekday);

-- Pauses récurrentes (ex. déjeuner).
create table public.employee_breaks (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references public.employees (id) on delete cascade,
  weekday      smallint not null check (weekday between 0 and 6),
  starts_at    time not null,
  ends_at      time not null,
  check (ends_at > starts_at)
);
create index employee_breaks_emp_idx on public.employee_breaks (employee_id, weekday);

-- Absences / jours off datés.
create table public.employee_absences (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references public.employees (id) on delete cascade,
  starts_at    timestamptz not null,
  ends_at      timestamptz not null,
  reason       text check (length(reason) <= 200),
  created_at   timestamptz not null default now(),
  check (ends_at > starts_at)
);
create index employee_absences_range_idx
  on public.employee_absences using gist (employee_id, tstzrange(starts_at, ends_at, '[)'));
