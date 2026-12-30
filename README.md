# PAUSE POUDRÉ

Site vitrine, système de réservation et PWA d'administration pour l'institut de beauté PAUSE POUDRÉ (Oran).
Réalisation : **OCTOPUS STUDIO**.

## Stack

Next.js 15 · React 19 · TypeScript · Tailwind CSS · Supabase (PostgreSQL) · Netlify

## Démarrage

```bash
npm install
cp .env.example .env.local   # puis renseigner les valeurs
npm run dev
```

## Variables d'environnement

Voir `.env.example`. Les variables `NEXT_PUBLIC_*` sont publiques (protégées par la RLS).
`SUPABASE_SECRET_KEY` et `VAPID_PRIVATE_KEY` sont **secrètes** : uniquement dans Netlify, jamais dans le dépôt.

## Branches

- `main` : production
- `phase-N-*` : une branche par phase, avec Deploy Preview Netlify

## Statut

Phase 1 (audit) terminée. Les informations commerciales de l'institut sont en attente de confirmation : aucune n'est publiée.
