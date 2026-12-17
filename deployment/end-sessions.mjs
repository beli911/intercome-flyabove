// Munkamenetek VALÓDI megszüntetése — egy felhasználóé, vagy mindenkié.
//
// Miért kell külön: a refresh token véletlen sztring, az adatbázisban hash-ként
// él, NEM a JWT_SECRET-tel aláírt. Ezért
//   - a JWT_SECRET rotálása egyetlen refresh tokent sem érvénytelenít: aki egy
//     ellopott refresh tokent tart, az új titokkal aláírt access tokent kap;
//   - a users.session_version kézi növelése csak az access tokeneket öli meg
//     (legfeljebb 15 percre): a következő refresh az ÚJ sv-vel ad tokent.
// A szerver saját endAllSessions()-e (server/src/db.js) mindkettőt csinálja; ez
// a szkript ugyanazt teszi, egy tranzakcióban, admin-parancs híján.
//
// A konténerben fut, stdin-ről (a képben nincs sqlite3, és a scripts/ mappa a
// szerver sávjáé):
//   deployment/data.sh end-sessions <ssh-cél> <email | --all>
// Helyben (teszt): cd server && DATABASE_PATH=... node --input-type=module - <email|--all> < ../deployment/end-sessions.mjs
import Database from 'better-sqlite3';

const target = process.argv.slice(2).find((a) => a !== '-');
if (!target) {
  console.error('HIBA: meg kell adni egy e-mail címet vagy a --all kapcsolót');
  process.exit(2);
}

const db = new Database(process.env.DATABASE_PATH ?? '/var/lib/flycom/flycom.db');
db.pragma('busy_timeout = 5000');
const now = new Date().toISOString();

const run = db.transaction(() => {
  if (target === '--all') {
    const tokens = db.prepare('UPDATE refresh_tokens SET revoked_at = ? WHERE revoked_at IS NULL').run(now).changes;
    const users = db.prepare('UPDATE users SET session_version = session_version + 1').run().changes;
    return { users, tokens };
  }
  const user = db.prepare('SELECT id FROM users WHERE email = ?').get(target.trim().toLowerCase());
  if (!user) return undefined;
  const tokens = db.prepare('UPDATE refresh_tokens SET revoked_at = ? WHERE user_id = ? AND revoked_at IS NULL')
    .run(now, user.id).changes;
  db.prepare('UPDATE users SET session_version = session_version + 1 WHERE id = ?').run(user.id);
  return { users: 1, tokens };
});

const result = run();
if (!result) {
  console.error(`HIBA: nincs ilyen felhasználó: ${target}`);
  process.exit(1);
}
console.log(`kész: ${result.users} felhasználó munkamenetei megszüntetve, ${result.tokens} refresh token visszavonva`);
