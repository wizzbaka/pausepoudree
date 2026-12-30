-- =============================================================================
-- PAUSE POUDRÉ — Migration 5 : fonctions de réservation
--
-- Public :  create_booking, cancel_booking, get_booking_by_token
-- Admin  :  admin_set_booking_status, admin_create_booking, admin_reschedule_booking
-- Triggers : transitions de statut, verrouillage des horaires, notifications.
--
-- Codes d'erreur renvoyés (message de l'exception) — traduits par le site :
--   consent_required, invalid_name, invalid_phone, invalid_email, message_too_long,
--   no_services, too_many_services, duplicate_services, service_unavailable,
--   slot_unavailable, slot_taken, rate_limited, not_found,
--   cancellation_deadline_passed, invalid_transition, forbidden
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Normalisation du téléphone : accepte 05/06/07…, +213…, 00213…, avec espaces,
-- tirets ou points. Renvoie +2135XXXXXXXX ou NULL si invalide.
-- -----------------------------------------------------------------------------
create or replace function private.normalize_phone(p_raw text)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v text := regexp_replace(coalesce(p_raw, ''), '[\s\.\-\(\)]', '', 'g');
begin
  if v ~ '^00213' then v := '+213' || substr(v, 6);
  elsif v ~ '^213'  then v := '+' || v;
  elsif v ~ '^0'    then v := '+213' || substr(v, 2);
  end if;
  if v ~ '^\+213[5-7][0-9]{8}$' then return v; end if;
  return null;
end;
$$;

create or replace function private.new_token()
returns text
language sql
volatile
set search_path = ''
as $$
  select replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
$$;

create or replace function private.hash_token(p_token text)
returns text
language sql
immutable
set search_path = ''
as $$
  select encode(sha256(convert_to(p_token, 'UTF8')), 'hex');
$$;

-- Libère les demandes en attente dont l'échéance est passée.
create or replace function private.expire_pending_bookings()
returns int
language plpgsql
set search_path = ''
as $$
declare
  n int;
begin
  perform set_config('pp.via_rpc', 'on', true);
  update public.bookings
     set status = 'expired'
   where status = 'pending' and expires_at is not null and expires_at <= now();
  get diagnostics n = row_count;
  return n;
end;
$$;

-- Insertion commune (public et admin). Essaie chaque employée candidate ;
-- si une autre réservation a pris le créneau entre-temps, la contrainte
-- d'exclusion lève 23P01 et on tente l'employée suivante.
create or replace function private.insert_booking(
  p_service_ids uuid[], p_employee_id uuid, p_starts_at timestamptz,
  p_customer_id uuid, p_submitted_name text, p_message text,
  p_status public.booking_status, p_source public.booking_source,
  p_enforce_rules boolean, p_idempotency_key uuid, p_token_hash text,
  p_consent_at timestamptz, p_created_by uuid, p_admin_notes text)
returns public.bookings
language plpgsql
set search_path = ''
as $$
declare
  s       public.settings%rowtype;
  t       record;
  v_day   date;
  v_emp   uuid;
  v_row   public.bookings;
  v_found boolean := false;
begin
  select * into s from public.settings where id = 1;
  select * into t from private.service_totals(p_service_ids, p_enforce_rules);
  v_day := (p_starts_at at time zone s.timezone)::date;

  perform private.expire_pending_bookings();

  for v_emp in
    select c.employee_id
      from private.compute_slots(p_service_ids, v_day, p_employee_id, p_enforce_rules, null) c
     where c.slot_start = p_starts_at
     order by (select count(*) from public.bookings b      -- répartir la charge
                where b.employee_id = c.employee_id
                  and b.status in ('pending', 'confirmed')
                  and (b.starts_at at time zone s.timezone)::date = v_day),
              c.employee_id
  loop
    v_found := true;
    begin
      perform set_config('pp.via_rpc', 'on', true);
      insert into public.bookings (
        customer_id, submitted_name, customer_message, employee_id,
        starts_at, ends_at, occupied_until, status, source,
        total_price_dzd, price_is_estimate, total_duration_min,
        expires_at, cancel_token_hash, idempotency_key, privacy_consent_at,
        created_by, admin_notes)
      values (
        p_customer_id, p_submitted_name, p_message, v_emp,
        p_starts_at,
        p_starts_at + make_interval(mins => t.visible_min),
        p_starts_at + make_interval(mins => t.work_min + s.buffer_min),
        p_status, p_source,
        t.price_dzd, coalesce(t.price_is_estimate, false), t.visible_min,
        case when p_status = 'pending'
             then now() + make_interval(mins => s.pending_expiry_min) end,
        p_token_hash, p_idempotency_key, p_consent_at,
        p_created_by, p_admin_notes)
      returning * into v_row;

      insert into public.booking_services
        (booking_id, service_id, position, name_fr, price_type, price_dzd, duration_min, prep_min)
      select v_row.id, sv.id, x.ord, sv.name_fr, sv.price_type, sv.price_dzd, sv.duration_min, sv.prep_min
        from unnest(p_service_ids) with ordinality as x(sid, ord)
        join public.services sv on sv.id = x.sid;

      return v_row;
    exception when exclusion_violation then
      continue;  -- créneau pris par une réservation concurrente : employée suivante
    end;
  end loop;

  if v_found then
    raise exception 'slot_taken' using errcode = 'P0001';
  end if;
  raise exception 'slot_unavailable' using errcode = 'P0001';
