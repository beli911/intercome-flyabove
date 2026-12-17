import crypto from 'node:crypto';
import { config } from './config.js';
import { log } from './log.js';
import * as db from './db.js';
import { consume, forget, limiter } from './ratelimit.js';
import { broadcastCallSignal, roomPresence } from './livekit.js';

/// Bitfocus Companion / Stream Deck gateway (ROADMAP M3).
///
/// Companion's "Generic HTTP" module sends a request on a button press and can
/// poll a URL for feedback. It cannot log in, refresh a token or keep a
/// session, so it gets a long-lived API key instead — and a long-lived secret
/// that sits in a Companion config export is exactly the kind that leaks. The
/// key is therefore:
///
/// - scoped to ONE production, named in the URL, and checked against it;
/// - limited to what a button does (`read`, `call`, `config`), not "admin";
/// - stored hashed, shown once, revocable, and rate limited per key;
/// - dead the moment the admin who issued it stops being an admin there.
///
/// What the server cannot know, it says it does not know. See docs/API.md.

export const GATEWAY_SCOPES = Object.freeze(['read', 'call', 'config']);
const DEFAULT_SCOPES = ['read', 'call'];
const KEY_PREFIX = 'fcg_';
const MAX_ACTIVE_KEYS_PER_PRODUCTION = 20;
const MAX_KEY_NAME_LENGTH = 64;

/// A call light that nobody switches off must still go out. Companion sends the
/// "off" on button release, and a release lost to a Wi-Fi drop would otherwise
/// leave a light burning for the rest of the show.
const DEFAULT_CALL_SECONDS = 10;
const MIN_CALL_SECONDS = 1;
const MAX_CALL_SECONDS = 300;

/// One poll per button per second is normal; one LiveKit request per poll is
/// not. A second of staleness on a talk light is invisible, a rate limit from
/// the media server during a show is not.
const PRESENCE_CACHE_MS = 1000;

/// Last-used is written at most this often: a key polled every second would
/// otherwise be a database write every second, for a field read once a week.
const TOUCH_INTERVAL_MS = 60_000;

/// Failed key attempts per address. Keys carry 256 bits, so this is not about
/// guessing; it bounds what a misconfigured or hostile client can make the
/// server do for free.
const FAILED_AUTH_LIMIT = 30;
const FAILED_AUTH_WINDOW_SECONDS = 300;

// MARK: - In-memory state

/// Call signals live in memory on purpose. They are seconds long, and a server
/// restart that clears them clears a light, not a decision — persisting them
/// would only make a stale light survive the restart. Same single-instance
/// caveat as ratelimit.js.
const callSignals = new Map();
const presenceCache = new Map();
const lastTouched = new Map();

const callKey = (productionId, channelId) => `${productionId}:${channelId}`;

function activeCall(productionId, channelId, now = Date.now()) {
  const signal = callSignals.get(callKey(productionId, channelId));
  if (!signal) return undefined;
  if (signal.expiresAt <= now) {
    callSignals.delete(callKey(productionId, channelId));
    return undefined;
  }
  return signal;
}

export function _resetGatewayStateForTests() {
  callSignals.clear();
  presenceCache.clear();
  lastTouched.clear();
}

async function cachedPresence(productionId, channelId) {
  const key = callKey(productionId, channelId);
  const cached = presenceCache.get(key);
  if (cached && cached.at + PRESENCE_CACHE_MS > Date.now()) return cached.value;
  const value = await roomPresence(productionId, channelId);
  presenceCache.set(key, { at: Date.now(), value });
  return value;
}

// MARK: - Keys

function generateKey() {
  return `${KEY_PREFIX}${crypto.randomBytes(32).toString('base64url')}`;
}

function describeKey(row) {
  return {
    id: row.id,
    name: row.name,
    keyPrefix: row.key_prefix,
    scopes: row.scopes,
    productionId: row.production_id,
    createdBy: row.created_by,
    createdAt: row.created_at,
    lastUsedAt: row.last_used_at ?? null,
    revokedAt: row.revoked_at ?? null,
  };
}

function parseScopes(raw) {
  if (raw === undefined) return { scopes: DEFAULT_SCOPES };
  if (!Array.isArray(raw) || raw.length === 0
    || raw.some((scope) => !GATEWAY_SCOPES.includes(scope))) {
    return { error: `A scopes nem üres tömb legyen, elemei: ${GATEWAY_SCOPES.join(', ')}.` };
  }
  // Canonical order, no repeats: the stored value is compared, not parsed by eye.
  return { scopes: GATEWAY_SCOPES.filter((scope) => raw.includes(scope)) };
}

