# Biztonság és adatvédelem

## Kötelező production minimum

- HTTPS/WSS signaling és DTLS-SRTP média
- rövid életű hozzáférési token
- token tárolása iOS Keychainben — megvalósítva:
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, hogy zárolt kijelzőnél is
  működjön az újracsatlakozás, de backuppal ne kerüljön másik eszközre
- szerveroldali produkció-, csatorna-, Talk- és Listen-jogosultság
- rate limiting és brute-force védelem
- TURN TLS hitelesítéssel; statikus publikus TURN jelszó tilos
- személyes és audiotartalom minimalizálása a naplókban
- dependency és konténer sérülékenységvizsgálat

## Audio

Az app nem rögzíthet hangot hallgatólagosan. Ha a jövőben felvétel készül, ahhoz
külön, jól látható állapot, jogalap és megőrzési szabályzat szükséges. A PTT
felengedése és a bontás azonnal tiltsa le a küldött mikrofon tracket.

## Naplózás

Engedélyezett: session ID, hibakód, kapcsolatállapot, jitter/packet loss aggregátum.
Alapértelmezésben tiltott: nyers audio, access token, TURN credential, teljes név
és IP-cím hosszú távú megőrzése.

## Eseménynapló

A kliens vezet egy munkamenet-naplót (MONITOR fül). Ez szándékosan a fenti
engedélyezett körre szorítkozik: kapcsolatállapotok, hibakódok, csatornanevek,
hangútvonal és minőségi számok. Nem tartalmaz hangot, tokent, TURN
hitelesítést és IP-címet.

Korlátos (alapból 200 bejegyzés), csak a memóriában él, és a munkamenettel
együtt elvész. Lemezre írni külön megőrzési kérdés, amit még senki nem
válaszolt meg — addig nem írjuk le.

⚠️ **Eltérés (2026-12-17):** a háttér-PTT hibakereséséhez bekerült
`FlycomDiagnostics` Release buildben is a lemezre ír (`Documents/flycom-diag.log`,
méretkorlát nélkül; PTT-események és csatornanevek). Ez a fenti szabályt
megkerüli. Döntés és javítás nyitott — lásd [PRIVACY.md](PRIVACY.md) 2.4 (D6).

## Kliensoldali állapot (M1)

- `AuthService`: egyszerre egy token-frissítés; `401`-re a munkamenet törlődik,
  átmeneti szerverhibára megmarad.
- A Talk gomb kényszerű elengedése interruption, eszközleválasztás,
  újracsatlakozás és szerveroldali jogvesztés esetén.
- A csatornajogosultság a felületen csak kényelmi jelzés; a kikényszerítés a
  szerver által kiadott LiveKit tokenben történik.

## Nyitott feladatok

- threat model a választott backendhez
- ~~privacy manifest~~ — `FlyAboveIntercom/Resources/PrivacyInfo.xcprivacy`;
  az App Store privacy válaszok javaslata: [APP_STORE_CHECKLIST.md](APP_STORE_CHECKLIST.md)
- certificate pinning szükségességének értékelése
- incidenskezelési és kulcsrotációs folyamat — tervezet:
  [INCIDENT_RESPONSE.md](INCIDENT_RESPONSE.md) (szárazgyakorlat még nem volt)
- adatkezelési tájékoztató — tervezet, nyitott döntésekkel: [PRIVACY.md](PRIVACY.md)
- éles `wss://` kikényszerítése a telepítőben és az ellenőrző szkriptben is
  (nem csak a szerver indulásakor) — kész, szárazon mérve
