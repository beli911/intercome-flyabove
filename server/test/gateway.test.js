// The Companion / Stream Deck gateway. A gateway key is a long-lived secret
// that ends up in a Companion config export, so the properties worth testing
// are the ones that decide how much damage a leaked one does: which production
// it reaches, what it can do there, whether revoking it works, and whether it
// can be used as a firehose.

import test from 'node:test';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';
import { seedDemoData, PRODUCTION_ID, SECOND_PRODUCTION_ID } from '../src/seed.js';
import { reset as resetRateLimits } from '../src/ratelimit.js';
import { _resetGatewayStateForTests } from '../src/gateway.js';
import { _setParticipantSourceForTests } from '../src/livekit.js';
import { _redactForTests } from '../src/log.js';
import { config } from '../src/config.js';
import * as db from '../src/db.js';

await seedDemoData();
const server = createApp().listen(0);
const base = `http://127.0.0.1:${server.address().port}`;
test.after(() => server.close());

test.beforeEach(() => {
  resetRateLimits();
  _resetGatewayStateForTests();
  // Every test issues its own keys; without this the suite runs into the
  // per-production cap and the failure looks like a bug in the twenty-first test.
  db.db.prepare("UPDATE gateway_keys SET revoked_at = datetime('now') WHERE revoked_at IS NULL").run();
  // By default LiveKit is unreachable, as it is on this machine. Tests that
  // need an answer from it install one.
  _setParticipantSourceForTests(async () => { throw new Error('connect ECONNREFUSED'); });
});