end;
$$;

revoke all on all functions in schema private from public;

-- =============================================================================
-- PUBLIC : créer une réservation
-- =============================================================================
create or replace function public.create_booking(
  p_service_ids      uuid[],
  p_starts_at        timestamptz,
  p_full_name        text,
  p_phone            text,
  p_privacy_consent  boolean,
  p_idempotency_key  uuid,
  p_employee_id      uuid default null,
  p_email            text default null,
  p_message          text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  s          public.settings%rowtype;
  v_name     text := btrim(regexp_replace(coalesce(p_full_name, ''), '\s+', ' ', 'g'));
  v_phone    text := private.normalize_phone(p_phone);
  v_email    text := nullif(btrim(coalesce(p_email, '')), '');
  v_message  text := nullif(btrim(coalesce(p_message, '')), '');
  v_customer uuid;
  v_token    text;
  v_row      public.bookings;
  v_existing public.bookings;
begin
  select * into s from public.settings where id = 1;

  if p_idempotency_key is null then
    raise exception 'missing_idempotency_key' using errcode = 'P0001';
  end if;

  -- Double envoi (double clic, réseau instable) : on renvoie la réservation existante.
  select * into v_existing from public.bookings where idempotency_key = p_idempotency_key;
  if found then
    return jsonb_build_object(
      'booking_id', v_existing.id, 'reference', v_existing.reference,
      'status', v_existing.status, 'starts_at', v_existing.starts_at,
      'ends_at', v_existing.ends_at, 'cancel_token', null, 'duplicate', true);
  end if;

  if p_privacy_consent is not true then
    raise exception 'consent_required' using errcode = 'P0001';
  end if;
  if length(v_name) not between 2 and 100 then
    raise exception 'invalid_name' using errcode = 'P0001';
  end if;
  if v_phone is null then
    raise exception 'invalid_phone' using errcode = 'P0001';
  end if;
  if v_email is not null and (length(v_email) > 254 or v_email !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$') then
    raise exception 'invalid_email' using errcode = 'P0001';
  end if;
  if length(v_message) > 1000 then
    raise exception 'message_too_long' using errcode = 'P0001';
  end if;

  -- Limite anti-abus : nombre de réservations en ligne par téléphone sur 24 h.
  if (select count(*) from public.bookings b
        join public.customers c on c.id = b.customer_id
       where c.phone = v_phone and b.source = 'online'
         and b.created_at > now() - interval '24 hours') >= s.max_bookings_per_phone_day then
    raise exception 'rate_limited' using errcode = 'P0001';
  end if;

  -- Fiche cliente : créée si nouvelle. Une fiche existante n'est JAMAIS modifiée
  -- par un visiteur anonyme (le nom saisi est conservé sur la réservation).
  insert into public.customers (full_name, phone, email)
  values (v_name, v_phone, v_email)
  on conflict (phone) do nothing
  returning id into v_customer;
  if v_customer is null then
    select id into v_customer from public.customers where phone = v_phone;
  end if;

  v_token := private.new_token();

  v_row := private.insert_booking(
    p_service_ids, p_employee_id, p_starts_at, v_customer, v_name, v_message,
    case when s.auto_confirm then 'confirmed'::public.booking_status
         else 'pending'::public.booking_status end,
    'online', true, p_idempotency_key, private.hash_token(v_token),
    now(), null, null);

  return jsonb_build_object(
    'booking_id', v_row.id, 'reference', v_row.reference, 'status', v_row.status,
    'starts_at', v_row.starts_at, 'ends_at', v_row.ends_at,
    'cancel_token', v_token, 'duplicate', false);
end;
$$;

-- =============================================================================
-- PUBLIC : consulter sa réservation (référence + jeton secret obligatoires)
-- =============================================================================
create or replace function public.get_booking_by_token(p_reference text, p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  b public.bookings;
  s public.settings%rowtype;
begin
  select * into s from public.settings where id = 1;
  select * into b from public.bookings
   where reference = upper(p_reference)
     and cancel_token_hash = private.hash_token(coalesce(p_token, ''));
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  return jsonb_build_object(
    'reference', b.reference,
    'status', case when b.status = 'pending' and b.expires_at <= now() then 'expired' else b.status::text end,
    'starts_at', b.starts_at, 'ends_at', b.ends_at,
    'name', b.submitted_name,
    'employee', (select display_name from public.employees where id = b.employee_id),
    'total_price_dzd', b.total_price_dzd, 'price_is_estimate', b.price_is_estimate,
    'services', (select jsonb_agg(jsonb_build_object('name', name_fr, 'duration_min', duration_min)
                                  order by position)
                   from public.booking_services where booking_id = b.id),
    'can_cancel', b.status in ('pending', 'confirmed')
                  and b.starts_at - make_interval(hours => s.cancellation_deadline_hours) > now());
end;
$$;

-- =============================================================================
-- PUBLIC : annuler sa réservation (respecte le délai d'annulation)
-- =============================================================================
create or replace function public.cancel_booking(p_reference text, p_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  b public.bookings;
  s public.settings%rowtype;
begin
  select * into s from public.settings where id = 1;
  select * into b from public.bookings
   where reference = upper(p_reference)
     and cancel_token_hash = private.hash_token(coalesce(p_token, ''))
   for update;
  if not found or b.status not in ('pending', 'confirmed') then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if b.starts_at - make_interval(hours => s.cancellation_deadline_hours) <= now() then
    raise exception 'cancellation_deadline_passed' using errcode = 'P0001';
  end if;

  perform set_config('pp.via_rpc', 'on', true);
  perform set_config('pp.actor', 'customer', true);
  update public.bookings set status = 'cancelled' where id = b.id;

  return jsonb_build_object('reference', b.reference, 'status', 'cancelled');
end;
$$;

-- =============================================================================
-- ADMIN
-- =============================================================================
create or replace function private.assert_admin()
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
end;
$$;

create or replace function public.admin_set_booking_status(
  p_booking_id uuid, p_status public.booking_status)
returns public.bookings
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row public.bookings;
begin
  perform private.assert_admin();
  perform set_config('pp.via_rpc', 'on', true);
  perform set_config('pp.actor', 'admin', true);
  update public.bookings set status = p_status where id = p_booking_id
  returning * into v_row;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return v_row;
end;
$$;

-- Rendez-vous saisi par l'admin : confirmé directement.
-- p_ignore_rules : autorise la saisie hors délai minimum / rétroactive
-- (les horaires, absences et chevauchements restent vérifiés).
create or replace function public.admin_create_booking(
  p_service_ids  uuid[],
  p_employee_id  uuid,
  p_starts_at    timestamptz,
  p_full_name    text,
  p_phone        text,
  p_email        text default null,
  p_admin_notes  text default null,
  p_ignore_rules boolean default true)
returns public.bookings
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name     text := btrim(regexp_replace(coalesce(p_full_name, ''), '\s+', ' ', 'g'));
  v_phone    text := private.normalize_phone(p_phone);
  v_customer uuid;
begin
  perform private.assert_admin();
  if length(v_name) not between 2 and 100 then
    raise exception 'invalid_name' using errcode = 'P0001';
  end if;
  if v_phone is null then
    raise exception 'invalid_phone' using errcode = 'P0001';
  end if;

  insert into public.customers (full_name, phone, email)
  values (v_name, v_phone, nullif(btrim(coalesce(p_email, '')), ''))
  on conflict (phone) do nothing
  returning id into v_customer;
  if v_customer is null then
    select id into v_customer from public.customers where phone = v_phone;
  end if;

  return private.insert_booking(
    p_service_ids, p_employee_id, p_starts_at, v_customer, v_name, null,
    'confirmed', 'admin', not p_ignore_rules, null, null,
    null, (select auth.uid()), p_admin_notes);
end;
$$;

-- Déplacer un rendez-vous (et/ou changer d'employée) en revérifiant tout.
create or replace function public.admin_reschedule_booking(
  p_booking_id uuid, p_new_starts_at timestamptz, p_employee_id uuid default null)
returns public.bookings
language plpgsql
security definer
set search_path = ''
as $$
declare
  s       public.settings%rowtype;
  b       public.bookings;
  v_ids   uuid[];
  v_emp   uuid;
  t       record;
  v_row   public.bookings;
begin
  perform private.assert_admin();
  select * into s from public.settings where id = 1;
  select * into b from public.bookings where id = p_booking_id for update;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if b.status not in ('pending', 'confirmed') then
    raise exception 'invalid_transition' using errcode = 'P0001';
  end if;

  select array_agg(service_id order by position) into v_ids
    from public.booking_services where booking_id = b.id;
  v_emp := coalesce(p_employee_id, b.employee_id);

  if not exists (
    select 1 from private.compute_slots(
      v_ids, (p_new_starts_at at time zone s.timezone)::date, v_emp, false, b.id) c
     where c.slot_start = p_new_starts_at) then
    raise exception 'slot_unavailable' using errcode = 'P0001';
  end if;

  select * into t from private.service_totals(v_ids, false);
  perform set_config('pp.via_rpc', 'on', true);
  begin
    update public.bookings
       set employee_id    = v_emp,
           starts_at      = p_new_starts_at,
           ends_at        = p_new_starts_at + make_interval(mins => t.visible_min),
           occupied_until = p_new_starts_at + make_interval(mins => t.work_min + s.buffer_min)
     where id = b.id
    returning * into v_row;
  exception when exclusion_violation then
    raise exception 'slot_taken' using errcode = 'P0001';
  end;
  return v_row;
end;
$$;

revoke all on all functions in schema private from public;

-- =============================================================================
-- TRIGGERS
-- =============================================================================

-- 1) Transitions de statut autorisées + horaires modifiables uniquement via RPC.
create or replace function private.tg_bookings_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  via_rpc boolean := coalesce(current_setting('pp.via_rpc', true), '') = 'on';
  ok      boolean;
begin
  if (new.starts_at, new.ends_at, new.occupied_until, new.employee_id, new.customer_id)
     is distinct from
     (old.starts_at, old.ends_at, old.occupied_until, old.employee_id, old.customer_id)
     and not via_rpc then
    raise exception 'use_reschedule_function' using errcode = 'P0001';
  end if;

  if new.status is distinct from old.status then
    ok := case old.status
      when 'pending'   then new.status in ('confirmed', 'rejected', 'cancelled', 'expired')
      when 'confirmed' then new.status in ('cancelled', 'completed', 'no_show')
      when 'completed' then new.status = 'no_show'      -- correction d'erreur de saisie
      when 'no_show'   then new.status = 'completed'
      else false                                         -- rejected / cancelled / expired : définitifs
    end;
    if not ok then
      raise exception 'invalid_transition' using errcode = 'P0001';
    end if;
    -- Seul le système peut passer une demande en "expired".
    if new.status = 'expired' and not via_rpc then
      raise exception 'invalid_transition' using errcode = 'P0001';
    end if;
    new.status_changed_at := now();
    if new.status <> 'pending' then
      new.expires_at := null;
    end if;
  end if;
  return new;
end;
$$;

create trigger bookings_guard before update on public.bookings
  for each row execute function private.tg_bookings_guard();

-- 2) Notifications pour chaque administrateur.
create or replace function private.tg_bookings_notify()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
begin
  if tg_op = 'INSERT' then
    if new.source = 'online' then v_kind := 'booking_created'; end if;
  elsif new.status is distinct from old.status
        and new.status = 'cancelled'
        and coalesce(current_setting('pp.actor', true), '') = 'customer' then
    v_kind := 'booking_cancelled';
  elsif (new.starts_at, new.employee_id) is distinct from (old.starts_at, old.employee_id) then
    v_kind := 'booking_updated';
  end if;

  if v_kind is not null then
    insert into public.notifications (recipient_id, kind, booking_id)
    select p.id, v_kind, new.id from public.profiles p where p.role = 'admin';
  end if;
  return null;
end;
$$;

create trigger bookings_notify after insert or update on public.bookings
  for each row execute function private.tg_bookings_notify();

revoke all on all functions in schema private from public;
