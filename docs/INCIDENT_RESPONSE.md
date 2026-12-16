# Incidenskezelés és incidensnapló

Két dolgot tartalmaz: **(A)** mit csinálj, ha élő produkció alatt elromlik a
Flycom, és **(B)** egy kitölthető incidensnapló-sablont az utólagos
feldolgozáshoz.

A szabály ugyanaz, mint a projekt többi részén: a naplóba az kerül, amit
**láttál vagy mértél**, és külön sorba az, amit csak gyanítasz.

> Ez a dokumentum nem próbált ki semmit élesben: a parancsok a meglévő
> szkriptekből és a `deployment/` konfigurációból vannak összeállítva. Az első
> TestFlight pilot előtt egy szárazgyakorlaton (B.3) végig kell menni rajta.

## Nyitott döntések

- **DÖNTÉS SZÜKSÉGES:** ki az ügyeletes (név, telefonszám) egy forgatási napon,
  és ki dönt a „váltás tartalék kommunikációra" kérdésben — a rendező, a
  gyártásvezető vagy a technikus.
- **DÖNTÉS SZÜKSÉGES:** mi a tartalék kommunikáció (kézi rádió, telefon-
  konferencia), és ott van-e fizikailag minden forgatáson.
- **DÖNTÉS SZÜKSÉGES:** személyes adatot érintő incidensnél (pl. kiszivárgott
  `.env`, ellopott mentés) ki jelenti a NAIH felé 72 órán belül (GDPR 33. cikk),
  és ki értesíti az érintetteket (34. cikk).
- **DÖNTÉS SZÜKSÉGES:** hol tároljuk a kitöltött incidensnaplókat. A naplóban
  nevek és azonosítók lehetnek, tehát nem nyilvános helyen és nem gitben —
  ez a repó csak a sablont tartalmazza.

---

## A. Élő produkció alatt

### A.0 Az első két perc — a műsor a fontosabb, nem a hibakeresés

1. **Ha a hang nem megy, és a felvétel/adás fut: azonnal tartalék
   kommunikáció.** A Flycom hibakeresése csak ezután.
2. Írd fel az **időpontot** (óra:perc) és hogy **ki mit tapasztal** —
   egy mondat elég. Ez a legértékesebb adat utólag, és ez vész el először.
3. Ne indíts újra semmit, amíg nem tudod, hogy egy telefon, egy csatorna vagy
   mindenki érintett (A.1). Egy újraindítás eltünteti a nyomokat.

### A.1 Mekkora a baj? (szűkítés)

| Tünet | Valószínű kör | Első lépés |
|-------|--------------|-----------|
| egy telefon nem hall / nem beszél, a többiek igen | az az egy eszköz | A.2 |
| egy csatornán senki nem hall, a többin igen | csatorna / jogosultság | A.3 |
| senki nem tud belépni („nem csatlakozik", „szerverhiba") | API vagy TLS | A.4 |
| be lehet lépni, de **senki nem hall senkit** | médiaszerver vagy tűzfal (7882/UDP, 7881/TCP) | A.5 |
| mindenki kiesett egyszerre, aztán visszajött | hálózat / szerver-újraindulás | A.6 |

### A.2 Egy eszköz

1. A telefonon a **MONITOR** fül: kapcsolatállapot, RTT, csomagvesztés,
   eseménynapló. Képernyőkép róla — **ez a napló csak memóriában él, az app
   bezárásával elvész.**
2. Ellenőrizd: mikrofonengedély (Beállítások → Flycom), Bluetooth-fejhallgató
   útvonala, némítás, másik app foglalja-e a hangot (telefonhívás, FaceTime).
3. Hálózatváltás: Wi-Fi ki/be, vagy mobilnet. Ha mobilneten megy és a helyi
   Wi-Fi-n nem: a helyszíni hálózat tiltja az UDP-t vagy a 7881/TCP-t (A.5).
4. Csak ezután: az app bezárása és újranyitása.
5. Ha a háttér-PTT érintett: a `flycom-diag.log` az app `Documents`
   mappájában van. Xcode-dal (Devices → Download Container) **csak fejlesztői
   aláírású (Xcode-ból telepített) buildről** szedhető le. TestFlight- és
   App Store-buildről **nem**: a terjesztési aláírásból hiányzik a
   `get-task-allow`, és az Info.plist-ben nincs `UIFileSharingEnabled`, így a
   Fájlok appban sem látszik. A pilot (APP_STORE_CHECKLIST §9) telefonjain
   tehát ez a napló ma **nem szerezhető meg** — ott a MONITOR fül képernyőképe
   marad. **DÖNTÉS SZÜKSÉGES:** exportálás az appból (megosztás gomb) vagy
   `UIFileSharingEnabled`, ha a pilotban kell a napló.
   *Fizikai iPhone-on egyik út sem volt még kipróbálva.*

