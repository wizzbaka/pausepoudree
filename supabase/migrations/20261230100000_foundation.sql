-- =============================================================================
-- PAUSE POUDRÉ — Migration 1 : fondations
-- Extensions, types, profils administrateurs, paramètres, catalogue.
-- Non destructive : uniquement des CREATE.
-- =============================================================================

create extension if not exists btree_gist with schema extensions;

-- -----------------------------------------------------------------------------
-- Types
-- -----------------------------------------------------------------------------
create type public.booking_status as enum (
  'pending', 'confirmed', 'rejected', 'cancelled', 'completed', 'no_show', 'expired'
);

create type public.booking_source as enum ('online', 'admin');

create type public.price_type as enum ('fixed', 'from', 'on_request');

create type public.app_role as enum ('admin', 'staff');

-- -----------------------------------------------------------------------------
-- Utilitaire : updated_at automatique
-- -----------------------------------------------------------------------------
create or replace function public.tg_set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- -----------------------------------------------------------------------------
-- Profils : un compte Supabase Auth n'a AUCUN droit tant qu'un rôle
-- ne lui est pas attribué manuellement (pas d'admin automatique).
-- -----------------------------------------------------------------------------
create table public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  full_name   text,
  role        public.app_role,              -- null = aucun accès
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create trigger profiles_updated_at before update on public.profiles
  for each row execute function public.tg_set_updated_at();

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, full_name)
  values (new.id, new.raw_user_meta_data ->> 'full_name')
  on conflict (id) do nothing;
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Vrai uniquement pour un utilisateur connecté dont le rôle est 'admin'.
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role = 'admin'
  );
$$;

-- -----------------------------------------------------------------------------
-- Paramètres (une seule ligne, id = 1)
-- -----------------------------------------------------------------------------
create table public.settings (
  id                           smallint primary key default 1 check (id = 1),
  timezone                     text not null default 'Africa/Algiers',
  auto_confirm                 boolean not null default false,   -- défaut : confirmation manuelle
  slot_interval_min            int not null default 15  check (slot_interval_min between 5 and 120),
  min_notice_min               int not null default 120 check (min_notice_min >= 0),
  max_horizon_days             int not null default 60  check (max_horizon_days between 1 and 365),
  cancellation_deadline_hours  int not null default 24  check (cancellation_deadline_hours >= 0),
  pending_expiry_min           int not null default 1440 check (pending_expiry_min between 15 and 10080),
  buffer_min                   int not null default 0   check (buffer_min between 0 and 120),
  max_bookings_per_phone_day   int not null default 3   check (max_bookings_per_phone_day between 1 and 20),
  -- Coordonnées publiques : vides tant qu'elles ne sont pas confirmées.
  contact_phone                text,
  contact_whatsapp             text,
  contact_instagram            text default 'https://www.instagram.com/pause_poudree/',
  contact_address              text,
  contact_maps_url             text,
  updated_at                   timestamptz not null default now()
);

insert into public.settings (id) values (1);

create trigger settings_updated_at before update on public.settings
  for each row execute function public.tg_set_updated_at();

-- -----------------------------------------------------------------------------
-- Catalogue
-- -----------------------------------------------------------------------------
create table public.service_categories (
  id          uuid primary key default gen_random_uuid(),
  slug        text not null unique check (slug ~ '^[a-z0-9-]+$'),
  name_fr     text not null check (length(name_fr) between 1 and 80),
  name_ar     text check (length(name_ar) <= 80),
  sort_order  int not null default 0,
  is_active   boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create trigger service_categories_updated_at before update on public.service_categories
  for each row execute function public.tg_set_updated_at();

create table public.services (
  id              uuid primary key default gen_random_uuid(),
  category_id     uuid not null references public.service_categories (id) on delete restrict,
  name_fr         text not null check (length(name_fr) between 1 and 120),
  name_ar         text check (length(name_ar) <= 120),
  description_fr  text check (length(description_fr) <= 2000),
  description_ar  text check (length(description_ar) <= 2000),
  image_path      text,
  price_type      public.price_type not null default 'fixed',
  price_dzd       int check (price_dzd >= 0),
  price_note_fr   text check (length(price_note_fr) <= 200),
  price_note_ar   text check (length(price_note_ar) <= 200),
  duration_min    int not null check (duration_min between 5 and 600),
  prep_min        int not null default 0 check (prep_min between 0 and 120),
  is_active       boolean not null default false,   -- invisible tant que non validé
  sort_order      int not null default 0,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  constraint services_price_required check (price_type = 'on_request' or price_dzd is not null)
);

create index services_category_idx on public.services (category_id);

create trigger services_updated_at before update on public.services
  for each row execute function public.tg_set_updated_at();

create table public.employees (
  id            uuid primary key default gen_random_uuid(),
  display_name  text not null check (length(display_name) between 1 and 80),
  bio_fr        text check (length(bio_fr) <= 1000),
  bio_ar        text check (length(bio_ar) <= 1000),
  photo_path    text,
  profile_id    uuid unique references public.profiles (id) on delete set null, -- futur compte employé
  is_active     boolean not null default false,
  sort_order    int not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create trigger employees_updated_at before update on public.employees
  for each row execute function public.tg_set_updated_at();

create table public.employee_services (
  employee_id  uuid not null references public.employees (id) on delete cascade,
  service_id   uuid not null references public.services (id) on delete cascade,
  primary key (employee_id, service_id)
);

create index employee_services_service_idx on public.employee_services (service_id);

create table public.portfolio_images (
  id            uuid primary key default gen_random_uuid(),
  category      text not null check (category in
                  ('brand','home','makeup','beauty','portfolio','interior','team','promotions')),
  image_path    text not null,
  alt_fr        text not null check (length(alt_fr) between 1 and 200),
  alt_ar        text check (length(alt_ar) <= 200),
  caption_fr    text check (length(caption_fr) <= 500),
  caption_ar    text check (length(caption_ar) <= 500),
  published_on  date,
  sort_order    int not null default 0,
  is_published  boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create trigger portfolio_images_updated_at before update on public.portfolio_images
  for each row execute function public.tg_set_updated_at();
