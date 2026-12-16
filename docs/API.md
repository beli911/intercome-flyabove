# API-szerződés (M1)

A kliens és a backend közös szerződése. A `docs/ARCHITECTURE.md` a rétegeket írja
le, ez a dokumentum a drótformátumot.

Bázis-URL: az `Info.plist` `FlyAboveAPIBaseURL` kulcsa, például
`https://api.intercom.flyabove.hu/`. Ha a kulcs üres, a kliens **demó módban**
indul: nincs bejelentkezés, nincs hálózati hang.

Minden kérés és válasz `application/json`, UTF-8. Az időbélyegek RFC 3339
formátumúak, tört másodperccel is elfogadottak (`2026-09-06T08:14:03.512Z`).
Az azonosítók UUID-k, kisbetűsen.

## Hitelesítés

Rövid életű `accessToken` (Bearer) és hosszú életű `refreshToken`. A kliens az
`AuthService`-ben 60 másodperc ráhagyással frissít, és egyszerre csak egy
frissítést indít, mert a szerver a refresh tokent használatkor rotálhatja.

### `POST /v1/auth/login`

```json
{ "email": "operator@flyabove.hu", "password": "…", "deviceName": "Beli iPhone" }
```

Válasz `200`:

```json
{
  "accessToken": "…",
  "refreshToken": "…",
  "expiresIn": 900,
  "user": {
    "id": "8b2b8a5c-1b7c-4e1e-9c1f-1e6c2e5c4a11",
    "displayName": "Benner Belián",
    "email": "operator@flyabove.hu"
  }
}
```

`expiresIn` másodperc, a válasz pillanatához képest. A `deviceName` a szerver
munkamenet-listájában jelenik meg, hogy egy elveszett telefon visszavonható legyen.

### `POST /v1/auth/refresh`

```json
{ "refreshToken": "…" }
```

Válasza megegyezik a login válaszával. `401` esetén a kliens **törli** a tárolt
munkamenetet és újra bejelentkezést kér. Bármely más hibakód (például `503`)
esetén megtartja: egy átmeneti szerverhiba nem mondhatja meg a hitelesítő
adatainkról, hogy érvénytelenek.

### `POST /v1/auth/logout`

`Authorization: Bearer <accessToken>`, üres törzs, válasz `204`.
A kliens „best effort"-ként hívja: ha nem sikerül, a szerver a refresh tokent
magától járatja le.

## Produkciók és csatornák

### `GET /v1/productions`

```json
[{ "id": "…", "name": "Aréna 2026", "role": "operator" }]
```

A `role` értéke `operator`, `supervisor` vagy `admin`. Az M1 kliens az első
produkciót választja; a választó felület az M2 része.

### `GET /v1/productions/{productionId}/channels`

```json
[
  {
    "id": "…",
    "name": "Kamera",
    "detail": "Kameraoperátorok",
    "colorHex": "31C48D",
    "canTalk": true,
    "canListen": true,
    "defaultListening": true,
    "participantCount": 4,
    "role": "line",
    "duckDecibels": 12
  }
]
```

A `role` értéke `line`, `program` vagy `priority`, és a duckolási szabályt
határozza meg — a produkció így egyszer nyilatkozik a szándékáról, a kliensnek
nem a nevekből kell kitalálnia:

| role | Mit tesz | Mikor halkul le |
| --- | --- | --- |
| `priority` | beszédre lehalkítja a többit | soha |
| `program` | adáshang | ha a prioritás szól, **vagy** ha a felhasználó beszél |
| `line` | sima vonal | csak ha a prioritás szól |

A `line` szándékosan **nem** halkul le, amikor a felhasználó beszél: az épp
azokat némítaná el, akikkel beszél. A `program` viszont igen — ez az IFB.

Mindkét mező elhagyható; hiányában `line` és 12 dB az alapérték.

A `canTalk` / `canListen` a felület számára van: a tényleges kikényszerítés a
realtime tokenben történik. A `participantCount` induló érték, utána a realtime
kapcsolat frissíti.

