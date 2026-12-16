# Flycom — adatkezelési tájékoztató (TERVEZET)

> **Állapot: tervezet, jogi felülvizsgálat NÉLKÜL.** Ez a szöveg az App Store
> „Privacy Policy URL" mezőjébe szánt tájékoztató alapja. Minden állítása a
> kódból és a konfigurációból van levezetve (forrásokat lásd a 9. pontban), nem
> feltételezésből. Ahol a kód nem dönt, ott **DÖNTÉS SZÜKSÉGES** áll — ezeket
> ember (a FlyAbove vezetése, szükség esetén jogász) zárja le, mielőtt a szöveg
> nyilvános lesz.
>
> Készült: 2026-12-17, a `feature/m1-livekit-auth` ág `5d9da60` állapotából.

## Nyitott döntések összesítve

| # | Kérdés | Hol számít |
|---|--------|-----------|
| D1 | Az adatkezelő pontos adatai (cégnév, székhely, cégjegyzékszám, kapcsolattartó e-mail), kell-e adatvédelmi tisztviselő | 1. pont |
| D2 | Jogalap: szerződés teljesítése (GDPR 6. cikk (1) b)) vagy jogos érdek (f) — a stábtagok jellemzően nem a FlyAbove ügyfelei, hanem alvállalkozók/munkavállalók | 3. pont |
| D3 | Megőrzési idők: fiók, kiürült munkamenetek, szervernapló, adatbázis-mentés | 4. pont |
| D4 | Tárhely: Oracle Cloud Free / Hetzner / saját NAS — melyik, melyik régióban, van-e adatfeldolgozói szerződés (DPA) | 5–6. pont |
| D5 | A hang nem rögzül, de a médiaszerveren visszafejthető (nincs végponttól végpontig titkosítás). Elfogadható-e így, és így kell-e kimondani | 2.2 pont |
| D6 | A készüléken futó diagnosztikai fájl (`flycom-diag.log`) maradjon-e a kiadott buildben | 2.4 pont |
| D7 | Fióktörlés: ki és hogyan teljesíti a törlési kérelmet (jelenleg nincs rá parancs) | 7. pont |
| D8 | LiveKit szervernapló tartalma (résztvevő-azonosító, IP-cím) — nincs mérve | 2.3 pont |

---

## 1. Ki az adatkezelő?

**DÖNTÉS SZÜKSÉGES (D1).** Javasolt szöveg:

> Az adatkezelő a FlyAbove [cégforma, székhely, cégjegyzékszám]. Kapcsolat
> adatvédelmi ügyekben: [e-mail-cím].

A Flycom zárt körű produkciós intercom: fiókot nem lehet az alkalmazásban
létrehozni, azt a produkció adminisztrátora hozza létre (a szerver
`scripts/admin.js setup|add-user` parancsával), vagy meghívó beváltásával
egy már meglévő fiók kap hozzáférést egy produkcióhoz.

## 2. Milyen adatokat kezelünk?

### 2.1 A szerveren tárolt adatok

A szerver adatbázisa egyetlen SQLite fájl (`server/src/db.js`). Ami benne van:

| Adat | Forrás | Mire kell |
|------|--------|-----------|
| e-mail-cím | az adminisztrátor adja meg; bejelentkezéskor a felhasználó beírja | bejelentkezés, azonosítás |
| megjelenítendő név | az adminisztrátor adja meg | a stáblistában és a beszélőjelzésben a többi stábtag látja |
| jelszó-hash (scrypt) | a jelszóból képzett, a jelszó maga nem tárolódik | bejelentkezés |
| belső felhasználói azonosító (UUID), munkamenet-verzió, létrehozás ideje | a szerver generálja | munkamenetek visszavonhatósága |
| produkció-tagság és szerep, csatornánkénti Talk/Listen jog | az adminisztrátor állítja | ki mit hallhat és hol beszélhet |
| refresh token **hash**-e, a készülék neve, lejárat, felhasználás és visszavonás ideje | bejelentkezéskor | bejelentkezve maradás, elveszett készülék kiléptetése |
| meghívók: kód, ki hozta létre, ki és mikor váltotta be, lejárat | az adminisztrátor / a beváltó | produkcióhoz csatlakozás |
| privát hívás résztvevői | a hívást indító | kétszemélyes vonal |