### A.3 Egy csatorna

1. Jogosultság: az adott felhasználónak van-e Talk/Listen joga az adott
   csatornán (szerveren `docker compose exec flycom-api node scripts/admin.js list`).
2. Ha nemrég változott a konfiguráció (admin push), a szerver kiléptetheti a
   jogát vesztett résztvevőt — ez szándékos viselkedés, nem hiba.

### A.4 Senki nem tud belépni

A Macről (a repó gyökeréből):

```sh
scripts/verify-production-stack.sh --domain api.intercom.flyabove.hu \
  --livekit wss://livekit.intercom.flyabove.hu
```

Ez megmondja: válaszol-e a `/health`, él-e a TLS-tanúsítvány (és 14 napon
belül lejár-e), a médiajelzés `wss://`-e és elérhető-e. A szerveren:

```sh
cd ~/flycom/deployment
sudo docker compose ps
sudo docker compose logs --tail 100 flycom-api
sudo docker compose logs --tail 100 caddy
```

Tipikus okok és ami látszik belőlük:

- **A szerver nem indul, megnevezett okkal** (`A szerver nem indul el, mert a
  konfiguráció hibás`): a `.env` hiányos vagy a `LIVEKIT_URL` nem `wss://`.
  A `.env` javítása után `sudo docker compose up -d`.
- **Lejárt tanúsítvány / Let's Encrypt korlát:** a Caddy naplójában látszik.
  A `caddy_data` kötetet **ne töröld** — az újrakérést a heti korlát kizárhatja.
- **`503 overloaded`:** a jelszó-ellenőrző sor megtelt (egyszerre túl sok
  bejelentkezés). Várj a `Retry-After`-ig; nem hibás jelszó.
- **`429 rate_limited`:** túl sok próbálkozás egy címről/e-mailről.

### A.5 Be lehet lépni, de nincs hang

A jelzés (`wss://`, 443) és a média (7882/UDP, tartalékként 7881/TCP) külön
úton megy. Zöld bejelentkezés mellett is lehet néma a hívás.

1. Felhős tűzfal (Oracle: VCN Security List; Hetzner: Cloud Firewall; NAS:
   router port-továbbítás): nyitva van-e a 7881/TCP és a 7882/UDP.
2. `sudo docker compose logs --tail 100 livekit` — ICE/kapcsolódási hibák.
3. A 7882/UDP kívülről **nem** ellenőrizhető megbízhatóan; két telefon
   próbahívása dönti el (az ellenőrző szkript ezt kimondja).

### A.6 Mindenki kiesett

1. `sudo docker compose ps` — újraindult-e konténer (`restart: always`).
2. `uptime` a szerveren — újraindult-e a gép.
3. A kliensek maguk is újracsatlakoznak (öt próbálkozás, növekvő
   várakozással). Ha két perc után sem jönnek vissza: A.4.

### A.7 Biztonsági incidens (nem csak „nem megy")

Ha felmerül, hogy titok vagy adat kiszivárgott (pl. a `.env` gitbe vagy
chatbe került, elveszett egy mentés, ismeretlen bejelentkezés látszik):

1. **Minden munkamenet megszüntetése** a Macről:
   `deployment/data.sh end-sessions <ssh-cél> --all`, **és** ha a titok
   szivárgott, **`JWT_SECRET` rotálása** a `.env`-ben, majd
   `sudo docker compose up -d`. Hatás: **mindenki kijelentkezik** —
   forgatás közben csak akkor, ha a kockázat nagyobb, mint a kiesés.
   **A rotálás önmagában NEM elég:** a refresh token véletlen sztring, az
   adatbázisban hash-ként él, nem a `JWT_SECRET`-tel aláírt. Aki egy ellopott
   refresh tokent tart, az az új titokkal aláírt access tokent kap (helyi
   szerveren mérve: titokcsere és újraindítás után a régi refresh token
   `200`-at adott). Az `end-sessions` visszavonja az összes refresh tokent és
   növeli a `session_version`-t.
2. **`LIVEKIT_API_SECRET` rotálása** — ugyanaz a változó kerül az API-ba és a
   médiaszerverbe, egy helyen kell átírni. Várható hatás: a médiaszerver
   újraindul, a futó hívások bontanak, a kliensek friss tokennel
   újracsatlakoznak — **ez nincs mérve**.
