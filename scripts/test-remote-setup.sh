#!/usr/bin/env bash
#
# Regressziós próba a deployment/remote-setup.sh-ra, Docker és célgép NÉLKÜL:
# hamis `docker` és `sudo` a PATH elején, ideiglenes FLYCOM_DIR.
#
#   1. Hibás .env (LIVEKIT_URL=ws://…) egy meglévő telepítésen: a szkript
#      megáll, a futó kiadás ($DIR/server) és a `.prev` ÉRINTETLEN, compose up
#      nem fut — és a javítás nélküli ÚJRAFUTTATÁS után is az.
#   2. Idézőjeles LIVEKIT_URL="wss://…" (a docker compose ezt elfogadja):
#      a szkript végigfut, a kód cserélődik, a `.prev` a régi kiadás.
#   3. Friss telepítés (.env nélkül): generált .env, végigfut.
#
# Ami NEM mérhető itt: valódi Docker, tűzfal, a konténerek tényleges indulása.
#
#   scripts/test-remote-setup.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SETUP="$ROOT/deployment/remote-setup.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAIL=0
pass() { echo "  OK   $1"; }
bad()  { echo "  HIBA $1"; FAIL=1; }

# --- hamis eszközök ----------------------------------------------------------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_DOCKER_LOG"
case "$*" in
  *"compose version --short"*) echo "2.0.0-fake" ;;
  *"--version"*) echo "Docker version fake" ;;
  *wget*) echo '{"status":"ok"}' ;;
  *better-sqlite3*) echo 1 ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/sudo" "$TMP/bin/docker"

# Egy "kiadás" csomagja, a megadott jelölővel a server/ mappában.
make_pkg() {
  local d="$TMP/pkg-$1"
  mkdir -p "$d/server" "$d/deployment"
  echo "$1" > "$d/server/MARKER"
  echo "services: {}" > "$d/deployment/docker-compose.yml"
  cp "$ROOT/deployment/env.production.example" "$d/deployment/"
  tar -czf "$2" -C "$d" server deployment
}

run_setup() {  # $1 = FLYCOM_DIR, $2 = csomag jelölője
  make_pkg "$2" "$1/.incoming.tgz"
  : > "$TMP/docker.log"
  PATH="$TMP/bin:$PATH" FAKE_DOCKER_LOG="$TMP/docker.log" FLYCOM_DIR="$1" \
    FLYCOM_API_DOMAIN=api.example.invalid FLYCOM_LIVEKIT_DOMAIN=lk.example.invalid \
    FLYCOM_OPEN_FIREWALL=0 bash "$SETUP" > "$TMP/out.log" 2>&1
}

# Meglévő telepítés: futó kiadás (v2) + előző (v1) a .prev-ben.
existing_install() {
  local dir="$1" lkline="$2"
  mkdir -p "$dir/server" "$dir/deployment" "$dir/.prev/server"
  echo v2 > "$dir/server/MARKER"; echo v1 > "$dir/.prev/server/MARKER"
  {
    echo "FLYCOM_API_DOMAIN=api.example.invalid"
    echo "FLYCOM_LIVEKIT_DOMAIN=lk.example.invalid"
    echo "JWT_SECRET=$(printf 'a%.0s' {1..40})"
    echo "LIVEKIT_API_KEY=flyabove"
    echo "LIVEKIT_API_SECRET=$(printf 'b%.0s' {1..40})"
    echo "$lkline"
  } > "$dir/deployment/.env"
}

echo "==> 1. ws:// a .env-ben: megáll, a futó kiadás és a .prev érintetlen"
D="$TMP/t1"; existing_install "$D" "LIVEKIT_URL=ws://lk.example.invalid"
for attempt in 1 2; do
  if run_setup "$D" v3; then bad "$attempt. futás: nem állt meg"; else pass "$attempt. futás: megállt"; fi
  grep -q "nem wss://" "$TMP/out.log" && pass "$attempt. futás: megnevezett ok" || { bad "$attempt. futás: nincs megnevezett ok"; cat "$TMP/out.log"; }
  [ "$(cat "$D/server/MARKER")" = v2 ] && pass "$attempt. futás: a futó kiadás (v2) a helyén" || bad "$attempt. futás: a futó kiadás $(cat "$D/server/MARKER" 2>/dev/null)"
  [ "$(cat "$D/.prev/server/MARKER" 2>/dev/null)" = v1 ] && pass "$attempt. futás: a .prev (v1) érintetlen" || bad "$attempt. futás: a .prev $(cat "$D/.prev/server/MARKER" 2>/dev/null)"
  grep -q "compose up" "$TMP/docker.log" && bad "$attempt. futás: compose up lefutott" || pass "$attempt. futás: compose up nem futott"
done

echo "==> 2. idézőjeles LIVEKIT_URL=\"wss://…\""
D="$TMP/t2"; existing_install "$D" 'LIVEKIT_URL="wss://lk.example.invalid"'
if run_setup "$D" v3; then pass "végigfutott"; else bad "megállt"; cat "$TMP/out.log"; fi
[ "$(cat "$D/server/MARKER" 2>/dev/null)" = v3 ] && pass "az új kiadás (v3) a helyén" || bad "a kiadás: $(cat "$D/server/MARKER" 2>/dev/null)"
[ "$(cat "$D/.prev/server/MARKER" 2>/dev/null)" = v2 ] && pass "a .prev az előző futó kiadás (v2)" || bad "a .prev: $(cat "$D/.prev/server/MARKER" 2>/dev/null)"
grep -q "compose up" "$TMP/docker.log" && pass "compose up lefutott" || bad "compose up nem futott"
grep -qx "LIVEKIT_URL=wss://lk.example.invalid" "$D/deployment/.env" && pass "a .env-ben a cím normalizálva" || bad "a .env LIVEKIT_URL sora: $(grep LIVEKIT_URL "$D/deployment/.env")"

echo "==> 3. friss telepítés"
D="$TMP/t3"; mkdir -p "$D"
if run_setup "$D" v1; then pass "végigfutott"; else bad "megállt"; cat "$TMP/out.log"; fi
[ "$(cat "$D/server/MARKER" 2>/dev/null)" = v1 ] && pass "a kiadás a helyén" || bad "nincs kiadás"
[ "$(stat -f %Lp "$D/deployment/.env" 2>/dev/null || stat -c %a "$D/deployment/.env")" = 600 ] && pass ".env 600" || bad ".env jogosultsága nem 600"
grep -q "^JWT_SECRET=.\{32,\}" "$D/deployment/.env" && pass "JWT_SECRET generálva" || bad "nincs JWT_SECRET"

[ "$FAIL" = 0 ] && echo "MINDEN RENDBEN" || { echo "BUKOTT"; exit 1; }