### `GET /v1/productions/{productionId}/crew`

```json
[{ "id": "…", "displayName": "Benner Belián", "role": "admin" }]
```

A névsor, nem a jelenlét: hogy ki van ténylegesen bejelentkezve, arra csak a
realtime réteg tud válaszolni.

## Realtime (LiveKit)

**Egy csatorna = egy LiveKit szoba.** Ez teszi party-line-ná az intercomot: ha a
„Kamera" vonalon beszélek, az nem hallatszhat a „Rendező" vonalon, és SFU mellett
ezt csak külön szobákkal lehet megbízhatóan kimondani. Ára csatornánként egy peer
connection, ami néhány csatornánál elfogadható.

Szobanév-konvenció: `p_{productionId}.c_{channelId}`.

### `POST /v1/productions/{productionId}/rt-tokens`

```json
{ "channelIds": ["…", "…"] }
```

Válasz `200`:

```json
{
  "url": "wss://rt.intercom.flyabove.hu",
  "grants": [
    {
      "channelId": "…",
      "roomName": "p_….c_…",
      "token": "<LiveKit JWT>",
      "expiresAt": "2026-09-06T10:14:03Z",
      "canPublish": true,
      "canSubscribe": true
    }
  ]
}
```

A szerver **csak azokra a csatornákra** ad grantet, amelyekre a felhasználónak
joga van, és a LiveKit JWT `video` grantjében a `canPublish` / `canSubscribe`
pontosan a fenti értékekkel egyezzen. A kliens a `canPublish: false` esetén
azonnal, olvasható hibaüzenettel utasítja el a Talk gombot, de a védelem a
tokenben van.

Ajánlott token-élettartam: 1 óra. A kliens újracsatlakozáskor új tokent kér.

### TURN

A LiveKit a saját ICE-konfigurációját küldi a szobába lépéskor. Ha a produkció
külön TURN-relayt használ, azt a `LiveKitIntercomTransport`
`extraIceServers` paraméterén kell átadni. Zárt vendéghálózatokon TURN/TLS 443
kell, különben a média nem jut ki.

## Korlátozás

A `POST /v1/auth/login` **csak a sikertelen** próbálkozásokat számolja, cím és
fiók párra. Egy helyes jelszó soha nem kap `429`-et, és törli az addig
összegyűlt sikertelen próbálkozásokat.

Ez szándékos: egy olyan limit, ami a helyes jelszót is elutasítja, fióklezárás
— és aki adás közben ki tud zárni egy rendezőt a vonalról, az valódi kárt
okozott anélkül, hogy bármit kitalált volna. A találgatás ettől még korlátos:
végpontonként egy durvább, címre szóló plafon fékezi, és a jelszó-hash
önmagában is tizedmásodperces műveletenként.

A `429` válasz a szokásos hibaformátumot adja, `Retry-After` fejléccel és egy
`retryAfter` mezővel (másodperc).

## Hibaformátum

Minden nem 2xx válasz törzse:

```json
{ "error": { "code": "forbidden_channel", "message": "Nincs jogosultságod ehhez a csatornához." } }
```

| Kód | HTTP | Jelentés |
| --- | --- | --- |
| `invalid_credentials` | 401 | Hibás e-mail vagy jelszó |
| `token_expired` | 401 | Lejárt vagy visszavont token |
| `forbidden_channel` | 403 | Nincs jog a csatornához |
| `production_not_found` | 404 | Nincs ilyen produkció, vagy nem tagja a felhasználó |
| `not_found` | 404 | Ismeretlen végpont vagy erőforrás |
| `forbidden` | 403 | A szerep nem elég a művelethez |
| `invite_not_found` | 404 | Nincs ilyen meghívókód |
| `invite_expired` | 404 | A meghívó lejárt |
| `invite_used` | 404 | A meghívót már felhasználták |
| `invalid_peer` | 400 | Magával nem hívhat privát vonalat |
| `invalid_request` | 400 / 413 | Hibás vagy túl nagy kérés |
| `invalid_key` | 401 | Hiányzó, érvénytelen vagy visszavont gateway kulcs, vagy a kiállítója már nem admin |
| `too_many_keys` | 409 | A produkciónak már 20 élő gateway kulcsa van |
| `rate_limited` | 429 | Túl sok kérés |
| `overloaded` | 503 | A jelszó-ellenőrző sor megtelt. **Nem hitelesítési hiba:** a jelszó lehet helyes, és a kliens a `Retry-After` fejlécben megadott másodperc után újrapróbálhatja. Ez a válasz szándékosan **nem** számít bele a sikertelen bejelentkezések korlátjába |
| `internal_error` | 500 | Szerverhiba |

