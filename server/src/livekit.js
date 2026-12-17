import { AccessToken, RoomServiceClient } from 'livekit-server-sdk';
import { config } from './config.js';
import { log } from './log.js';

/// One channel is one LiveKit room. `docs/API.md` fixes the naming convention,
/// and both ends depend on it literally — a mismatch here is two people in two
/// rooms who each think the other is not talking.
const BROADCAST_TIMEOUT_MS = 2000;

export const roomName = (productionId, channelId) => `p_${productionId}.c_${channelId}`;

/// Rebuilt whenever the address changes, which in development it does — the
/// client caches a host, and a cached host that has moved fails as a three
/// second timeout on every push rather than as a configuration error.
let cached = { url: undefined, client: undefined };

function roomService() {
  const url = config.livekit.url;
  if (cached.url !== url) {
    cached = {
      url,
      client: new RoomServiceClient(
        url.replace(/^ws/, 'http'), config.livekit.apiKey, config.livekit.apiSecret,
      ),
    };
  }
  return cached.client;
}

/// Mints a room token whose grants are exactly the user's rights.
///
/// The client greys out a Talk button it may not use, but that is courtesy. The
/// enforcement is here: a token without `canPublish` cannot publish even from a
/// client written to ignore the UI.
export async function issueRoomToken({ user, productionId, channelId, canTalk, canListen }) {
  const room = roomName(productionId, channelId);
  const token = new AccessToken(config.livekit.apiKey, config.livekit.apiSecret, {
    identity: user.id,
    name: user.display_name,
    ttl: config.roomTokenTtlSeconds,
  });
  token.addGrant({
    roomJoin: true,
    room,
    canPublish: canTalk,
    canSubscribe: canListen,
    canPublishData: false,
  });
  return {
    channelId,
    roomName: room,
    token: await token.toJwt(),
    expiresAt: new Date(Date.now() + config.roomTokenTtlSeconds * 1000).toISOString(),
    canPublish: canTalk,
    canSubscribe: canListen,
  };
}

/// Tells every joined client that the configuration it holds is stale.
///
/// Only a version travels, not the configuration: REST stays the single source
/// of truth, and a client that missed one message converges on the next.
export async function broadcastConfiguration({ productionId, channelIds, version }) {
  const payload = new TextEncoder().encode(JSON.stringify({
    type: 'configuration', version, productionId,
  }));

  // Bounded: an unreachable LiveKit must not hold a REST request open. The push
  // is an optimisation — the client re-reads configuration on its own schedule
  // too — so a slow room is worth abandoning, not waiting for.
  const results = await Promise.allSettled(channelIds.map((channelId) => Promise.race([
    roomService().sendData(roomName(productionId, channelId), payload, 0),
    new Promise((_, reject) => setTimeout(
      () => reject(new Error('timeout')), BROADCAST_TIMEOUT_MS,
    ).unref()),
  ])));

  const failures = results.filter((r) => r.status === 'rejected').length;
  // A room nobody has joined rejects, and that is not an error worth waking
  // anyone for — but a total failure means the push is not arriving at all.
  if (failures === results.length && results.length > 0) {
    log.warn('konfigurációs push egyetlen szobába sem ért el', { productionId, version });
  }
}

/// Applies a permission change inside the running LiveKit room.
///
/// The REST change and the configuration push are not a security boundary: an
/// already-issued room token carries `canPublish` for its whole hour, so a
/// modified, frozen, or push-missing client keeps talking after the right was
/// taken away. `updateParticipant` is what actually silences it — LiveKit
/// unpublishes the live track when publish permission is withdrawn.
///
/// Returns whether the room was reached. `false` is not "nothing to do": a
/// caller that cannot confirm the change has to decide what to do about a
/// participant who may still be publishing.
export async function updateParticipantPermission({
  productionId, channelId, identity, canPublish, canSubscribe,
}) {
  const room = roomName(productionId, channelId);
  try {
    await roomService().updateParticipant(room, identity, {
      permission: { canPublish, canSubscribe, canPublishData: false },
    });
    return { applied: true };
  } catch (error) {
    // A room nobody has joined has no participant to update, and that is the
    // common case — distinguishing it from a real failure is what lets the
    // caller fail closed only when it must.
    const message = String(error?.message ?? error);
    const absent = /not found|does not exist|no such/i.test(message);
    return { applied: false, absent, message };
  }
}