3. Egy felhasználó elveszett telefonja: a felhasználó egy másik eszközön
   kijelentkezik (minden munkamenetét visszavonja), vagy az üzemeltető:
   `deployment/data.sh end-sessions <ssh-cél> <email>`.
   **A puszta `users.session_version`-növelés NEM elég:** az csak az access
   tokent öli meg (legfeljebb 15 percre), a telefon refresh tokenje érvényes
   marad, és a következő refresh az új `sv`-vel ad tokent (helyi szerveren
   mérve: `scripts/test-end-sessions.sh` 0. lépése). Az `end-sessions`
   ugyanazt teszi, mint a szerver `endAllSessions()`-e. A helyi próba
   (`scripts/test-end-sessions.sh`) zöld; **éles gépen, `docker compose
   exec`-en át még nem futott.** **DÖNTÉS SZÜKSÉGES:** a szerver
   `admin.js`-ében legyen-e erre saját parancs (a szerver sávja).
4. Személyes adat érintett → 72 órás bejelentési határidő indul (lásd fent).

### A.8 Visszaállítás előző kiadásra

A `remote-setup.sh` az előző kiadást `~/flycom/.prev` alá teszi — de csak
akkor cserél, ha a `.env` minden ellenőrzése átment; egy ellenőrzésen
elhasaló (és a javítás utáni újra-) futás a futó kiadáshoz és a `.prev`-hez
nem nyúl (`scripts/test-remote-setup.sh`, hamis dockerrel mérve). Adatbázis:
`deployment/data.sh restore <cél> <mentés.db>`. **Egyik sem volt még élesben
kipróbálva** — a szárazgyakorlat része.

---

## B. Incidensnapló-sablon

Másold le, és töltsd ki **minden** produkciót érintő hibánál, akkor is, ha
magától elmúlt. A „magától elmúlt" a leggyakoribb és legkevésbé dokumentált
hibafajta.

```markdown
# Incidens — ÉÉÉÉ-HH-NN — <egy soros leírás>

## Alapadatok
- Produkció / helyszín:
- Bejelentő:
- Ügyeletes:
- Kezdete (óra:perc, helyi idő):
- Észlelés módja (ki vette észre, miből):
- Vége / helyreállás:
- Súlyosság: S1 adás/felvétel kiesett | S2 részleges (egy csatorna, néhány fő) | S3 kényelmetlenség
- Személyes adat érintett? igen / nem / nem tudni  → ha igen: A.7 és a 72 órás határidő

## Érintett kör
- Eszközök (típus, iOS-verzió, app build):
- Csatornák:
- Hálózat (helyszíni Wi-Fi / mobil, szolgáltató):
- Szerver: kiadás (git sha), gép (Oracle / Hetzner / NAS)

## Idővonal (csak megfigyelés!)
| Idő | Ki | Mit látott / mit tett |
|-----|----|-----------------------|
|     |    |                       |

## Mért adatok
- MONITOR képernyőkép (RTT, csomagvesztés, eseménynapló):
- verify-production-stack.sh kimenete:
- docker compose logs részlet (tokent, jelszót, nevet kitakarva):

## Gyanú (külön a megfigyeléstől)
- 

## Kiváltó ok (csak ha igazolva; különben "nem ismert")
- 

## Teendők
| Teendő | Felelős | Határidő | Regressziós teszt / mérés, ami igazolja |
|--------|---------|----------|------------------------------------------|
|        |         |          |                                          |

## Tanulság
- Mit tudtunk volna korábban mérni?
```

### B.1 Mi NEM kerülhet a naplóba

Hangfelvétel, access/refresh token, jelszó, `.env` tartalom, TURN/LiveKit
titok, teljes IP-cím listák (`docs/SECURITY.md`, „Naplózás"). Ha egy
napló-részletben ilyen van, kitakarva másold be.

### B.2 Megőrzés

**DÖNTÉS SZÜKSÉGES** — javaslat: a kitöltött incidensnaplók 2 évig, mert a
visszatérő hibák mintázata csak ennyi idő alatt látszik.

### B.3 Szárazgyakorlat (az első pilot előtt)

1. Állítsd le a médiaszervert (`docker compose stop livekit`) egy tesztstábnál,
   és nézd meg, mit lát a telefon és mit a `verify-production-stack.sh`.
2. Hibás `.env` (`LIVEKIT_URL=ws://…`) egy tesztgépen: a `remote-setup.sh`-nak
   indulás előtt meg kell állnia megnevezett okkal, és a `~/flycom/.prev`
   tartalma nem változhat.
3. `data.sh backup` → `data.sh restore` egy üres tesztgépre.
   Utána `data.sh end-sessions <tesztgép> <email>`: a telefon a következő
   refresh-nél (legkésőbb 15 perc) kijelentkezik.
4. Töltsd ki a B sablont a gyakorlatról. Ha valamelyik lépés nem úgy viselkedik,
   ahogy itt le van írva, ez a dokumentum a hibás — javítsd.
