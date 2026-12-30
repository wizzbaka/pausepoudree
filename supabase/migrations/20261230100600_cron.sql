-- =============================================================================
-- PAUSE POUDRÉ — Migration 7 : tâche planifiée (Supabase uniquement)
-- Passe en 'expired' les demandes en attente échues, toutes les 5 minutes.
-- (Le moteur les ignore déjà en temps réel ; ceci tient l'historique à jour.)
-- =============================================================================

create extension if not exists pg_cron;

select cron.schedule(
  'pause-poudree-expire-pending',
  '*/5 * * * *',
  $$select private.expire_pending_bookings()$$
);
