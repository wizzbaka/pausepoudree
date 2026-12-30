-- =============================================================================
-- PAUSE POUDRÉ — Migration 3 : clientes, réservations, notifications
-- Contient la protection anti double-réservation au niveau base.
-- Non destructive.
-- =============================================================================

create table public.customers (
  id          uuid primary key default gen_random_uuid(),
  full_name   text not null check (length(full_name) between 2 and 100),
  phone       text not null unique check (phone ~ '^\+213[5-7][0-9]{8}$'),  -- mobile algérien, E.164 normalisé
  email       text check (email is null or email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  notes       text check (length(notes) <= 2000),                     -- notes internes admin
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create trigger customers_updated_at before update on public.customers
  for each row execute function public.tg_set_updated_at();

create table public.bookings (
  id                   uuid primary key default gen_random_uuid(),
  reference            text not null unique
                         default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)),
  customer_id          uuid not null references public.customers (id) on delete restrict,
  submitted_name       text not null check (length(submitted_name) between 2 and 100),
  customer_message     text check (length(customer_message) <= 1000),
  employee_id          uuid not null references public.employees (id) on delete restrict,
  starts_at            timestamptz not null,
  ends_at              timestamptz not null,   -- fin visible pour la cliente
  occupied_until       timestamptz not null,   -- fin + préparation + tampon : bloque l'agenda
  status               public.booking_status not null default 'pending',
  source               public.booking_source not null default 'online',
  total_price_dzd      int check (total_price_dzd >= 0),
  price_is_estimate    boolean not null default false,  -- vrai si une prestation est "à partir de" / sur devis
  total_duration_min   int not null check (total_duration_min > 0),
  expires_at           timestamptz,             -- échéance d'une demande 'pending'
  cancel_token_hash    text,                    -- sha256 du jeton d'annulation remis à la cliente
  idempotency_key      uuid unique,             -- empêche les doubles envois
  privacy_consent_at   timestamptz,
  admin_notes          text check (length(admin_notes) <= 2000),
  status_changed_at    timestamptz not null default now(),
  created_by           uuid references public.profiles (id) on delete set null,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  check (ends_at > starts_at),
  check (occupied_until >= ends_at),

  -- ⛔ PROTECTION ANTI DOUBLE-RÉSERVATION
  -- Deux réservations actives (en attente ou confirmées) d'une même employée
  -- ne peuvent JAMAIS se chevaucher, même en cas d'envois simultanés.
  constraint bookings_no_overlap exclude using gist (
    employee_id with =,
    tstzrange(starts_at, occupied_until, '[)') with &&
  ) where (status in ('pending', 'confirmed'))
);

create index bookings_starts_idx    on public.bookings (starts_at);
create index bookings_status_idx    on public.bookings (status);
create index bookings_customer_idx  on public.bookings (customer_id);
create index bookings_employee_idx  on public.bookings (employee_id, starts_at);
create index bookings_pending_exp_idx on public.bookings (expires_at) where status = 'pending';

create trigger bookings_updated_at before update on public.bookings
  for each row execute function public.tg_set_updated_at();

-- Prestations d'une réservation : copie figée du nom, prix et durée au moment
-- de la réservation (un changement de tarif ne modifie pas l'historique).
create table public.booking_services (
  booking_id    uuid not null references public.bookings (id) on delete cascade,
  service_id    uuid not null references public.services (id) on delete restrict,
  position      smallint not null,
  name_fr       text not null,
  price_type    public.price_type not null,
  price_dzd     int,
  duration_min  int not null,
  prep_min      int not null default 0,
  primary key (booking_id, position)
);
create index booking_services_service_idx on public.booking_services (service_id);

-- Notifications internes (une ligne par administrateur destinataire).
create table public.notifications (
  id            uuid primary key default gen_random_uuid(),
  recipient_id  uuid not null references public.profiles (id) on delete cascade,
  kind          text not null check (kind in
                  ('booking_created','booking_cancelled','booking_updated','booking_upcoming')),
  booking_id    uuid references public.bookings (id) on delete cascade,
  read_at       timestamptz,
  created_at    timestamptz not null default now()
);
create index notifications_recipient_idx on public.notifications (recipient_id, created_at desc);
create index notifications_unread_idx on public.notifications (recipient_id) where read_at is null;

-- Abonnements Web Push des appareils administrateurs.
create table public.push_subscriptions (
  id            uuid primary key default gen_random_uuid(),
  profile_id    uuid not null references public.profiles (id) on delete cascade,
  endpoint      text not null unique,
  p256dh        text not null,
  auth          text not null,
  user_agent    text,
  created_at    timestamptz not null default now(),
  last_used_at  timestamptz
);
create index push_subscriptions_profile_idx on public.push_subscriptions (profile_id);
