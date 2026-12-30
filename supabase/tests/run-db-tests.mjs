// Tests de la base PAUSE POUDRÉ sur un PostgreSQL 17 local (embedded-postgres).
// Usage : cd supabase/tests && npm install && npm test
import EmbeddedPostgres from 'embedded-postgres';
import pg from 'pg';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const migrationsDir = path.join(here, '..', 'migrations');
const dataDir = path.join(os.tmpdir(), `pp-pg-${process.pid}-${Date.now()}`);  // créé par embedded-postgres
const PORT = 54329;

const db = new EmbeddedPostgres({
  databaseDir: dataDir, user: 'postgres', password: 'postgres', port: PORT, persistent: false,
  initdbFlags: ['--encoding=UTF8', '--locale=C.UTF-8'],
  onLog: () => {}, onError: () => {},
});

const results = [];
const conn = async () => {
  const c = new pg.Client({ host: 'localhost', port: PORT, user: 'postgres', password: 'postgres', database: 'pp' });
  await c.connect();
  await c.query(`set search_path = public, extensions`);
  return c;
};

// Une "persona" = une connexion qui agit avec un rôle Supabase donné.
async function persona(role, uid = '') {
  const c = await conn();
  await c.query(`set role ${role}`);
  await c.query(`select set_config('request.jwt.claim.sub', $1, false)`, [uid]);
  return c;
}

async function test(name, fn) {
  try {
    await fn();
    results.push({ name, ok: true });
    console.log(`  ✅ ${name}`);
  } catch (e) {
    results.push({ name, ok: false, err: e.message });
    console.log(`  ❌ ${name}\n     → ${e.message}`);
  }
}
const assert = (cond, msg) => { if (!cond) throw new Error(msg); };
async function expectError(promise, code) {
  try { await promise; } catch (e) {
    assert(e.message.includes(code), `erreur attendue "${code}", reçue "${e.message}"`);
    return;
  }
  throw new Error(`erreur attendue "${code}", mais l'opération a réussi`);
}
const uuid = () => crypto.randomUUID();