A `message` felhasználónak mutatható, magyar nyelvű szöveg. A kliens a `401`-et
külön kezeli (munkamenet-frissítés vagy újrabejelentkeztetés), minden mást a
`message` megjelenítésével.

## Meghívók

Egy meghívó egy produkciót nevez meg, lejár, és egyszer használható. Egy kód,
ami a műsor után is működik, bejárat annak, akinél megmaradt a csoportos üzenet.

A kódábécé szándékosan hiányos: nincs benne `O`, `I`, `L`, `0` és `1`. Ezeket a
kódokat talkbacken mondják be és sötétben gépelik. **A kliens és a szerver
ábécéjének karakterre egyeznie kell** — amit a szerver kiad, de a kliens
kiszűr, az begépelhetetlen kód.

A kód **6 karakter**. Négy karakter 923 ezer lehetőség, ami egy kitalálható
belépő egy élő produkció vonalaira; hat karakterrel ez 887 millió, és a
begépelése ugyanannyival tovább tart, mint amennyit egy szó kimondása.

### `POST /v1/productions/{productionId}/invites`

Csak `supervisor` vagy `admin` szerep. Válasz `201`:

```json
{
  "code": "MP9HK4",
  "url": "flyabove-intercom://invite/MP9HK4",
  "productionId": "…",
  "productionName": "Reggeli stúdió — 4. blokk",
  "expiresAt": "2026-09-07T01:04:23.489Z"
}
```

### `GET /v1/invites/{code}`

A kód megtekintése beváltás nélkül. A kód kis- és nagybetűvel is elfogadott.

### `POST /v1/invites/{code}/redeem`

Válasz `200`: `{ "production": ProductionSummary }`.

Hibakódok: `invite_not_found`, `invite_expired`, `invite_used`.

## Privát hívás

Egy privát hívás **efemer csatorna**, nem külön mechanizmus. A broadcast
intercomok is így modellezik a point-to-pointot, és így a már meglévő
konfigurációs push viszi el mindkét félhez: nincs csengetési protokoll, amit ki
kellene találni, és a lebontás útja is az, amit teszt fed.

### `POST /v1/productions/{productionId}/calls`

```json
{ "peerId": "…" }
```

Létrehoz egy `isPrivate: true` csatornát, amire pontosan a két félnek van
Talk+Listen joga. Válasz `201` az új csatorna leírójával — **vagy `200`, ha már
van vonal a két fél között**: aki olyan embert hív, akivel már beszél, arra a
vonalra akar rálépni, nem egy másodikat nyitni.

A csatorna neve **nézőpontonként más**: mindkét fél a másikét látja. Egy közösen
választott név egyik félnek sem mondana semmit.

### `DELETE /v1/productions/{productionId}/calls/{channelId}`

Csak a hívás két résztvevője zárhatja le. Válasz `204`; a konfigurációs
broadcast után a csatorna mindkét kliensről eltűnik.

## Admin által küldött konfiguráció

### `PATCH /v1/productions/{productionId}/channels/{channelId}`

Csak `supervisor` vagy `admin`. Módosítható: `name`, `detail`, `colorHex`, `role`, `duckDecibels`,
valamint `permissions` felhasználónként (`{ "<userId>": { "canTalk", "canListen" } }`).