/// The fail-closed path: if a participant's publish right cannot be reduced,
/// removing them is the only remaining way to stop the audio. They reconnect
/// with a fresh token, which no longer grants publish.
export async function evictParticipant({ productionId, channelId, identity }) {
  const room = roomName(productionId, channelId);
  try {
    await roomService().removeParticipant(room, identity);
    return true;
  } catch {
    return false;
  }
}

export async function listParticipants(room) {
  try {
    return await roomService().listParticipants(room);
  } catch {
    return [];
  }
}

export async function removeParticipant(room, identity) {
  await roomService().removeParticipant(room, identity);
}

export async function deleteRoom(room) {
  try {
    await roomService().deleteRoom(room);
    return true;
  } catch {
    return false;
  }
}

// MARK: - Gateway (Companion / Stream Deck)

const PRESENCE_TIMEOUT_MS = 1500;
/// LiveKit's TrackType.AUDIO. Spelled out rather than imported so this file
/// keeps depending on the SDK's client, not on its protocol package layout.
const TRACK_TYPE_AUDIO = 0;
/// ParticipantInfo.State.DISCONNECTED: on its way out, not on the line.
const PARTICIPANT_DISCONNECTED = 3;

function withTimeout(promise, ms) {
  return Promise.race([
    promise,
    new Promise((_, reject) => setTimeout(() => reject(new Error('timeout')), ms).unref()),
  ]);
}

let participantSource = (room) => roomService().listParticipants(room);

/// Replaces where room participants come from. The test suite has no LiveKit,
/// and "no LiveKit" must be testable both as a failure and as a known answer.
export function _setParticipantSourceForTests(source) {
  participantSource = source ?? ((room) => roomService().listParticipants(room));
}

/// What LiveKit says is in a room, and whether it said anything at all.
///
/// Unlike `listParticipants`, a failure is not an empty room. A Stream Deck
/// button that shows "nobody talking" because the media server was unreachable
/// is a lie told with a green light.
///
/// `talking` means: an audio track that is published and not muted. The iOS
/// client mutes its microphone track when Talk is released rather than
/// unpublishing it (`setMicrophone(enabled: false)`), so this is "Talk is
/// engaged", not "somebody is making a sound" — LiveKit's voice activity is
/// sent to the room's clients, and the server API does not expose it.
export async function roomPresence(productionId, channelId) {
  const room = roomName(productionId, channelId);
  try {
    const participants = await withTimeout(participantSource(room), PRESENCE_TIMEOUT_MS);
    const present = (participants ?? []).filter((p) => p.state !== PARTICIPANT_DISCONNECTED);
    return {
      known: true,
      participants: present.length,
      talking: present
        .filter((p) => (p.tracks ?? []).some((t) => t.type === TRACK_TYPE_AUDIO && !t.muted))
        .map((p) => p.identity),
    };
  } catch (error) {
    // A room nobody has joined is a room with nobody in it — a real answer.
    // Only LiveKit's own Twirp `not_found` code counts: a 404 page from a
    // proxy, or a LIVEKIT_URL that is not LiveKit, must stay "unknown", not
    // become a reassuring "empty room".
    if (error?.code === 'not_found') {
      return { known: true, participants: 0, talking: [] };
    }
    return { known: false };
  }
}

/// The call signal ("call light") for one channel's room.
///
/// Returns whether LiveKit accepted the message — not whether any client showed
/// it. The current iOS client only acts on `type: "configuration"`.
export async function broadcastCallSignal({ productionId, channelId, active, expiresAt }) {
  const payload = new TextEncoder().encode(JSON.stringify({
    type: 'call', productionId, channelId, active, expiresAt: expiresAt ?? null,
  }));
  try {
    await withTimeout(
      roomService().sendData(roomName(productionId, channelId), payload, 0),
      BROADCAST_TIMEOUT_MS,
    );
    return true;
  } catch {
    return false;
  }
}