async function main() {
  await db.initialise();
  await db.start();
  await db.createDatabase('pp');
  const su = await conn();

  console.log('\n▶ Application des migrations');
  await su.query(fs.readFileSync(path.join(here, 'supabase-stub.sql'), 'utf8'));
  const files = fs.readdirSync(migrationsDir).filter(f => f.endsWith('.sql')).sort();
  for (const f of files) {
    if (f.includes('_cron')) { console.log(`  ⏭  ${f} (pg_cron : Supabase uniquement)`); continue; }
    await su.query(fs.readFileSync(path.join(migrationsDir, f), 'utf8'));
    console.log(`  ✓ ${f}`);
  }

  // ---------------------------------------------------------------- données de test
  const { rows: [{ day }] } = await su.query(
    `select ((now() at time zone 'Africa/Algiers')::date + 3)::text as day`);
  const at = (hhmm) => `${day} ${hhmm}:00+01`;          // Algérie = UTC+1 toute l'année

  const adminId = uuid(), userId = uuid();
  await su.query(`insert into auth.users (id, email) values ($1,'admin@test'),($2,'random@test')`, [adminId, userId]);
  await su.query(`update profiles set role='admin' where id=$1`, [adminId]);

  const { rows: [cat] } = await su.query(
    `insert into service_categories (slug,name_fr,is_active) values ('maquillage','Maquillage',true) returning id`);
  const mk = async (name, dur, prep, price, active = true) => (await su.query(
    `insert into services (category_id,name_fr,duration_min,prep_min,price_dzd,is_active)
     values ($1,$2,$3,$4,$5,$6) returning id`, [cat.id, name, dur, prep, price, active])).rows[0].id;
  const A = await mk('TEST A 60min+15prep', 60, 15, 5000);
  const B = await mk('TEST B 30min', 30, 0, 2000);
  const C = await mk('TEST C 45min', 45, 0, 3000);
  const X = await mk('TEST X inactif', 30, 0, 1000, false);

  const emp = async (name, active, services) => {
    const id = (await su.query(`insert into employees (display_name,is_active) values ($1,$2) returning id`, [name, active])).rows[0].id;
    for (const s of services) await su.query(`insert into employee_services values ($1,$2)`, [id, s]);
    for (let d = 0; d < 7; d++)
      await su.query(`insert into employee_schedules (employee_id,weekday,starts_at,ends_at) values ($1,$2,'09:00','18:00')`, [id, d]);
    return id;
  };
  const E1 = await emp('TEST E1', true, [A, B, X]);
  const E2 = await emp('TEST E2', true, [A, C]);
  const E3 = await emp('TEST E3 inactive', false, [A, B, C]);
  for (let d = 0; d < 7; d++) {
    await su.query(`insert into business_hours (weekday,opens_at,closes_at) values ($1,'09:00','18:00')`, [d]);
    await su.query(`insert into employee_breaks (employee_id,weekday,starts_at,ends_at) values ($1,$2,'12:00','13:00')`, [E1, d]);
  }
  await su.query(`update settings set min_notice_min = 0`);

  const anon = await persona('anon');
  const admin = await persona('authenticated', adminId);
  const user = await persona('authenticated', userId);

  const slots = async (c, services, emp = null, d = day) =>
    (await c.query(`select to_char(slot_start at time zone 'Africa/Algiers','HH24:MI') t, employee_ids
                    from get_available_slots($1::uuid[], $2::date, $3::uuid)`, [services, d, emp])).rows;
  const book = (c, services, start, phone, opts = {}) => c.query(
    `select create_booking($1::uuid[], $2::timestamptz, $3, $4, $5, $6::uuid, $7::uuid, $8, $9) r`,
    [services, start, opts.name ?? 'Cliente Test', phone, opts.consent ?? true, opts.key ?? uuid(),
     opts.emp ?? null, opts.email ?? null, opts.message ?? null]).then(r => r.rows[0].r);

  console.log('\n▶ Scénarios');

  // --- Catalogue public
  await test('Le public voit uniquement les prestations et employées actives', async () => {
    const s = (await anon.query(`select name_fr from services`)).rows.map(r => r.name_fr);
    assert(!s.includes('TEST X inactif') && s.length === 3, `services visibles : ${s}`);
    const e = (await anon.query(`select display_name from employees`)).rows.map(r => r.display_name);
    assert(!e.includes('TEST E3 inactive') && e.length === 2, `employées visibles : ${e}`);
  });
  await test('Le public ne peut pas lire le lien employée ↔ compte (profile_id)', () =>
    expectError(anon.query(`select profile_id from employees`), 'permission denied'));

  // --- Scénario 8 : durées, préparation, pauses
  await test('Durée + préparation : dernier créneau 16:45 pour 60+15 min (fermeture 18:00)', async () => {
    const t = (await slots(anon, [A], E1)).map(r => r.t);
    assert(t.at(-1) === '16:45', `dernier créneau : ${t.at(-1)}`);
    assert(t[0] === '09:00', `premier créneau : ${t[0]}`);
  });
  await test('Pause 12h–13h : 11:00 refusé (finirait 12:15), 10:45 et 13:00 proposés', async () => {
    const t = (await slots(anon, [A], E1)).map(r => r.t);
    assert(!t.includes('11:00') && !t.includes('12:00') && !t.includes('12:30'), 'créneau pendant la pause proposé');
    assert(t.includes('10:45') && t.includes('13:00'), 'créneaux valides manquants');
  });
  await test('Employée inactive jamais proposée', async () => {
    const all = (await slots(anon, [A])).flatMap(r => r.employee_ids);
    assert(!all.includes(E3), 'E3 proposée');
  });

  // --- Multi-prestations
  await test('Prestations multiples : durée et prix totaux corrects (A+B = 90 min visibles, 7000 DZD)', async () => {
    const r = await book(anon, [A, B], at('09:00'), '0555 00 00 01');
    const { rows: [b] } = await su.query(`select total_duration_min, total_price_dzd, employee_id,
      to_char(occupied_until at time zone 'Africa/Algiers','HH24:MI') occ from bookings where id=$1`, [r.booking_id]);
    assert(b.total_duration_min === 90 && b.total_price_dzd === 7000, JSON.stringify(b));
    assert(b.employee_id === E1, 'seule E1 sait faire A+B');
    assert(b.occ === '10:45', `occupation jusqu'à ${b.occ} (attendu 10:45 = 90 + 15 prep)`);
  });
  await test('Combinaison impossible pour une seule employée (B+C) : aucun créneau, réservation refusée', async () => {
    assert((await slots(anon, [B, C])).length === 0, 'des créneaux sont proposés');
    await expectError(book(anon, [B, C], at('14:00'), '0555000002'), 'slot_unavailable');
  });
  await test('Prestation inactive refusée', () =>
    expectError(book(anon, [X], at('14:00'), '0555000003'), 'service_unavailable'));

  // --- Scénario 1, 2, 14 : création, visibilité admin, notification
  let b1;
  await test('1. Une cliente crée une réservation → statut pending + jeton', async () => {
    b1 = await book(anon, [C], at('10:00'), '+213 661 11 22 33', { name: 'Amina Test' });
    assert(b1.status === 'pending' && b1.cancel_token?.length === 64, JSON.stringify(b1));
  });
  await test('2. L\'administratrice voit la nouvelle réservation', async () => {
    const { rows } = await admin.query(`select status from bookings where id=$1`, [b1.booking_id]);
    assert(rows[0]?.status === 'pending', 'non visible');
  });
  await test('14. Une nouvelle réservation crée une notification admin', async () => {
    const { rows } = await admin.query(`select kind from notifications where booking_id=$1`, [b1.booking_id]);
    assert(rows.length === 1 && rows[0].kind === 'booking_created', JSON.stringify(rows));
  });
  await test('Téléphone normalisé en +213…', async () => {
    const { rows } = await su.query(`select c.phone from bookings b join customers c on c.id=b.customer_id where b.id=$1`, [b1.booking_id]);
    assert(rows[0].phone === '+213661112233', rows[0].phone);
  });
  await test('Créneau occupé par une demande pending n\'est plus proposé', async () => {
    const t = (await slots(anon, [C], E2)).map(r => r.t);
    assert(!t.includes('10:00') && !t.includes('09:30'), 'chevauchement proposé');
    assert(t.includes('10:45'), '10:45 devrait être libre');
  });

  // --- Scénario 3
  await test('3. L\'administratrice confirme la réservation', async () => {
    await admin.query(`select admin_set_booking_status($1,'confirmed')`, [b1.booking_id]);
    const { rows } = await su.query(`select status, expires_at from bookings where id=$1`, [b1.booking_id]);
    assert(rows[0].status === 'confirmed' && rows[0].expires_at === null, JSON.stringify(rows[0]));
  });

  // --- Scénarios 4, 5
  await test('4–5. Rejet d\'une réservation → le créneau est libéré', async () => {
    const r = await book(anon, [C], at('15:00'), '0770000004');
    assert(!(await slots(anon, [C], E2)).some(s => s.t === '15:00'), 'créneau encore proposé avant rejet');
    await admin.query(`select admin_set_booking_status($1,'rejected')`, [r.booking_id]);
    assert((await slots(anon, [C], E2)).some(s => s.t === '15:00'), 'créneau non libéré');
  });
  await test('Statut définitif : rejected → confirmed interdit', async () => {
    const { rows: [r] } = await su.query(`select id from bookings where status='rejected' limit 1`);
    await expectError(admin.query(`select admin_set_booking_status($1,'confirmed')`, [r.id]), 'invalid_transition');
  });

  // --- Scénario 6
  await test('6. Annulation cliente avant le délai → acceptée, notification envoyée', async () => {
    const r = await book(anon, [C], at('16:00'), '0770000005');
    await anon.query(`select cancel_booking($1,$2)`, [r.reference, r.cancel_token]);
    const { rows } = await su.query(`select status from bookings where id=$1`, [r.booking_id]);
    assert(rows[0].status === 'cancelled', rows[0].status);
    const n = await admin.query(`select 1 from notifications where booking_id=$1 and kind='booking_cancelled'`, [r.booking_id]);
    assert(n.rowCount === 1, 'pas de notification d\'annulation');
  });
  await test('6. Annulation cliente après le délai → refusée', async () => {
    const r = await book(anon, [C], at('16:00'), '0770000006');
    await su.query(`update settings set cancellation_deadline_hours = 200`);
    await expectError(anon.query(`select cancel_booking($1,$2)`, [r.reference, r.cancel_token]), 'cancellation_deadline_passed');
    await su.query(`update settings set cancellation_deadline_hours = 24`);
  });
  await test('Annulation avec un mauvais jeton → not_found (aucune fuite)', () =>
    expectError(anon.query(`select cancel_booking($1,$2)`, [b1.reference, 'x'.repeat(64)]), 'not_found'));

  // --- Scénario 7 : concurrence réelle (deux connexions, même créneau, même employée)
  await test('7. Deux clientes réservent le même créneau en même temps → une seule réussit', async () => {
    const c1 = await persona('anon'), c2 = await persona('anon');
    await c1.query('begin'); await c2.query('begin');
    const p1 = book(c1, [A], at('14:00'), '0550000007', { emp: E2 });
    await new Promise(r => setTimeout(r, 150));
    const p2 = book(c2, [A], at('14:00'), '0550000008', { emp: E2 }).then(v => ({ v }), e => ({ e }));
    await p1;                                   // c1 a inséré, c2 attend le verrou
    await new Promise(r => setTimeout(r, 150));
    await c1.query('commit');
    const r2 = await p2;
    await c2.query('rollback');
    await c1.end(); await c2.end();
    assert(r2.e && /slot_taken|slot_unavailable/.test(r2.e.message), `la 2e réservation aurait dû échouer : ${JSON.stringify(r2)}`);
    const { rows } = await su.query(`select count(*)::int n from bookings where employee_id=$1 and starts_at=$2 and status in ('pending','confirmed')`, [E2, at('14:00')]);
    assert(rows[0].n === 1, `${rows[0].n} réservations sur le même créneau`);
  });
  await test('7b. Même créneau sans préférence d\'employée → bascule sur l\'autre employée disponible', async () => {
    const r = await book(anon, [A], at('14:00'), '0550000009');
    const { rows } = await su.query(`select employee_id from bookings where id=$1`, [r.booking_id]);
    assert(rows[0].employee_id === E1, 'devrait être attribuée à E1');
  });

  // --- Scénario 20 : protection au niveau base
  await test('20. Insertion directe chevauchante bloquée par la contrainte PostgreSQL', async () => {
    const { rows: [cu] } = await su.query(`select id from customers limit 1`);
    await expectError(su.query(
      `insert into bookings (customer_id,submitted_name,employee_id,starts_at,ends_at,occupied_until,status,total_duration_min)
       values ($1,'Direct',$2,$3,$4,$4,'confirmed',30)`, [cu.id, E2, at('10:15'), at('10:45')]),
      'bookings_no_overlap');
  });

  // --- Scénarios 9, 10
  await test('9. Absence d\'une employée → ses créneaux disparaissent', async () => {
    const before = (await slots(anon, [C], E2)).length;
    await admin.query(`insert into employee_absences (employee_id,starts_at,ends_at,reason) values ($1,$2,$3,'test')`,
      [E2, at('00:00'), `${day} 23:59:00+01`]);
    const after = (await slots(anon, [C], E2)).length;
    assert(before > 0 && after === 0, `avant ${before}, après ${after}`);
  });
  await test('10. Fermeture de l\'institut → aucune réservation possible', async () => {
    await admin.query(`insert into closures (starts_at,ends_at,reason) values ($1,$2,'test')`, [at('00:00'), `${day} 23:59:00+01`]);
    assert((await slots(anon, [B])).length === 0, 'créneaux encore proposés');
    await expectError(book(anon, [B], at('17:00'), '0550000010'), 'slot_unavailable');
    await admin.query(`delete from closures where reason='test'`);
    await admin.query(`delete from employee_absences where reason='test'`);
  });
  await test('Horaires exceptionnels remplacent les horaires habituels', async () => {
    const d2 = (await su.query(`select ((now() at time zone 'Africa/Algiers')::date + 5)::text d`)).rows[0].d;
    await admin.query(`insert into special_hours (day,opens_at,closes_at) values ($1,'10:00','12:00')`, [d2]);
    try {
      const t = (await slots(anon, [B], E1, d2)).map(r => r.t);
      assert(t[0] === '10:00' && t.at(-1) === '11:30', `créneaux : ${t[0]} → ${t.at(-1)}`);
    } finally {
      await admin.query(`delete from special_hours where day=$1`, [d2]);
    }
  });

  // --- Scénario 11
  await test('11. L\'admin crée un rendez-vous → confirmé directement', async () => {
    const { rows: [r] } = await admin.query(
      `select * from admin_create_booking($1::uuid[],$2,$3,'Walk-in Test','0699999999')`, [[B], E1, at('17:00')]);
    assert(r.status === 'confirmed' && r.source === 'admin', JSON.stringify(r));
  });
  await test('Déplacement d\'un rendez-vous revérifié (refusé sur un créneau occupé)', async () => {
    const { rows: [r] } = await su.query(`select id from bookings where submitted_name='Walk-in Test'`);
    await expectError(admin.query(`select admin_reschedule_booking($1,$2)`, [r.id, at('09:00')]), 'slot_unavailable');
    await admin.query(`select admin_reschedule_booking($1,$2)`, [r.id, at('17:15')]);
  });
  await test('Modification directe des horaires (sans fonction) interdite', async () => {
    await expectError(admin.query(`update bookings set starts_at = starts_at + interval '1 hour' where id=$1`, [b1.booking_id]), 'use_reschedule_function');
  });

  // --- Scénarios 12, 13 (enregistrement en base ; l'upload de fichiers sera testé en phase 5)
  await test('12–13. Portfolio : l\'admin ajoute puis supprime une image ; le public voit seulement les publiées', async () => {
    const { rows: [p] } = await admin.query(
      `insert into portfolio_images (category,image_path,alt_fr,is_published) values ('makeup','test/a.webp','Test',true) returning id`);
    assert((await anon.query(`select 1 from portfolio_images`)).rowCount === 1, 'image publiée invisible');
    await admin.query(`delete from portfolio_images where id=$1`, [p.id]);
    assert((await anon.query(`select 1 from portfolio_images`)).rowCount === 0, 'image non supprimée');
  });

  // --- Scénarios 18, 19 : sécurité
  await test('18. Visiteur anonyme : aucun accès aux réservations, clientes, absences, fermetures', async () => {
    for (const t of ['bookings', 'customers', 'booking_services', 'employee_absences', 'closures', 'notifications', 'push_subscriptions', 'profiles'])
      await expectError(anon.query(`select * from ${t}`), 'permission denied');
  });
  await test('18. Visiteur anonyme : aucune écriture sur le catalogue', async () => {
    await expectError(anon.query(`insert into services (category_id,name_fr,duration_min,price_dzd) values ($1,'Pirate',30,1)`, [cat.id]), 'permission denied');
    await expectError(anon.query(`update settings set auto_confirm = true`), 'permission denied');
  });
  await test('18. Compte connecté NON admin : ne voit aucune donnée cliente', async () => {
    assert((await user.query(`select * from bookings`)).rowCount === 0, 'réservations visibles');
    assert((await user.query(`select * from customers`)).rowCount === 0, 'clientes visibles');
  });
  await test('18. Compte connecté NON admin : fonctions admin refusées', async () => {
    await expectError(user.query(`select admin_set_booking_status($1,'cancelled')`, [b1.booking_id]), 'forbidden');
    await expectError(user.query(`select admin_create_booking($1::uuid[],$2,$3,'X Y','0555123456')`, [[B], E1, at('09:00')]), 'forbidden');
  });
  await test('18. Un compte ne peut pas se promouvoir admin lui-même', async () => {
    const r = await user.query(`update profiles set role='admin' where id=$1`, [userId]);
    assert(r.rowCount === 0, 'auto-promotion réussie !');
    const { rows } = await su.query(`select role from profiles where id=$1`, [userId]);
    assert(rows[0].role === null, 'rôle modifié');
  });
  await test('18. Fonctions internes (schéma private) inaccessibles', () =>
    expectError(anon.query(`select private.expire_pending_bookings()`), 'permission denied'));
  await test('19. Consultation d\'une réservation : impossible sans le bon jeton', async () => {
    await expectError(anon.query(`select get_booking_by_token($1,'mauvais')`, [b1.reference]), 'not_found');
    const { rows: [r] } = await anon.query(`select get_booking_by_token($1,$2) r`, [b1.reference, b1.cancel_token]);
    assert(r.r.status === 'confirmed' && r.r.services.length === 1, JSON.stringify(r.r));
  });

  // --- Fiabilité
  await test('Double envoi (même clé) → une seule réservation', async () => {
    const key = uuid();
    const r1 = await book(anon, [B], at('11:15'), '0560000011', { key, emp: null });
    const r2 = await book(anon, [B], at('11:15'), '0560000011', { key });
    assert(r1.booking_id === r2.booking_id && r2.duplicate === true, 'doublon créé');
  });
  await test('Une fiche cliente existante n\'est pas modifiée par un visiteur', async () => {
    await book(anon, [B], at('13:00'), '0661112233', { name: 'Usurpatrice' });
    const { rows } = await su.query(`select full_name from customers where phone='+213661112233'`);
    assert(rows[0].full_name === 'Amina Test', rows[0].full_name);
  });
  await test('Validations : consentement, téléphone, nom', async () => {
    await expectError(book(anon, [B], at('13:30'), '0560000012', { consent: false }), 'consent_required');
    await expectError(book(anon, [B], at('13:30'), '12345'), 'invalid_phone');
    await expectError(book(anon, [B], at('13:30'), '0412345678'), 'invalid_phone');
    await expectError(book(anon, [B], at('13:30'), '0560000012', { name: 'A' }), 'invalid_name');
  });
  await test('Limite anti-abus : 3 réservations / téléphone / 24 h', async () => {
    const ph = '0790000013';
    for (const h of ['15:30', '16:00', '16:30']) await book(anon, [B], at(h), ph, { emp: E1 });
    await expectError(book(anon, [B], at('09:30'), ph), 'rate_limited');
  });
  await test('Demande pending échue → créneau libéré et réservable', async () => {
    const r = await book(anon, [C], at('11:00'), '0560000014', { emp: E2 });
    await su.query(`update bookings set expires_at = now() - interval '1 minute' where id=$1`, [r.booking_id]);
    assert((await slots(anon, [C], E2)).some(s => s.t === '11:00'), 'créneau non libéré');
    await book(anon, [C], at('11:00'), '0560000015', { emp: E2 });
    const { rows } = await su.query(`select status from bookings where id=$1`, [r.booking_id]);
    assert(rows[0].status === 'expired', rows[0].status);
  });
  await test('Réservation dans le passé ou hors horizon refusée', async () => {
    await expectError(book(anon, [B], `${day.slice(0, 4) - 1}${day.slice(4)} 10:00:00+01`, '0560000016'), 'slot_unavailable');
    const far = (await su.query(`select ((now() at time zone 'Africa/Algiers')::date + 90)::text d`)).rows[0].d;
    assert((await slots(anon, [B], null, far)).length === 0, 'créneaux au-delà de 60 jours');
  });
  await test('Mode confirmation automatique', async () => {
    await su.query(`update settings set auto_confirm = true`);
    const r = await book(anon, [B], at('10:45'), '0560000017', { emp: E1 });
    assert(r.status === 'confirmed', r.status);
    await su.query(`update settings set auto_confirm = false`);
  });

  // ---------------------------------------------------------------- bilan
  for (const c of [anon, admin, user, su]) await c.end();
  await db.stop();
  const ok = results.filter(r => r.ok).length;
  console.log(`\n▶ Bilan : ${ok}/${results.length} tests réussis`);
  fs.writeFileSync(path.join(here, 'last-results.json'), JSON.stringify(results, null, 2));
  process.exit(ok === results.length ? 0 : 1);
}

main().catch(async (e) => {
  console.error('\n💥', e.message);
  try { await db.stop(); } catch {}
  process.exit(2);
});
