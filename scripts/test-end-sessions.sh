#!/usr/bin/env bash
#
# Regressziós próba: deployment/end-sessions.mjs TÉNYLEGESEN megszünteti-e a
# munkameneteket (INCIDENT_RESPONSE A.7).
#
# Helyi demo szervert indít ideiglenes SQLite fájllal (Docker nélkül), és mér:
#   0. kontroll: a puszta users.session_version-növelés után a refresh token
#      MÉG MŰKÖDIK — ezért nem elég a régi runbook-tanács;
#   1. end-sessions <email> után a refresh 401, a régi access token 401;
#   2. end-sessions --all után ugyanez egy másik felhasználóra;
#   3. ismeretlen e-mail → kilépési kód 1.
#
#   scripts/test-end-sessions.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SERVER="$ROOT/server"
MJS="$ROOT/deployment/end-sessions.mjs"
[ -d "$SERVER/node_modules" ] || { echo "HIBA: előbb: (cd server && npm ci)" >&2; exit 1; }

TMP="$(mktemp -d)"
DB="$TMP/flycom.db"
PORT="${PORT:-18$((RANDOM % 900 + 100))}"
BASE="http://127.0.0.1:$PORT"
PID=""
cleanup() {
  local rc=$?
  if [ -n "$PID" ]; then kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; fi
  rm -rf "$TMP"
  exit "$rc"
}
trap cleanup EXIT

# Közvetlenül a node a háttérfolyamat (nem egy alhéj), hogy a kill őt érje.
SEED_DEMO=1 DATABASE_PATH="$DB" PORT="$PORT" HOST=127.0.0.1 \
  node "$SERVER/src/index.js" >"$TMP/server.log" 2>&1 &
PID=$!
for _ in $(seq 1 50); do curl -fs "$BASE/health" >/dev/null 2>&1 && break; sleep 0.2; done
curl -fs "$BASE/health" >/dev/null || { cat "$TMP/server.log"; echo "HIBA: a szerver nem indult" >&2; exit 1; }

FAIL=0
pass() { echo "  OK   $1"; }
bad()  { echo "  HIBA $1"; FAIL=1; }

login() {
  curl -s -X POST "$BASE/v1/auth/login" -H 'content-type: application/json' \
    -d "{\"email\":\"$1\",\"password\":\"flyabove\",\"deviceName\":\"teszt\"}"
}
field() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s)[process.argv[1]]??""))' "$1"; }
refresh_code() {
  curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/v1/auth/refresh" \
    -H 'content-type: application/json' -d "{\"refreshToken\":\"$1\"}"
}
access_code() {
  curl -s -o /dev/null -w '%{http_code}' "$BASE/v1/productions" -H "authorization: Bearer $1"
}
end_sessions() { (cd "$SERVER" && DATABASE_PATH="$DB" node --input-type=module - "$1" < "$MJS"); }

echo "==> 0. kontroll: csak session_version-növelés (a régi tanács)"
R=$(login operator@flyabove.hu); RT=$(echo "$R" | field refreshToken)
(cd "$SERVER" && DATABASE_PATH="$DB" node -e "
const db=require('better-sqlite3')(process.env.DATABASE_PATH);
db.prepare(\"UPDATE users SET session_version=session_version+1 WHERE email='operator@flyabove.hu'\").run();")
C=$(refresh_code "$RT")
[ "$C" = 200 ] && pass "a refresh sv-növelés után is 200 — a puszta sv-növelés NEM elég (várt)" \
               || bad "kontroll: a refresh $C, nem 200 — a hiba nem reprodukálható, a próba hamis"

echo "==> 1. end-sessions <email>"
R=$(login operator@flyabove.hu); RT=$(echo "$R" | field refreshToken); AT=$(echo "$R" | field accessToken)
[ "$(access_code "$AT")" = 200 ] && pass "előtte az access token él" || bad "előtte az access token nem él"
end_sessions operator@flyabove.hu
C=$(refresh_code "$RT"); [ "$C" = 401 ] && pass "refresh utána 401" || bad "refresh utána $C (401 kellett)"
C=$(access_code "$AT");  [ "$C" = 401 ] && pass "régi access token utána 401" || bad "régi access token utána $C"
R=$(login operator@flyabove.hu); AT=$(echo "$R" | field accessToken)
[ "$(access_code "$AT")" = 200 ] && pass "új bejelentkezés működik" || bad "új bejelentkezés nem működik"

echo "==> 2. end-sessions --all"
R=$(login kamera@flyabove.hu); RT=$(echo "$R" | field refreshToken); AT=$(echo "$R" | field accessToken)
end_sessions --all
C=$(refresh_code "$RT"); [ "$C" = 401 ] && pass "refresh utána 401" || bad "refresh utána $C (401 kellett)"
C=$(access_code "$AT");  [ "$C" = 401 ] && pass "régi access token utána 401" || bad "régi access token utána $C"

echo "==> 3. ismeretlen e-mail"
set +e; end_sessions nincs@ilyen.hu 2>/dev/null; C=$?; set -e
[ "$C" = 1 ] && pass "kilépési kód 1" || bad "kilépési kód $C (1 kellett)"

[ "$FAIL" = 0 ] && echo "MINDEN RENDBEN" || { echo "BUKOTT"; exit 1; }