A **készülék neve** az iOS `UIDevice.current.name` értéke. iOS 16 óta ez
külön Apple-jogosultság nélkül általános név („iPhone"), nem a felhasználó által
adott név — ezt az Apple dokumentációja mondja, **fizikai készüléken nem
mértük**.

A belépési token (JWT) tartalmazza az e-mail-címet és a nevet; a token
az eszköz és a szerver között utazik HTTPS-en, és 15 percig érvényes
(`ACCESS_TOKEN_TTL`, alapérték 900 s).

### 2.2 Hang

- A hang **valós időben** megy át a médiaszerveren (LiveKit, saját üzemeltetésű
  szerver), és onnan a csatorna többi hallgatójához.
- **Nem rögzítjük és nem tároljuk.** A médiaszerver konfigurációjában
  (`deployment/livekit.yaml`) nincs felvétel (egress), és a kódban sincs
  rögzítés. Ha a jövőben lesz, az külön, látható állapottal és külön
  tájékoztatással jár (`docs/SECURITY.md`, „Audio").
- Az átvitel titkosított (DTLS-SRTP, a jelzés `wss://`), **de nem
  végponttól végpontig**: a médiaszerver a hangot továbbítás előtt
  visszafejti. Aki a szervert üzemelteti, technikailag hozzáférhetne az élő
  hanghoz. **DÖNTÉS SZÜKSÉGES (D5):** ezt így kell-e kimondani a
  tájékoztatóban (javaslat: igen, egy mondatban).
- A mikrofon csak Talk (beszéd) közben ad hangot; a felengedés és a bontás
  leállítja a küldést.

### 2.3 Szervernaplók

Az API szerver strukturált JSON-naplót ír a standard kimenetre
(`server/src/log.js`). A naplózó **kulcs és alak szerint is kitakarja** a
jelszót, tokent, titkot, sütit és Bearer/JWT-alakú értéket. Ami bekerül:

- bejelentkezés: felhasználói azonosító és készüléknév;
- kijelentkezés, meghívó kiadása és beváltása, privát hívás nyitása:
  felhasználói / produkció- / csatorna-azonosító;
- kezeletlen hiba: a hibaüzenet szövege.

Az API **nem naplóz IP-címet**. A bejelentkezési próbálkozások korlátozása IP-cím
és e-mail-cím párosra számol, de csak a memóriában és csak az időablak végéig
(alapból 15 perc); újraindításkor elvész (`server/src/ratelimit.js`).

A TLS-t adó Caddy konfigurációjában nincs `log` direktíva, tehát hozzáférési
naplót alapértelmezésben nem ír — ez a konfigurációból következik, **futó
példányon nem ellenőriztük**.

**Nem mért (D8):** a LiveKit médiaszerver `info` szinten naplóz; hogy ebben
szerepel-e a résztvevő azonosítója és IP-címe, nincs megnézve. Mielőtt a
tájékoztató nyilvános lesz, egy élő híváson ki kell olvasni a
`docker compose logs livekit` kimenetét.

**Megőrzés (D3):** a konténernaplók a Docker alapértelmezett `json-file`
naplójába kerülnek, és a `docker-compose.yml` nem állít be rotációt — vagyis a
napló addig él, amíg a konténert újra nem hozzák létre. Javaslat: `max-size` /
`max-file` beállítás és rögzített megőrzési idő (pl. 30 nap). A deployment
módosítása ennek a döntésnek a függvénye.

### 2.4 A készüléken tárolt adatok

| Adat | Hol | Meddig |
|------|-----|--------|
| belépési és refresh token, a bejelentkezett felhasználó azonosítója, neve, e-mail-címe | iOS Keychain, `AfterFirstUnlockThisDeviceOnly` — más készülékre mentéssel sem kerül át | kijelentkezésig |
| téma (sötét/napfény) | `UserDefaults` | az app törléséig |
| munkamenet-eseménynapló (MONITOR fül): kapcsolatállapot, hibakód, csatornanév, minőségi számok | csak memória, legfeljebb 200 bejegyzés | az app bezárásáig |
| **diagnosztikai fájl** (`flycom-diag.log`): PTT háttérvonal-események, csatornanevek, indulási sor | az app `Documents` mappája | **korlát nélkül, nem törlődik** |

**DÖNTÉS SZÜKSÉGES (D6).** A `flycom-diag.log` a háttér-PTT hibakereséséhez
került be (`FlycomDiagnostics.swift`), és Release buildben is ír. Ez eltér a
`docs/SECURITY.md` „csak a memóriában él" szabályától: a fájl mérete nincs
korlátozva, és mivel a `Documents` mappában van, az iCloud/Finder mentés része
lehet. Hangot, tokent, jelszót nem tartalmaz (a hívási helyek alapján), de
csatornaneveket igen. Javaslat az iOS-ágnak: Release-ben kikapcsolni, vagy
méretkorlát + `Library/Caches` + kizárás a mentésből. Amíg ez nincs eldöntve,
a tájékoztató a fenti sort tartalmazza.

### 2.5 Kamera, mikrofon, értesítések

- **Kamera:** csak a meghívó QR-kódjának beolvasásához; a kép a készüléken
  marad, nem tárolódik és nem kerül továbbításra.
- **Mikrofon:** csak beszédhez (lásd 2.2). Engedély nélkül is lehet hallgatni.
- **Push to Talk:** az iOS Push to Talk keretrendszere ad egy push tokent; az
  app ezt **nem küldi el** a szervernek (a kezelő függvény üres).

### 2.6 Amit nem gyűjtünk

Nincs analitika, reklám, követés (tracking), harmadik féltől származó
analitikai vagy hibajelentő SDK. A beépített LiveKit, WebRTC és protobuf
könyvtárak saját privacy manifestje egyaránt **üres** gyűjtött-adat listát
deklarál (ellenőrizve a 2.16.0 / 144.7559.11 / 1.38.1 verziókon).

## 3. Jogalap

**DÖNTÉS SZÜKSÉGES (D2).** Javaslat: a fiók- és jogosultsági adatoknál a
szerződés teljesítése vagy a FlyAbove jogos érdeke a produkció lebonyolításához
(GDPR 6. cikk (1) b) vagy f)); hozzájárulásra épülő adatkezelés nincs.