**Privát hívás csatornájára `403 forbidden`.** Egy privát vonal nem
adminisztrálható tétel: enélkül egy admin jogot adhatna magának rá, majd
`rt-token`-t kérve belehallgathatna. A `POST /rt-tokens` ugyanezért csak a
`private_call_members` tagjainak ad grantet privát csatornára.

A szerver a változás után **minden csatorna LiveKit szobájába** adatüzenetet
küld:

```json
{ "type": "configuration", "version": 12, "productionId": "…" }
```

Az üzenet szándékosan **csak verziót** hordoz, nem magát a konfigurációt: a
REST végpont marad az egyetlen igazságforrás, és egy kliens, aki lemaradt egy
üzenetről, a következővel úgyis felzárkózik.

A kliens ezután újraolvassa a csatornákat, és **először a visszavont Talkot
hallgattatja el** — az operátor épp nyomva tarthatja a gombot, és pontosan ez
az, amiért ez a push létezik.

## Companion / Stream Deck gateway (M3)

A Bitfocus Companion „Generic HTTP" modulja gombnyomásra HTTP-kérést küld, és
egy URL-t lekérdezhet a gomb visszajelzéséhez. Bejelentkezni, tokent frissíteni
nem tud — ezért **produkciónkénti API-kulcsot** kap, nem felhasználói
munkamenetet. Egy ilyen kulcs egy Companion-exportban, egy megosztott
konfigurációban ül, vagyis **szivárogni fog**; a lenti szabályok azt döntik el,
mekkora kárt okoz, amikor ez megtörténik.

| Szabály | Miért |
| --- | --- |
| egy kulcs = **egy produkció**, és az URL-ben is meg kell nevezni | A produkció kulcsa B-re `404 production_not_found` — ugyanaz, mint az appban egy nem-tagnak |
| **scope-ok**: `read`, `call`, `config`; alapból `read` + `call` | egy gomb nem admin. Jogot elvenni csak `config` kulccsal lehet |
| **hash-elve** tárolva (SHA-256), csak létrehozáskor látszik | egy adatbázis-mentés ne legyen működő vezérlőpult-gyűjtemény |
| **visszavonható**, és a visszavont kulcs azonnal `401` | |
| a kiállító **minden kérésnél** újraellenőrizve | ha a kiállító már nem `supervisor`/`admin` a produkcióban (vagy törölték), a kulcsa is `401`. Különben egy eltávolított admin megtarthatná a produkció feletti uralmat egy előre készített kulccsal |
| **privát hívás csatornája nem létezik** a gateway számára | nem listázható, nem jelezhető, nem jogosítható: az a két emberé |
| kulcsonkénti **limit** (`ratelimit.js`) | olvasás `GATEWAY_REQUESTS_PER_MINUTE` (alap 300/perc), írás külön `GATEWAY_WRITES_PER_MINUTE` (alap 30/perc) |
| érvénytelen kulcs címenként 30 / 5 perc, utána `429` | a kulcs 256 bites, ez nem a találgatás ellen van, hanem hogy egy rosszul beállított kliens ne pörgesse ingyen a szervert. **A helyes kulcs sosem kap `429`-et** ettől, és törli az adósságot — mint a jelszónál |
| a gateway kulcs a felhasználói API-n `401`, a JWT a gateway-en `401` | a két felület ne folyjon össze |
| a naplózó a `fcg_…` alakú értéket mezőnévtől függetlenül kitakarja | |

**Hitelesítés:** `Authorization: Bearer fcg_…`. Query-paraméterben
**szándékosan nem** fogadjuk el: az URL proxy- és Companion-naplókba kerül.

### Kulcsok kezelése (felhasználói munkamenettel, `supervisor`/`admin`)

#### `POST /v1/productions/{productionId}/gateway-keys`

```json
{ "name": "Rendezői Stream Deck XL", "scopes": ["read", "call"] }
```

A `scopes` elhagyható (alap: `["read", "call"]`). Válasz `201` — a `key` mező
**csak itt** jelenik meg:

