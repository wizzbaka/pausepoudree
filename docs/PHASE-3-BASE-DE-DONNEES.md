# Phase 3 — Base de données et moteur de réservation

**Statut : appliquées le 30/12/2026 au projet Supabase `pause-poudree` (réf. upyybtzfdbugzwdlgzil), avec accord du propriétaire.**

## Migrations (`supabase/migrations/`)

| Fichier | Contenu | Destructif ? |
|---|---|---|
| `…100000_foundation.sql` | Extension `btree_gist`, types, profils, `is_admin()`, paramètres, catalogue (catégories, prestations, employées, portfolio) | Non |
| `…100100_scheduling.sql` | Horaires institut, horaires exceptionnels, fermetures, horaires / pauses / absences des employées | Non |
| `…100200_bookings.sql` | Clientes, réservations (**contrainte anti-chevauchement**), prestations réservées, notifications, abonnements push | Non |
| `…100300_availability.sql` | Moteur de disponibilités (schéma `private`) + `get_available_slots`, `get_available_days` | Non |
| `…100400_booking_functions.sql` | `create_booking`, `cancel_booking`, `get_booking_by_token`, fonctions admin, triggers | Non |
| `…100500_security.sql` | RLS sur toutes les tables, retrait des droits par défaut de Supabase, droits explicites | Non (retire des droits par défaut) |
| `…100600_cron.sql` | Tâche `pg_cron` : expiration des demandes toutes les 5 min (Supabase uniquement) | Non |

## Fonctions importantes

### Protection anti double-réservation — contrainte `bookings_no_overlap`
Contrainte d'exclusion PostgreSQL : pour une même employée, deux réservations `pending` ou `confirmed`
ne peuvent pas avoir des périodes d'occupation qui se chevauchent. Elle est vérifiée par la base elle-même,
de façon atomique : même deux envois à la même milliseconde ne peuvent pas passer tous les deux.

### `get_available_slots(prestations, jour, employée?)`
Calcule les débuts de créneaux possibles :
`(horaires institut ∩ horaires employée) − pauses − absences − fermetures`, puis retire les périodes occupées.
Un créneau n'est proposé que si **toute** la durée (prestations + préparation) tient dans une période libre.
Respecte l'intervalle (15 min), le délai minimum et l'horizon maximum. Ne renvoie que des heures et des identifiants
d'employées publiques.

### `create_booking(...)` — appelable par le public
1. Double envoi (même `idempotency_key`) → renvoie la réservation existante.
2. Valide consentement, nom, téléphone (mobile algérien normalisé en +213…), e-mail, message.
3. Limite anti-abus : 3 réservations en ligne par téléphone sur 24 h (réglable).
4. Crée la fiche cliente si elle n'existe pas ; **ne modifie jamais** une fiche existante.
5. Revérifie le créneau côté serveur avec le même moteur, puis insère. Si une réservation concurrente
   a pris la place, essaie l'employée disponible suivante, sinon renvoie `slot_taken`.
6. Statut `pending` (ou `confirmed` si confirmation automatique activée) ; échéance configurable.
7. Renvoie une référence + un jeton secret (seul son empreinte SHA-256 est stockée).

### `cancel_booking(référence, jeton)` / `get_booking_by_token(référence, jeton)`
La cliente consulte / annule avec sa référence + jeton. Mauvais jeton → `not_found` (aucune information divulguée).
Annulation refusée après le délai configuré.

### Fonctions admin (`admin_set_booking_status`, `admin_create_booking`, `admin_reschedule_booking`)
Refusent toute personne dont le profil n'a pas `role = 'admin'`.
Transitions autorisées : pending → confirmed / rejected / cancelled ; confirmed → cancelled / completed / no_show ;
completed ↔ no_show (correction). Rejected / cancelled / expired sont définitifs.
Les horaires d'un rendez-vous ne peuvent être changés que via `admin_reschedule_booking`, qui revérifie tout.

## Sécurité
- Visiteur (`anon`) : lecture du catalogue actif, des horaires, du portfolio publié et des paramètres ;
  exécution des 5 fonctions publiques. **Aucun accès** aux clientes, réservations, absences, fermetures, notifications.
- Compte connecté : aucun droit tant que l'administrateur n'a pas attribué `role = 'admin'` dans `profiles`.
  Personne ne peut s'attribuer ce rôle soi-même.
- Fonctions internes dans le schéma `private`, non exposé par l'API.
- Aucune clé secrète n'est nécessaire pour réserver : tout passe par la clé publique + RLS + fonctions contrôlées.

## Décision à noter
Ajout d'un statut **`expired`** (en plus des 6 du brief) pour distinguer une demande non traitée à temps
d'un refus ou d'une annulation.

## Tests (`supabase/tests/`)
PostgreSQL 17.12 local (même version que Supabase) avec un environnement Supabase reproduit
(rôles `anon` / `authenticated`, `auth.uid()`, droits par défaut). **43/43 réussis**, sur 3 exécutions.
Couvre les scénarios 1–14, 18–20 du cahier des charges (13 : enregistrement en base ; l'upload de fichiers
sera testé en phase 5). Les scénarios 15–17 (PWA, hors ligne, arabe) concernent des phases ultérieures.

```bash
cd supabase/tests && npm install && npm test
```

## Application en production (30/12/2026)
- 7 migrations appliquées dans l'ordre, sans erreur. Projets `octopus-store` et `set-lashes` non touchés.
- Contrôle de sécurité Supabase : 0 erreur. Avertissements « fonction SECURITY DEFINER exécutable » sur les
  5 fonctions publiques et les fonctions admin : **voulu** (elles valident tout elles-mêmes).
- Test en ligne dans une transaction annulée : chevauchement refusé (fonction et insertion directe),
  anon sans accès aux clientes / réservations / fonctions admin. Aucune donnée de test conservée.
- Aucun compte administrateur créé.