## 4. Meddig őrizzük?

**DÖNTÉS SZÜKSÉGES (D3).** A kód jelenleg **semmit nem töröl automatikusan**:

- a fiók addig él, amíg kézzel nem törlik;
- a lejárt és visszavont refresh tokenek sorai megmaradnak (nincs takarítás);
- a szervernapló rotáció nélkül nő (2.3);
- az adatbázis-mentések (`deployment/data.sh backup`) a mentést végző gépre
  kerülnek, megőrzési szabály nélkül. A mentés személyes adat; gitbe és
  felhőtárhelyre tenni tilos (a szkript ezt ki is mondja).

Javasolt minimum: fiók a produkciós együttműködés végét követő [N] hónapig;
lejárt munkamenet-sorok 30 nap után törölve; napló 30 nap; mentés 90 nap.

## 5. Kik férnek hozzá? (címzettek, adatfeldolgozók)

- a FlyAbove üzemeltetője (a szerverhez és a mentésekhez);
- a produkció többi tagja: a nevedet és jelenlétedet látják, a hangodat
  hallják azon a csatornán, ahol beszélsz;
- a tárhely-szolgáltató — **DÖNTÉS SZÜKSÉGES (D4)**: Oracle Cloud, Hetzner
  vagy saját NAS; szolgáltatónál adatfeldolgozói szerződés kell;
- Let's Encrypt: csak a domainnevet látja (tanúsítvány);
- Apple: a Push to Talk keretrendszeren keresztül a rendszer által kezelt
  adatok.

Ha a médiaszerver helyett LiveKit Cloud kerül használatba, a hang és a
résztvevő-azonosítók a LiveKit Inc. infrastruktúráján mennek át — ez új
adatfeldolgozó, a tájékoztatót módosítani kell.

## 6. Harmadik országba továbbítás

**DÖNTÉS SZÜKSÉGES (D4).** EU-n belüli régió (pl. Oracle Frankfurt/Amszterdam,
Hetzner Németország/Finnország) esetén nincs harmadik országba továbbítás.

## 7. Jogaid

Hozzáférés, helyesbítés, törlés, korlátozás, tiltakozás, adathordozhatóság
(GDPR 15–21. cikk), panasz a Nemzeti Adatvédelmi és Információszabadság
Hatóságnál (NAIH, naih.hu).

Ami ma technikailag megvan:

- **kijelentkezés minden készülékről:** a profil oldal KIJELENTKEZÉS gombja
  a szerveren (`POST /v1/auth/logout` → `endAllSessions`) a felhasználó
  összes készülékének munkamenetét visszavonja;
- **hozzáférés:** az adatok egy SQL lekérdezéssel kiolvashatók.

Ami **nincs**: fióktörlő parancs vagy végpont. **DÖNTÉS SZÜKSÉGES (D7):** ki
teljesíti a törlési kérelmet és milyen határidővel (GDPR: 1 hónap). Javaslat a
szerver-ágnak: `admin.js delete-user --email` parancs; az adatbázis
`ON DELETE CASCADE` kapcsolatai a tagságot, jogokat és munkameneteket
magukkal viszik, a meghívók beváltója `NULL`-ra áll.

Az App Store 5.1.1(v) szabálya (fióktörlés az appban) azokra az appokra
vonatkozik, amelyekben fiókot lehet létrehozni; a Flycomban nem lehet. Ezt az
App Review-nak érdemes megírni (lásd `docs/APP_STORE_CHECKLIST.md`).

## 8. Adatbiztonság röviden

HTTPS és `wss://` minden hálózati úton éles módban (a szerver `ws://` címmel
el sem indul, a telepítő és az ellenőrző szkript elutasítja); DTLS-SRTP média;
jelszó scrypt-hash-sel; refresh token csak hash-ként; tokenek a Keychainben;
bejelentkezési próbálkozások korlátozva; a szoba-jogosultságot a szerver
kényszeríti ki. Részletek: [SECURITY.md](SECURITY.md).

## 9. Források (amiből ez a szöveg készült)

- `server/src/db.js` — séma
- `server/src/log.js`, `server/src/app.js` (`log.*` hívások) — napló
- `server/src/ratelimit.js`, `server/src/config.js`, `server/src/tokens.js`
- `server/src/livekit.js` — LiveKit identitás = felhasználói azonosító, név = megjelenítendő név
- `deployment/docker-compose.yml`, `deployment/Caddyfile`, `deployment/livekit.yaml`, `deployment/data.sh`
- `FlyAboveIntercom/Services/Auth/TokenStore.swift`, `AuthService.swift`
- `FlyAboveIntercom/Services/FlycomDiagnostics.swift`, `PushToTalkService.swift`
- `FlyAboveIntercom/Domain/EventLog.swift`
- `FlyAboveIntercom/Resources/PrivacyInfo.xcprivacy`