// MARK: - Routes

export function mountGateway(app, {
  fail, authenticate, withProduction, requireAdminRole, normalizeId,
  changePermissions, pushConfiguration, adminRoles,
}) {
  // MARK: Admin: issue, list, revoke (normal user session)

  app.post('/v1/productions/:productionId/gateway-keys',
    authenticate, withProduction, requireAdminRole, (req, res) => {
      const name = typeof req.body?.name === 'string' ? req.body.name.trim() : '';
      if (!name || name.length > MAX_KEY_NAME_LENGTH) {
        return fail(res, 400, 'invalid_request',
          `A name kötelező, legfeljebb ${MAX_KEY_NAME_LENGTH} karakter.`);
      }
      const { scopes, error } = parseScopes(req.body?.scopes);
      if (error) return fail(res, 400, 'invalid_request', error);
      if (db.activeGatewayKeyCount(req.production.id) >= MAX_ACTIVE_KEYS_PER_PRODUCTION) {
        return fail(res, 409, 'too_many_keys',
          `Egy produkcióhoz legfeljebb ${MAX_ACTIVE_KEYS_PER_PRODUCTION} élő kulcs lehet. Vonj vissza egyet.`);
      }

      const key = generateKey();
      const row = db.createGatewayKey({
        productionId: req.production.id,
        createdBy: req.user.id,
        name,
        key,
        keyPrefix: key.slice(0, KEY_PREFIX.length + 6),
        scopes,
      });
      log.info('gateway kulcs kiadva', {
        productionId: req.production.id, keyId: row.id, scopes, userId: req.user.id,
      });
      // The only time the key leaves the server. It is not stored anywhere it
      // could be shown again.
      return res.status(201).json({ ...describeKey(row), key });
    });

  app.get('/v1/productions/:productionId/gateway-keys',
    authenticate, withProduction, requireAdminRole, (req, res) => {
      res.json(db.gatewayKeysForProduction(req.production.id).map(describeKey));
    });

  app.delete('/v1/productions/:productionId/gateway-keys/:keyId',
    authenticate, withProduction, requireAdminRole, (req, res) => {
      const keyId = normalizeId(req.params.keyId);
      const row = db.findGatewayKeyById(keyId);
      if (!row || row.production_id !== req.production.id) {
        return fail(res, 404, 'not_found', 'Nincs ilyen kulcs.');
      }
      db.revokeGatewayKey(req.production.id, keyId);
      log.info('gateway kulcs visszavonva', {
        productionId: req.production.id, keyId, userId: req.user.id,
      });
      return res.status(204).end();
    });

  // MARK: Gateway authentication (the key)

  /// Resolves the key, the production it belongs to, and nothing else.
  ///
  /// A key for production A asking about production B gets the same 404 a
  /// non-member gets in the app: a key is not a way to learn which production
  /// ids exist.
  function authenticateKey(req, res, next) {
    const [scheme, key] = (req.get('authorization') ?? '').split(' ');
    const row = scheme === 'Bearer' && key?.startsWith(KEY_PREFIX)
      ? db.findActiveGatewayKey(key) : undefined;

    // The issuer is re-checked on every request. Demoting or removing an admin
    // has to take their Stream Deck with them, or the cleanest way to keep
    // control of a production after being removed from it is to have made a
    // key first.
    const issuer = row ? db.membership(row.production_id, row.created_by) : undefined;
    const valid = row && issuer && adminRoles.has(issuer.role);

    const attemptKey = `gateway-auth:${req.ip ?? 'unknown'}`;
    if (!valid) {
      const spent = consume({
        key: attemptKey, limit: FAILED_AUTH_LIMIT, windowSeconds: FAILED_AUTH_WINDOW_SECONDS,
      });
      if (!spent.allowed) {
        res.set('Retry-After', String(spent.retryAfter));
        return res.status(429).json({
          error: {
            code: 'rate_limited',
            message: `Túl sok érvénytelen kulcs. Várj ${spent.retryAfter} másodpercet.`,
          },
          retryAfter: spent.retryAfter,
        });
      }
      return fail(res, 401, 'invalid_key', 'Érvénytelen, visszavont vagy hiányzó gateway kulcs.');
    }
    // A working key clears the address's debt, as a correct password does: one
    // mistyped key in Companion must not lock out the right one.
    forget(attemptKey);

    const now = Date.now();
    if ((lastTouched.get(row.id) ?? 0) + TOUCH_INTERVAL_MS <= now) {
      lastTouched.set(row.id, now);
      db.touchGatewayKey(row.id);
    }
    req.gatewayKey = row;
    return next();
  }

  const requireScope = (scope) => (req, res, next) => {
    if (!req.gatewayKey.scopes.includes(scope)) {
      return fail(res, 403, 'forbidden', `Ehhez a kulcshoz a „${scope}" jogosultság kell.`);
    }
    return next();
  };

  const perKey = limiter({
    name: 'gateway',
    limit: config.gatewayRequestsPerMinute,
    windowSeconds: 60,
    identity: (req) => req.gatewayKey.id,
  });
  const perKeyWrites = limiter({
    name: 'gateway-write',
    limit: config.gatewayWritesPerMinute,
    windowSeconds: 60,
    identity: (req) => req.gatewayKey.id,
  });

  // After the per-key limiter, so a valid key aimed at someone else's
  // production is rate limited like any other request from that key.
  const requireOwnProduction = (req, res, next) => {
    if (normalizeId(req.params.productionId) !== req.gatewayKey.production_id) {
      return fail(res, 404, 'production_not_found', 'Nincs ilyen produkció.');
    }
    return next();
  };

  const read = [authenticateKey, perKey, requireOwnProduction, requireScope('read')];
  const write = (scope) => [authenticateKey, perKey, perKeyWrites, requireOwnProduction, requireScope(scope)];

  /// A channel the gateway may act on: in this production, and not a private
  /// call. A private line belongs to its two people; a Stream Deck in the
  /// control room has no business lighting it, re-permissioning it, or saying
  /// who is on it.
  function publicChannel(req, res) {
    const channel = db.findChannel(normalizeId(req.params.channelId));
    if (!channel || channel.production_id !== req.gatewayKey.production_id || channel.is_private) {
      fail(res, 404, 'not_found', 'Nincs ilyen csatorna.');
      return undefined;
    }
    return channel;
  }

  async function channelState(productionId, channel, { live }) {
    const call = activeCall(productionId, channel.id);
    const state = {
      id: channel.id,
      name: channel.name,
      colorHex: channel.color_hex,
      role: channel.role,
      call: call
        ? { active: true, since: new Date(call.since).toISOString(),
          expiresAt: new Date(call.expiresAt).toISOString() }
        : { active: false, since: null, expiresAt: null },
      // `null` is "unknown", and is not the same as zero.
      participants: null,
      talking: null,
      talkers: null,
    };
    if (!live) return { state, known: false };

    const presence = await cachedPresence(productionId, channel.id);
    if (!presence.known) return { state, known: false };
    state.participants = presence.participants;
    state.talking = presence.talking.length > 0;
    // Names, not ids, and only for people who are members: a LiveKit identity
    // that is not a crew member is reported as somebody, not resolved.
    state.talkers = presence.talking.map((identity) => (
      db.membership(productionId, identity)
        ? (db.findUserById(identity)?.display_name ?? '?') : '?'
    ));
    return { state, known: true };
  }

  const wantsLive = (req) => req.query.live !== '0';

  // MARK: Read

  app.get('/v1/gateway/productions/:productionId/state', ...read, async (req, res) => {
    const productionId = req.gatewayKey.production_id;
    const production = db.db.prepare('SELECT name FROM productions WHERE id = ?').get(productionId);
    const live = wantsLive(req);
    const channels = db.channelsForProduction(productionId).filter((c) => !c.is_private);
    const results = await Promise.all(
      channels.map((channel) => channelState(productionId, channel, { live })),
    );
    return res.json({
      productionId,
      productionName: production?.name ?? '—',
      configurationVersion: db.configurationVersion(),
      // True only if LiveKit answered for every channel. One unknown room makes
      // the whole picture partial, and a button cannot show "partial".
      liveKnown: live && results.every((r) => r.known),
      channels: results.map((r) => r.state),
      generatedAt: new Date().toISOString(),
    });
  });

  /// One channel, flattened: Companion's feedback parsing is easiest on a
  /// shallow object of strings, numbers and booleans.
  app.get('/v1/gateway/productions/:productionId/channels/:channelId/state',
    ...read, async (req, res) => {
      const channel = publicChannel(req, res);
      if (!channel) return undefined;
      const { state, known } = await channelState(
        req.gatewayKey.production_id, channel, { live: wantsLive(req) },
      );
      return res.json({
        id: state.id,
        name: state.name,
        colorHex: state.colorHex,
        call: state.call.active,
        callExpiresAt: state.call.expiresAt,
        liveKnown: known,
        participants: state.participants,
        talking: state.talking,
        talkers: state.talkers ? state.talkers.join(', ') : null,
      });
    });

  /// The roster, with ids — what a `config` button needs to name a person.
  app.get('/v1/gateway/productions/:productionId/crew', ...read, (req, res) => {
    res.json(db.crewForProduction(req.gatewayKey.production_id));
  });

  // MARK: Call signal

  app.post('/v1/gateway/productions/:productionId/channels/:channelId/call',
    ...write('call'), async (req, res) => {
      const channel = publicChannel(req, res);
      if (!channel) return undefined;

      let seconds = DEFAULT_CALL_SECONDS;
      if (req.body?.durationSeconds !== undefined) {
        seconds = Number(req.body.durationSeconds);
        if (!Number.isInteger(seconds) || seconds < MIN_CALL_SECONDS || seconds > MAX_CALL_SECONDS) {
          return fail(res, 400, 'invalid_request',
            `A durationSeconds egész szám legyen ${MIN_CALL_SECONDS} és ${MAX_CALL_SECONDS} között.`);
        }
      }

      const productionId = req.gatewayKey.production_id;
      const now = Date.now();
      // Pressing again extends the light; it does not restart "since".
      const since = activeCall(productionId, channel.id, now)?.since ?? now;
      const signal = { since, expiresAt: now + seconds * 1000, keyId: req.gatewayKey.id };
      callSignals.set(callKey(productionId, channel.id), signal);

      const broadcast = await broadcastCallSignal({
        productionId, channelId: channel.id, active: true,
        expiresAt: new Date(signal.expiresAt).toISOString(),
      });
      log.info('hívójel be', { productionId, channelId: channel.id, keyId: req.gatewayKey.id });
      return res.json({
        channelId: channel.id,
        call: true,
        since: new Date(signal.since).toISOString(),
        expiresAt: new Date(signal.expiresAt).toISOString(),
        // Whether LiveKit took the message — not whether anyone saw it.
        broadcast: broadcast ? 'sent' : 'failed',
      });
    });

  app.delete('/v1/gateway/productions/:productionId/channels/:channelId/call',
    ...write('call'), async (req, res) => {
      const channel = publicChannel(req, res);
      if (!channel) return undefined;
      const productionId = req.gatewayKey.production_id;
      const wasActive = Boolean(activeCall(productionId, channel.id));
      callSignals.delete(callKey(productionId, channel.id));
      const broadcast = await broadcastCallSignal({
        productionId, channelId: channel.id, active: false,
      });
      return res.json({
        channelId: channel.id, call: false, wasActive, broadcast: broadcast ? 'sent' : 'failed',
      });
    });

  // MARK: Configuration

  /// One person's rights on one channel — the shape of a button ("take Talk
  /// away from Camera 2 on the director line"). The same code path as the
  /// app's PATCH, enforcement inside the room included.
  app.post('/v1/gateway/productions/:productionId/channels/:channelId/permissions',
    ...write('config'), async (req, res) => {
      const channel = publicChannel(req, res);
      if (!channel) return undefined;
      const productionId = req.gatewayKey.production_id;
      const userId = normalizeId(req.body?.userId);
      if (typeof req.body?.canTalk !== 'boolean' || typeof req.body?.canListen !== 'boolean') {
        return fail(res, 400, 'invalid_request', 'A canTalk és a canListen kötelező logikai érték.');
      }
      if (!db.membership(productionId, userId)) {
        return fail(res, 404, 'not_found', 'Nincs ilyen felhasználó a produkcióban.');
      }

      const applied = await changePermissions(productionId, channel.id, {
        [userId]: { canTalk: req.body.canTalk, canListen: req.body.canListen },
      });
      const version = await pushConfiguration(productionId);
      log.info('jogosultság gateway-ből', {
        productionId, channelId: channel.id, userId, keyId: req.gatewayKey.id,
      });
      const unenforced = applied.filter((result) => !result.enforced).map((r) => r.userId);
      return res.json({
        channelId: channel.id,
        userId,
        ...db.permissionFor(channel.id, userId),
        version,
        ...(unenforced.length > 0 ? { unenforced } : {}),
      });
    });

  /// Tells every client to re-read its configuration now. Changes nothing by
  /// itself: it is the "everybody refresh" button.
  app.post('/v1/gateway/productions/:productionId/configuration/push',
    ...write('config'), async (req, res) => {
      const version = await pushConfiguration(req.gatewayKey.production_id);
      return res.json({ version });
    });
}
