-- =============================================================================
-- PAUSE POUDRÉ — Migration 6 : sécurité (RLS + privilèges)
--
-- Supabase accorde par défaut tous les droits aux rôles "anon" et
-- "authenticated" sur les nouvelles tables. On RETIRE tout, puis on accorde
-- explicitement le strict nécessaire, en plus des politiques RLS.
--
--   anon (visiteur)      : lecture du catalogue public + fonctions de réservation.
--                          AUCUN accès aux clientes, réservations, absences, fermetures.
--   authenticated        : idem + accès complet SI role = 'admin' dans profiles.
--   service_role (serveur): contourne la RLS ; utilisé uniquement côté serveur.
-- =============================================================================

-- 1) Tout retirer ----------------------------------------------------------------
revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke all on all functions in schema public from public, anon, authenticated;
revoke all on schema private from anon, authenticated;

-- 2) RLS activée sur toutes les tables ------------------------------------------
alter table public.profiles            enable row level security;
alter table public.settings            enable row level security;
alter table public.service_categories  enable row level security;
alter table public.services            enable row level security;
alter table public.employees           enable row level security;
alter table public.employee_services   enable row level security;
alter table public.portfolio_images    enable row level security;
alter table public.business_hours      enable row level security;
alter table public.special_hours       enable row level security;
alter table public.closures            enable row level security;
alter table public.employee_schedules  enable row level security;
alter table public.employee_breaks     enable row level security;
alter table public.employee_absences   enable row level security;
alter table public.customers           enable row level security;
alter table public.bookings            enable row level security;
alter table public.booking_services    enable row level security;
alter table public.notifications       enable row level security;
alter table public.push_subscriptions  enable row level security;

-- 3) Lecture publique (anon + authenticated) ------------------------------------
grant select on public.settings, public.service_categories, public.services,
                public.employee_services, public.portfolio_images,
                public.business_hours, public.special_hours
  to anon, authenticated;

-- Employées : seulement les colonnes publiques (pas le lien vers un compte).
grant select (id, display_name, bio_fr, bio_ar, photo_path, sort_order, is_active)
  on public.employees to anon, authenticated;

create policy settings_public_read on public.settings
  for select to anon, authenticated using (true);

create policy categories_public_read on public.service_categories
  for select to anon, authenticated using (is_active);

create policy services_public_read on public.services
  for select to anon, authenticated
  using (is_active and exists (select 1 from public.service_categories c
                               where c.id = category_id and c.is_active));

create policy employees_public_read on public.employees
  for select to anon, authenticated using (is_active);

create policy employee_services_public_read on public.employee_services
  for select to anon, authenticated
  using (exists (select 1 from public.employees e where e.id = employee_id and e.is_active)
     and exists (select 1 from public.services s where s.id = service_id and s.is_active));

create policy portfolio_public_read on public.portfolio_images
  for select to anon, authenticated using (is_published);

create policy business_hours_public_read on public.business_hours
  for select to anon, authenticated using (true);

create policy special_hours_public_read on public.special_hours
  for select to anon, authenticated using (day >= current_date - 1);

-- 4) Administrateurs : accès complet --------------------------------------------
grant execute on function public.is_admin() to authenticated;

grant select, insert, update, delete on
  public.settings, public.service_categories, public.services, public.employees,
  public.employee_services, public.portfolio_images, public.business_hours,
  public.special_hours, public.closures, public.employee_schedules,
  public.employee_breaks, public.employee_absences, public.customers,
  public.booking_services
  to authenticated;
-- Réservations : pas d'INSERT direct (passer par les fonctions qui valident tout),
-- pas de DELETE (l'historique est conservé ; on annule).
grant select, update on public.bookings to authenticated;

do $$
declare
  t text;
begin
  foreach t in array array[
    'settings','service_categories','services','employees','employee_services',
    'portfolio_images','business_hours','special_hours','closures',
    'employee_schedules','employee_breaks','employee_absences','customers',
    'bookings','booking_services']
  loop
    execute format(
      'create policy %I on public.%I for all to authenticated
         using ((select public.is_admin())) with check ((select public.is_admin()))',
      t || '_admin_all', t);
  end loop;
end;
$$;

-- Le singleton settings ne peut être ni créé ni supprimé.
revoke insert, delete on public.settings from authenticated;

-- 5) Profils : chacun voit le sien ; seul un admin voit et modifie les autres.
--    Personne ne peut s'attribuer un rôle lui-même (pas d'INSERT, UPDATE réservé admin).
grant select on public.profiles to authenticated;
grant update (full_name, role) on public.profiles to authenticated;

create policy profiles_self_read on public.profiles
  for select to authenticated using (id = (select auth.uid()));
create policy profiles_admin_read on public.profiles
  for select to authenticated using ((select public.is_admin()));
create policy profiles_admin_update on public.profiles
  for update to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

-- 6) Notifications : uniquement les siennes, et seulement marquer lu/non lu.
grant select on public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;

create policy notifications_own_read on public.notifications
  for select to authenticated
  using (recipient_id = (select auth.uid()) and (select public.is_admin()));
create policy notifications_own_update on public.notifications
  for update to authenticated
  using (recipient_id = (select auth.uid()) and (select public.is_admin()))
  with check (recipient_id = (select auth.uid()));

-- 7) Abonnements push : un admin gère uniquement ses propres appareils.
grant select, insert, delete on public.push_subscriptions to authenticated;

create policy push_own_select on public.push_subscriptions
  for select to authenticated using (profile_id = (select auth.uid()));
create policy push_own_insert on public.push_subscriptions
  for insert to authenticated
  with check (profile_id = (select auth.uid()) and (select public.is_admin()));
create policy push_own_delete on public.push_subscriptions
  for delete to authenticated using (profile_id = (select auth.uid()));

-- 8) Fonctions exposées ----------------------------------------------------------
grant execute on function public.get_available_slots(uuid[], date, uuid)            to anon, authenticated;
grant execute on function public.get_available_days(uuid[], date, date, uuid)       to anon, authenticated;
grant execute on function public.create_booking(uuid[], timestamptz, text, text, boolean, uuid, uuid, text, text)
                                                                                    to anon, authenticated;
grant execute on function public.get_booking_by_token(text, text)                   to anon, authenticated;
grant execute on function public.cancel_booking(text, text)                         to anon, authenticated;

-- Fonctions admin : appelables par les comptes connectés, mais elles
-- vérifient elles-mêmes is_admin() et refusent sinon.
grant execute on function public.admin_set_booking_status(uuid, public.booking_status) to authenticated;
grant execute on function public.admin_create_booking(uuid[], uuid, timestamptz, text, text, text, text, boolean)
                                                                                    to authenticated;
grant execute on function public.admin_reschedule_booking(uuid, timestamptz, uuid)  to authenticated;

-- 9) Les futures fonctions ne sont plus exécutables par défaut par tout le monde.
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;