async function call(path, { method = 'GET', token, body } = {}) {
  const response = await fetch(`${base}/${path}`, {
    method,
    headers: {
      'content-type': 'application/json',
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await response.text();
  let json;
  try { json = JSON.parse(text); } catch { json = undefined; }
  return { status: response.status, json, text, headers: response.headers };
}

const ADMIN = 'operator@flyabove.hu'; // admin in A, supervisor in B
const ADMIN_ID = '8b2b8a5c-1b7c-4e1e-9c1f-1e6c2e5c4a11';
const CAMERA = 'kamera@flyabove.hu';
const CAMERA_ID = '9c3c9b6d-2c8d-4f2f-8d20-2f7d3f6d5b22';
const KAMERA_CHANNEL = '22222222-2222-4222-8222-222222222222';
const DIRECTOR_CHANNEL = '33333333-3333-4333-8333-333333333333';

async function session(email = ADMIN) {
  const res = await call('v1/auth/login', { method: 'POST', body: { email, password: 'flyabove' } });
  assert.equal(res.status, 200);
  return res.json.accessToken;
}

async function issueKey({ production = PRODUCTION_ID, scopes, name = 'Stream Deck XL', as = ADMIN } = {}) {
  const res = await call(`v1/productions/${production}/gateway-keys`, {
    method: 'POST', token: await session(as), body: { name, ...(scopes ? { scopes } : {}) },
  });
  assert.equal(res.status, 201, res.text);
  return res.json;
}

const gw = (path) => `v1/gateway/productions/${PRODUCTION_ID}/${path}`;

// MARK: - Issuing

test('a kulcs egyszer látszik, és csak hash-ként tárolódik', async () => {
  const issued = await issueKey();
  assert.match(issued.key, /^fcg_[A-Za-z0-9_-]{43}$/);
  assert.deepEqual(issued.scopes, ['read', 'call'], 'alapból nincs config jog');
  assert.ok(issued.key.startsWith(issued.keyPrefix));

  const stored = db.db.prepare('SELECT * FROM gateway_keys WHERE id = ?').get(issued.id);
  assert.ok(!JSON.stringify(stored).includes(issued.key), 'a kulcs nem lehet a DB-ben');
  assert.equal(stored.key_hash.length, 64);

  const listed = await call(`v1/productions/${PRODUCTION_ID}/gateway-keys`, { token: await session() });
  assert.equal(listed.status, 200);
  assert.ok(listed.json.some((k) => k.id === issued.id));
  assert.ok(!listed.text.includes(issued.key), 'a lista nem adhatja vissza a kulcsot');
});

test('operátor nem adhat ki kulcsot és nem listázhat', async () => {
  const token = await session(CAMERA);
  const created = await call(`v1/productions/${PRODUCTION_ID}/gateway-keys`, {
    method: 'POST', token, body: { name: 'csempészett' },
  });
  assert.equal(created.status, 403);
  const listed = await call(`v1/productions/${PRODUCTION_ID}/gateway-keys`, { token });
  assert.equal(listed.status, 403);
});

test('egy produkcióban korlátos számú élő kulcs lehet', async () => {
  const token = await session();
  let last;
  for (let i = 0; i < 21; i += 1) {
    last = await call(`v1/productions/${PRODUCTION_ID}/gateway-keys`, {
      method: 'POST', token, body: { name: `k${i}` },
    });
  }
  assert.equal(last.status, 409);
  assert.equal(last.json.error.code, 'too_many_keys');
});

test('ismeretlen scope és hiányzó név 400', async () => {
  const token = await session();
  for (const body of [{ name: 'x', scopes: ['admin'] }, { name: 'x', scopes: [] }, { scopes: ['read'] },
    { name: 'x'.repeat(65) }]) {
    const res = await call(`v1/productions/${PRODUCTION_ID}/gateway-keys`, { method: 'POST', token, body });
    assert.equal(res.status, 400, JSON.stringify(body));
  }
});

// MARK: - Authentication

test('kulcs nélkül, hibás kulccsal és JWT-vel a gateway 401', async () => {
  assert.equal((await call(gw('state'))).status, 401);
  const wrong = await call(gw('state'), { token: `fcg_${'A'.repeat(43)}` });
  assert.equal(wrong.status, 401);
  assert.equal(wrong.json.error.code, 'invalid_key');
  // A user session is not a gateway key: the two surfaces must not blend.
  assert.equal((await call(gw('state'), { token: await session() })).status, 401);
});

test('a gateway kulcs nem használható a felhasználói API-n', async () => {
  const { key } = await issueKey();
  assert.equal((await call('v1/productions', { token: key })).status, 401);
  assert.equal((await call(`v1/productions/${PRODUCTION_ID}/channels`, { token: key })).status, 401);
});

test('sok érvénytelen kulcs után 429, de a helyes kulcs átmegy és törli az adósságot', async () => {
  const { key } = await issueKey();
  let last;
  for (let i = 0; i < 31; i += 1) last = await call(gw('state'), { token: `fcg_${'B'.repeat(43)}` });
  assert.equal(last.status, 429);
  assert.ok(Number(last.headers.get('retry-after')) > 0);

  const right = await call(gw('state'), { token: key });
  assert.equal(right.status, 200, 'egy elgépelt kulcs nem zárhatja ki a helyeset');
  const afterwards = await call(gw('state'), { token: `fcg_${'B'.repeat(43)}` });
  assert.equal(afterwards.status, 401);
});

// MARK: - Scoping

test('az A produkció kulcsa nem éri el a B produkciót', async () => {
  const keyA = (await issueKey({ scopes: ['read', 'call', 'config'] })).key;
  const keyB = (await issueKey({ production: SECOND_PRODUCTION_ID, scopes: ['read', 'call', 'config'] })).key;

  const crossRead = await call(`v1/gateway/productions/${SECOND_PRODUCTION_ID}/state`, { token: keyA });
  assert.equal(crossRead.status, 404);
  assert.equal(crossRead.json.error.code, 'production_not_found');

  const crossPush = await call(`v1/gateway/productions/${SECOND_PRODUCTION_ID}/configuration/push`, {
    method: 'POST', token: keyA,
  });
  assert.equal(crossPush.status, 404);

  // B's key, naming A's channel through B's own production: still not A's.
  const sneaky = await call(
    `v1/gateway/productions/${SECOND_PRODUCTION_ID}/channels/${KAMERA_CHANNEL}/call`,
    { method: 'POST', token: keyB },
  );
  assert.equal(sneaky.status, 404);
  const sneakyPermission = await call(
    `v1/gateway/productions/${SECOND_PRODUCTION_ID}/channels/${DIRECTOR_CHANNEL}/permissions`,
    { method: 'POST', token: keyB, body: { userId: CAMERA_ID, canTalk: true, canListen: true } },
  );
  assert.equal(sneakyPermission.status, 404);
  assert.equal(db.permissionFor(DIRECTOR_CHANNEL, CAMERA_ID).canTalk, false,
    'B kulcsa nem adhat Talkot A vonalán');

  const ownState = await call(`v1/gateway/productions/${SECOND_PRODUCTION_ID}/state`, { token: keyB });
  assert.equal(ownState.status, 200);
  assert.ok(!ownState.json.channels.some((c) => c.id === KAMERA_CHANNEL));
});

test('a scope-on kívüli művelet 403 és nem hat', async () => {
  const readOnly = (await issueKey({ scopes: ['read'] })).key;
  const callOnly = (await issueKey({ scopes: ['call'] })).key;

  assert.equal((await call(gw(`channels/${KAMERA_CHANNEL}/call`), { method: 'POST', token: readOnly })).status, 403);
  assert.equal((await call(gw('state'), { token: callOnly })).status, 403);

  const before = db.configurationVersion();
  const push = await call(gw('configuration/push'), { method: 'POST', token: callOnly });
  assert.equal(push.status, 403);
  assert.equal(db.configurationVersion(), before);

  const perm = await call(gw(`channels/${DIRECTOR_CHANNEL}/permissions`), {
    method: 'POST', token: callOnly, body: { userId: CAMERA_ID, canTalk: true, canListen: true },
  });
  assert.equal(perm.status, 403);
  assert.equal(db.permissionFor(DIRECTOR_CHANNEL, CAMERA_ID).canTalk, false);
});

test('privát hívás csatornája a gateway számára nem létezik', async () => {
  const admin = await session();
  const opened = await call(`v1/productions/${PRODUCTION_ID}/calls`, {
    method: 'POST', token: admin, body: { peerId: CAMERA_ID },
  });
  assert.ok([200, 201].includes(opened.status));
  const privateId = opened.json.id;
  const { key } = await issueKey({ scopes: ['read', 'call', 'config'] });

  const state = await call(gw('state'), { token: key });
  assert.ok(!state.json.channels.some((c) => c.id === privateId), 'privát vonal nem listázható');
  assert.equal((await call(gw(`channels/${privateId}/state`), { token: key })).status, 404);
  assert.equal((await call(gw(`channels/${privateId}/call`), { method: 'POST', token: key })).status, 404);
  const perm = await call(gw(`channels/${privateId}/permissions`), {
    method: 'POST', token: key, body: { userId: ADMIN_ID, canTalk: false, canListen: false },
  });
  assert.equal(perm.status, 404);
  assert.equal(db.permissionFor(privateId, ADMIN_ID).canTalk, true);

  await call(`v1/productions/${PRODUCTION_ID}/calls/${privateId}`, { method: 'DELETE', token: admin });
});

// MARK: - Revocation

test('a visszavont kulcs azonnal 401', async () => {
  const issued = await issueKey();
  assert.equal((await call(gw('state'), { token: issued.key })).status, 200);

  const revoked = await call(`v1/productions/${PRODUCTION_ID}/gateway-keys/${issued.id}`, {
    method: 'DELETE', token: await session(),
  });
  assert.equal(revoked.status, 204);
  const after = await call(gw('state'), { token: issued.key });
  assert.equal(after.status, 401);

  const listed = await call(`v1/productions/${PRODUCTION_ID}/gateway-keys`, { token: await session() });
  assert.ok(listed.json.find((k) => k.id === issued.id).revokedAt, 'a lista mutatja a visszavonást');
});

test('B produkció adminja nem vonhatja vissza A kulcsát a saját produkcióján át', async () => {
  const issued = await issueKey();
  const res = await call(`v1/productions/${SECOND_PRODUCTION_ID}/gateway-keys/${issued.id}`, {
    method: 'DELETE', token: await session(),
  });
  assert.equal(res.status, 404);
  assert.equal((await call(gw('state'), { token: issued.key })).status, 200);
});

test('a kiállító lefokozásával a kulcs is megszűnik', async () => {
  const { key } = await issueKey();
  assert.equal((await call(gw('state'), { token: key })).status, 200);
  db.addMember({ productionId: PRODUCTION_ID, userId: ADMIN_ID, role: 'operator' });
  try {
    assert.equal((await call(gw('state'), { token: key })).status, 401);
  } finally {
    db.addMember({ productionId: PRODUCTION_ID, userId: ADMIN_ID, role: 'admin' });
  }
  assert.equal((await call(gw('state'), { token: key })).status, 200);
});

// MARK: - Rate limiting

test('kulcsonkénti olvasási limit, a másik kulcsot nem érinti', async () => {
  const first = (await issueKey()).key;
  const second = (await issueKey({ name: 'másik' })).key;
  let last;
  for (let i = 0; i < config.gatewayRequestsPerMinute + 1; i += 1) {
    last = await call(gw('state?live=0'), { token: first });
  }
  assert.equal(last.status, 429);
  assert.equal(last.json.error.code, 'rate_limited');
  assert.ok(Number(last.headers.get('retry-after')) > 0);
  assert.equal((await call(gw('state?live=0'), { token: second })).status, 200);
});

test('a más produkcióra küldött kérés is a kulcs limitjébe számít', async () => {
  const { key } = await issueKey();
  let last;
  for (let i = 0; i < config.gatewayRequestsPerMinute + 1; i += 1) {
    last = await call(`v1/gateway/productions/${SECOND_PRODUCTION_ID}/state`, { token: key });
  }
  assert.equal(last.status, 429);
});

test('az írások külön, szűkebb limitet kapnak', async () => {
  const { key } = await issueKey();
  let last;
  for (let i = 0; i < config.gatewayWritesPerMinute + 1; i += 1) {
    last = await call(gw(`channels/${KAMERA_CHANNEL}/call`), { method: 'POST', token: key });
  }
  assert.equal(last.status, 429);
  // Reads still work: a stuck write button must not blind the feedback.
  assert.equal((await call(gw('state?live=0'), { token: key })).status, 200);
});

// MARK: - Happy paths

test('hívójel be, látszik az állapotban, majd ki', async () => {
  const { key } = await issueKey();
  const on = await call(gw(`channels/${KAMERA_CHANNEL}/call`), {
    method: 'POST', token: key, body: { durationSeconds: 30 },
  });
  assert.equal(on.status, 200, on.text);
  assert.equal(on.json.call, true);
  // No LiveKit on this machine: the server must say so, not claim delivery.
  assert.equal(on.json.broadcast, 'failed');

  const state = await call(gw('state'), { token: key });
  const kamera = state.json.channels.find((c) => c.id === KAMERA_CHANNEL);
  assert.equal(kamera.call.active, true);
  assert.equal(state.json.channels.find((c) => c.id === DIRECTOR_CHANNEL).call.active, false);

  const flat = await call(gw(`channels/${KAMERA_CHANNEL}/state`), { token: key });
  assert.equal(flat.json.call, true);

  const off = await call(gw(`channels/${KAMERA_CHANNEL}/call`), { method: 'DELETE', token: key });
  assert.equal(off.status, 200);
  assert.equal(off.json.wasActive, true);
  assert.equal((await call(gw(`channels/${KAMERA_CHANNEL}/state`), { token: key })).json.call, false);
});

test('a hívójel magától kialszik, és a hossza korlátos', async () => {
  const { key } = await issueKey();
  for (const durationSeconds of [0, 301, 1.5, 'tíz']) {
    const bad = await call(gw(`channels/${KAMERA_CHANNEL}/call`), {
      method: 'POST', token: key, body: { durationSeconds },
    });
    assert.equal(bad.status, 400, String(durationSeconds));
  }
  await call(gw(`channels/${KAMERA_CHANNEL}/call`), {
    method: 'POST', token: key, body: { durationSeconds: 1 },
  });
  assert.equal((await call(gw(`channels/${KAMERA_CHANNEL}/state`), { token: key })).json.call, true);
  await new Promise((resolve) => { setTimeout(resolve, 1100); });
  assert.equal((await call(gw(`channels/${KAMERA_CHANNEL}/state`), { token: key })).json.call, false,
    'egy elveszett „ki" nem hagyhat égve egy lámpát');
});

test('elérhetetlen LiveKit mellett a beszélő ismeretlen, nem "senki"', async () => {
  const { key } = await issueKey();
  const state = await call(gw('state'), { token: key });
  assert.equal(state.status, 200);
  assert.equal(state.json.liveKnown, false);
  for (const channel of state.json.channels) {
    assert.equal(channel.talking, null);
    assert.equal(channel.participants, null);
  }
});

test('a beszélő a LiveKit szerint: nem némított hangsáv', async () => {
  const rooms = {
    [`p_${PRODUCTION_ID}.c_${KAMERA_CHANNEL}`]: [
      { identity: CAMERA_ID, state: 2, tracks: [{ type: 0, muted: false }] },
      { identity: ADMIN_ID, state: 2, tracks: [{ type: 0, muted: true }] },
      // Somebody on their way out is not on the line.
      { identity: 'leaving', state: 3, tracks: [{ type: 0, muted: false }] },
    ],
  };
  _setParticipantSourceForTests(async (room) => {
    if (rooms[room]) return rooms[room];
    throw Object.assign(new Error('requested room does not exist'), { code: 'not_found', status: 404 });
  });
  const { key } = await issueKey();
  const state = await call(gw('state'), { token: key });
  assert.equal(state.json.liveKnown, true);
  const kamera = state.json.channels.find((c) => c.id === KAMERA_CHANNEL);
  assert.equal(kamera.participants, 2);
  assert.equal(kamera.talking, true);
  assert.deepEqual(kamera.talkers, ['Teszt Kamera']);
  const director = state.json.channels.find((c) => c.id === DIRECTOR_CHANNEL);
  assert.equal(director.talking, false, 'egy nem létező szoba ismert üres szoba');
  assert.equal(director.participants, 0);

  const flat = await call(gw(`channels/${KAMERA_CHANNEL}/state`), { token: key });
  assert.equal(flat.json.talkers, 'Teszt Kamera');
});

test('config kulcs jogot vesz el, és a verzió nő', async () => {
  const { key } = await issueKey({ scopes: ['read', 'config'] });
  const crew = await call(gw('crew'), { token: key });
  assert.ok(crew.json.some((member) => member.id === CAMERA_ID));

  const before = db.configurationVersion();
  const res = await call(gw(`channels/${KAMERA_CHANNEL}/permissions`), {
    method: 'POST', token: key, body: { userId: CAMERA_ID.toUpperCase(), canTalk: false, canListen: true },
  });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.json.canTalk, false);
  assert.ok(res.json.version > before);
  assert.equal(db.permissionFor(KAMERA_CHANNEL, CAMERA_ID).canTalk, false);

  const restored = await call(gw(`channels/${KAMERA_CHANNEL}/permissions`), {
    method: 'POST', token: key, body: { userId: CAMERA_ID, canTalk: true, canListen: true },
  });
  assert.equal(restored.status, 200);
  assert.equal(db.permissionFor(KAMERA_CHANNEL, CAMERA_ID).canTalk, true);

  const bad = await call(gw(`channels/${KAMERA_CHANNEL}/permissions`), {
    method: 'POST', token: key, body: { userId: CAMERA_ID, canTalk: 'igen', canListen: true },
  });
  assert.equal(bad.status, 400);
  const stranger = await call(gw(`channels/${KAMERA_CHANNEL}/permissions`), {
    method: 'POST', token: key,
    body: { userId: '00000000-0000-4000-8000-000000000000', canTalk: true, canListen: true },
  });
  assert.equal(stranger.status, 404);

  const pushed = await call(gw('configuration/push'), { method: 'POST', token: key });
  assert.equal(pushed.status, 200);
  assert.ok(pushed.json.version > res.json.version);
});

test('a kulcs használata frissíti a lastUsedAt mezőt', async () => {
  const issued = await issueKey();
  assert.equal(issued.lastUsedAt, null);
  await call(gw('state?live=0'), { token: issued.key });
  assert.ok(db.findGatewayKeyById(issued.id).last_used_at);
});

test('a naplózó a gateway kulcsot név nélkül is kitakarja', async () => {
  const { key } = await issueKey();
  const output = JSON.stringify(_redactForTests({ message: `elküldve: ${key}`, note: key }));
  assert.ok(!output.includes(key));
});

test('egy nem-LiveKit 404 (proxy) nem "ismert üres szoba", hanem ismeretlen', async () => {
  _setParticipantSourceForTests(async () => {
    throw Object.assign(new Error('404 page not found'), { status: 404 });
  });
  const { key } = await issueKey();
  const state = await call(gw('state'), { token: key });
  assert.equal(state.json.liveKnown, false);
  _setParticipantSourceForTests(async () => { throw new Error('connect ECONNREFUSED'); });
});