```json
{
  "id": "…", "name": "Rendezői Stream Deck XL", "keyPrefix": "fcg_AbC123",
  "scopes": ["read", "call"], "productionId": "…", "createdBy": "…",
  "createdAt": "…", "lastUsedAt": null, "revokedAt": null,
  "key": "fcg_<43 karakter>"
}
```

Produkciónként legfeljebb 20 élő kulcs; afölött `409 too_many_keys`.

#### `GET /v1/productions/{productionId}/gateway-keys`

A fenti leírók tömbje, **`key` nélkül**. A `lastUsedAt` legfeljebb percenként
frissül (egy másodpercenként pollozó gomb különben másodpercenként írna az
adatbázisba).

#### `DELETE /v1/productions/{productionId}/gateway-keys/{keyId}`

`204`. Más produkció kulcsára `404`.

### Gateway végpontok (a kulccsal)

Bázis: `/v1/gateway/productions/{productionId}/`.

| Végpont | Scope | Mit tesz |
| --- | --- | --- |
| `GET state` | `read` | a produkció tömör állapota |
| `GET channels/{channelId}/state` | `read` | egy csatorna, lapos objektumként (gomb-visszajelzéshez) |
| `GET crew` | `read` | névsor azonosítókkal — ebből tudja egy `config` gomb, kit nevez meg |
| `POST channels/{channelId}/call` | `call` | hívójel („call" lámpa) be / meghosszabbítás |
| `DELETE channels/{channelId}/call` | `call` | hívójel ki |
| `POST channels/{channelId}/permissions` | `config` | egy ember Talk/Listen joga egy csatornán |
| `POST configuration/push` | `config` | „mindenki olvassa újra" — konfigurációs push változtatás nélkül |

#### `GET state`

```json
{
  "productionId": "…",
  "productionName": "Bajnokok Ligája — Puskás",
  "configurationVersion": 14,
  "liveKnown": true,
  "channels": [
    {
      "id": "…", "name": "Kamera", "colorHex": "31C48D", "role": "line",
      "call": { "active": true, "since": "…", "expiresAt": "…" },
      "participants": 3,
      "talking": true,
      "talkers": ["Teszt Kamera"]
    }
  ],
  "generatedAt": "…"
}
```

`?live=0` kihagyja a LiveKit-lekérdezést (ilyenkor `participants`, `talking`,
`talkers` mindig `null`, `liveKnown: false`).

#### `GET channels/{channelId}/state`

```json
{
  "id": "…", "name": "Kamera", "colorHex": "31C48D",
  "call": true, "callExpiresAt": "…",
  "liveKnown": true, "participants": 3, "talking": true, "talkers": "Teszt Kamera"
}
```

#### `POST channels/{channelId}/call`

```json
{ "durationSeconds": 10 }
```

Elhagyható; 1–300 egész, alap **10 másodperc**. A lámpa ennyi idő után
**magától kialszik**: a Companion a gomb felengedésekor küldi a `DELETE`-et, és
egy Wi-Fi-kiesésben elveszett „ki" különben a műsor végéig égve hagyná.
Ismételt `POST` meghosszabbít, a `since` nem változik. Válasz:

```json
{ "channelId": "…", "call": true, "since": "…", "expiresAt": "…", "broadcast": "sent" }
```

A szerver a csatorna szobájába adatüzenetet is küld:

```json
{ "type": "call", "productionId": "…", "channelId": "…", "active": true, "expiresAt": "…" }
```

A `broadcast: "sent"` csak annyit jelent, hogy **a LiveKit átvette** — nem azt,
hogy bárki látta. ⚠️ **A jelenlegi iOS kliens ezt az üzenetet figyelmen kívül
hagyja** (`LiveKitIntercomTransport.swift`: csak `type == "configuration"`-re
reagál). A hívójel ma tehát **a gateway állapotában** létezik — egy másik Stream
Deck gombon, egy tally-kijelzőn —, a telefonon még nem; az iOS-oldali
megjelenítés külön feladat.

#### `POST channels/{channelId}/permissions`

```json
{ "userId": "…", "canTalk": false, "canListen": true }
```

**Ugyanaz a kódút, mint az admin `PATCH`-é**: a csökkentett jogot a futó
LiveKit szobában is érvényesíti (szükség esetén kiléptetéssel), majd
konfigurációs pusht küld. Válasz: `{ channelId, userId, canTalk, canListen,
version }`, és `unenforced: [userId]`, ha a szobán belüli érvényesítést nem
sikerült megerősíteni. Nem tag felhasználóra `404`. A csatorna többi mezője
(név, szín, szerep, duckolás) szándékosan **nem** érhető el gombról.

### Amit a szerver tud — és amit nem

| Mező | Honnan | Korlát |
| --- | --- | --- |
| `call` | a szerver memóriája | újraindításkor törlődik (egy lámpa alszik ki, nem döntés vész el); egypéldányos, mint a `ratelimit.js` |
| `participants` | LiveKit `listParticipants` | másodpercenként legfeljebb egyszer kérdezve csatornánként (1 s cache), 1,5 s időkorláttal |
| `talking` / `talkers` | LiveKit: **publikált, nem némított hangsáv** | Ez **„a Talk be van nyomva"**, nem „valaki éppen hangot ad ki": az iOS kliens Talk-felengedéskor némítja a mikrofonsávot (`setMicrophone(enabled: false)`), nem visszavonja; a hangaktivitást a LiveKit a klienseknek küldi, a szerver API-n nem érhető el |
| ismeretlen LiveKit | — | ha a LiveKit nem válaszol, a mező **`null`**, és `liveKnown: false` — **nem** `false`/`0`. Egy elérhetetlen médiaszerver miatt „senki nem beszél"-t mutató zöld gomb hazudik |
| nem létező szoba | LiveKit „does not exist" | ismert üres szoba: `participants: 0`, `talking: false` |

A `talkers` neveket ad, nem azonosítókat; olyan LiveKit-identitás, amely nem
tagja a produkciónak, `"?"`-ként jelenik meg.

## Szerződés-ellenőrzés

Egy szerver megfelelését nem érdemes telefonon, egyesével kiderülő hibákból
megtudni:

```bash
node scripts/check-api.mjs --base https://api.pelda.hu/ \
  --email teszt@pelda.hu --peer-email masik@pelda.hu
```

A jelszót a terminálról kéri be. Scriptből `--password-env VAR` vagy
`--password-file F`; `--password` szándékosan nincs, mert a shell előzményében
és a folyamatlistában is látszana.

Végigméri a fenti szerződést, és megnevezi, ami eltér. A `--skip-writes` a
csak olvasó ellenőrzésekre szorít; enélkül kiad egy meghívót és nyit-zár egy
privát hívást, amit maga után eltakarít.

Megkülönbözteti a **hibát** (`✗`, a szerződéstől való eltérés) és a
**megjegyzést** (`·`, ami működik, de tudni érdemes) — például hogy a LiveKit
URL `ws://` és nem `wss://`, vagy hogy a grantek élettartama szűkebb, mint amire
a kliens megújítási logikája számít.

Az ellenőrzőt a `server/` ellen validáltam: a 29 ellenőrzésen megy át, és
szándékosan bevitt eltéréseket (`expiresIn` sztringként, hiányzó `role`, lapos
hibaformátum) mind megfogja.

## Fejlesztői referencia-implementáció

A `server/` könyvtárban van a szerződés teljes implementációja: Node, SQLite,
LiveKit Cloud. Lásd [server/README.md](../server/README.md).

## Ami még nincs a szerződésben

Az alábbiak a következő mérföldkövekhez tartoznak, és a szerződés bővítését
igénylik: meghívó link/QR (M2), csatornánkénti hangerő és admin-küldte
konfiguráció (M2), program feed és IFB (M3), tally események (M3).
A gateway `type: "call"` adatüzenetének megjelenítése az iOS kliensben szintén
még hiányzik (lásd fent).
