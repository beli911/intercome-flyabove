# App Store / TestFlight kiadás — hátralévő lépések

Állapot: 2026-12-17, `feature/m1-livekit-auth` `5d9da60` + a `flycom/kiadas-privacy`
ág. Minden pont mellett ott van, hogy **kész és mérve**, **kész, nem mérve**,
vagy **teendő**. Ami emberi vagy jogi döntést kér: **DÖNTÉS SZÜKSÉGES**.

Kiinduló tények a projektből (build-beállítások, `Info.plist`):

- bundle: `hu.flyabove.intercom`, csapat `YYL54D6PPM`, verzió `0.1.0 (1)`,
  iOS 17.0+, csak iPhone (`TARGETED_DEVICE_FAMILY = 1`), csak álló tájolás;
- háttérmódok: `audio`, `push-to-talk`; entitlementek: `push-to-talk`,
  `aps-environment` (Release-ben `production`);
- engedélyek: mikrofon, kamera (QR), helyi hálózat;
- fejlesztési nyelv: magyar (`CFBundleDevelopmentRegion = hu`), más
  lokalizáció nincs.

## 1. Privacy manifest — kész, mérve

- `FlyAboveIntercom/Resources/PrivacyInfo.xcprivacy` a target erőforrásai
  között; a szimulátoros build után az `.app` gyökerében ott van (mérve,
  `xcodebuild build`, lásd a commitot).
- Deklarált required-reason API: `UserDefaults` → `CA92.1` (a téma mentése,
  `IntercomViewModel`). Fájl-időbélyeg, rendszerindítási idő, szabad
  lemezterület, aktív billentyűzet: az app saját kódjában **nincs** (grep).
- A függőségek saját manifestet hoznak, és mind bekerül a buildbe (mérve az
  `.app` tartalmán):

  | Függőség | Verzió | Required-reason API | Gyűjtött adat |
  |----------|--------|---------------------|---------------|
  | LiveKit `client-sdk-swift` | 2.16.0 | rendszerindítási idő (`35F9.1`, `8FFB.1`) | nincs |
  | `LiveKitWebRTC.framework` | 144.7559.11 | rendszerindítási idő, fájl-időbélyeg (`C617.1`) | nincs |
  | `RustLiveKitUniFFI.framework` | 0.0.6 | fájl-időbélyeg (`C617.1`) | nincs |
  | `swift-protobuf` | 1.38.1 | nincs | nincs |

- **Teendő:** archiválás után Xcode Organizer → *Generate Privacy Report*, és
  az eredményt összevetni ezzel a táblával. Archív buildet ebben a körben
  nem készítettünk (nincs aláírás a környezetben).

## 2. App Privacy címkék (App Store Connect) — teendő

A manifesttel **egyezően** kell kitölteni. Javaslat:

| Kategória | Adattípus | Gyűjtjük? | Fiókhoz kötve | Követés | Cél |
|-----------|-----------|-----------|---------------|---------|-----|
| Contact Info | Email Address | igen | igen | nem | App Functionality |
| Contact Info | Name | igen | igen | nem | App Functionality |
| Identifiers | User ID | igen | igen | nem | App Functionality |
| User Content | Audio Data | **nem** (lásd lent) | — | — | — |
| Diagnostics | bármi | nem | — | — | — |
| Identifiers | Device ID | nem | — | — | — |

- **Hang — DÖNTÉS SZÜKSÉGES.** Az Apple definíciója szerint az nem „gyűjtés",
  amit csak valós időben, a kérés kiszolgálásához dolgozunk fel, és nem őrzünk
  meg. A Flycom hangja ilyen (nincs rögzítés, lásd `docs/PRIVACY.md` 2.2). Ha a
  jogi álláspont óvatosabb, az *Audio Data / App Functionality / linked*
  felvétele mellett a manifestbe is fel kell venni — a kettő **csak együtt**
  változhat.
- **Név — DÖNTÉS SZÜKSÉGES.** A nevet az adminisztrátor viszi fel, nem az app;
  de a szerver tárolja és az app mutatja. Óvatosságból deklarálva.
- **Készüléknév:** a bejelentkezés elküldi (`UIDevice.current.name`), a szerver
  a munkamenet mellé tárolja. iOS 16+ jogosultság nélkül ez általános név
  („iPhone"), ezért nem deklaráltuk. **Fizikai iPhone-on nem mértük**, mit
  küld ténylegesen.
- Privacy Policy URL: a `docs/PRIVACY.md` véglegesített változata,
  **nyilvános HTTPS-címen**. **DÖNTÉS SZÜKSÉGES:** hol (pl.
  `https://flyabove.hu/flycom/adatvedelem`).

## 3. Háttérmódok indoklása (App Review Notes) — teendő

Az Apple a háttérmódokat külön vizsgálja; az indoklást a *Review Notes* mezőbe
kell írni, angolul. Javasolt szöveg:

> **audio** — Flycom is a production intercom. Crew members keep the phone in a
> pocket with the screen locked during a shoot and must keep hearing the
> director's and other departments' channels. Audio is live, two-way voice over
> WebRTC; nothing is recorded.
>
> **push-to-talk** — We use Apple's Push to Talk framework (PTChannelManager)
> so that a crew member can talk on their selected line from the lock screen
> and the system PTT UI, without unlocking the phone. The app does not use
> remote push for anything else.

- **Kész:** a `push-to-talk` entitlement és háttérmód be van kötve (commit
  `b0583c9`, `2d853da`).
- **Nem mérve:** a háttér-PTT viselkedése fizikai iPhone-on, lezárt
  képernyővel, a teljes láncon (`HIBAKERESES…` 4.6: „fizikai iPhone-on ebben a
  körben sem futott semmi"). App Review előtt ezt mérni kell, mert a reviewer
  is ezt fogja kipróbálni.
- **Kockázat:** a PTT-keretrendszer push tokenjét az app nem küldi el a
  szervernek, így a szerver nem tud távolról „beszél valaki" értesítést küldni.
  Az App Review rákérdezhet, miért kell a `push-to-talk` mód, ha nincs
  bejövő PTT-push. A fenti indoklás a lezárt képernyős adásra épít; **DÖNTÉS
  SZÜKSÉGES**, hogy ez elég-e, vagy az első kiadásból kimaradjon a mód.

## 4. Export compliance (titkosítás) — DÖNTÉS SZÜKSÉGES

Tények:

- HTTPS az Apple saját hálózati rétegén (`URLSession`) — ez önmagában
  mentesülne.
- A beágyazott **`LiveKitWebRTC.framework` saját titkosítást** hoz
  (DTLS-SRTP, BoringSSL) — ez *nem* az operációs rendszer titkosítása, tehát az
  App Store Connect kérdésére („uses encryption … in addition to Apple's OS")
  a válasz **igen**.
- Szabványos algoritmusok, tömegpiaci jelleg (US EAR 5A992/5D992,
  „mass market"), saját kriptográfia nincs.

Teendők:

1. **DÖNTÉS SZÜKSÉGES (jogi):** az EAR tömegpiaci mentesség (740.17(b)(1))
   alkalmazható-e, és kell-e éves önbesorolási jelentés. Az Apple ezt nem dönti
   el helyettünk.
2. **DÖNTÉS SZÜKSÉGES:** Franciaországban terjesztjük-e — ha igen, az ANSSI
   felé bejelentés kellhet; ha nem, a francia storefrontot ki kell hagyni.
3. A döntés után `ITSAppUsesNonExemptEncryption` (és szükség esetén
   `ITSEncryptionExportComplianceCode`) az `Info.plist`-be — enélkül minden
   feltöltésnél kézzel kell megválaszolni. A kulcs ma **nincs** az
   `Info.plist`-ben.

## 5. Info.plist tisztítás a kiadás előtt — teendő

- `NSAllowsLocalNetworking = true` és `NSLocalNetworkUsageDescription`
  („…fejlesztői intercom szerver eléréséhez") Release-ben is benne van. A
  reviewer egy „fejlesztői szerver" engedélykérést lát. **DÖNTÉS SZÜKSÉGES:**
  Release-ben kivenni (build-konfigurációnként külön `Info.plist` vagy
  build-beállítás), vagy átfogalmazni (pl. helyszíni szerver esetére).
- `flycom-diag.log` Release-ben is ír a `Documents` mappába, korlát nélkül
  (`docs/PRIVACY.md` 2.4, D6). Az iOS-ágnak döntés után javítani.

## 6. App Review hozzáférés — teendő

A Flycom szerver nélkül nem szól, és fiókot az appban nem lehet létrehozni.

1. Külön **review produkció** a szerveren 2–3 csatornával, egy reviewer
   fiókkal (`admin.js setup --production "App Review"`), és egy második,
   FlyAbove által kezelt fiókkal, amivel egy munkatárs a review idején
   visszabeszél — különben a reviewer egy néma csatornát lát.
2. A *Sign-In Information* mezőbe a reviewer fiók; a *Notes*-ba: mire való az
   app, hogyan kell Talk/Listen-t kipróbálni, és hogy a fiókot a cég hozza
   létre, ezért nincs regisztráció és appon belüli fióktörlés (5.1.1(v)
   csak fióklétrehozást kínáló appokra vonatkozik). **DÖNTÉS SZÜKSÉGES:** a
   törlési kérelmek kezelése (`docs/PRIVACY.md` 7. pont, D7) legyen kész,
   mielőtt ezt leírjuk.
3. Ajánlott egy 30–60 másodperces képernyővideó két telefonról (Talk
   lenyomva → a másik hallja; lezárt képernyős PTT).

## 7. Éles infrastruktúra a kiadás előtt — részben kész

- A szerver éles módban `ws://` LiveKit címmel **nem indul** (mérve korábban,
  `server/src/config.js`).
- **Ebben az ágban:** a `remote-setup.sh` a konténerek indítása **előtt**
  megáll, ha a `.env` `LIVEKIT_URL`-je nem `wss://`; a `deploy.sh` elutasítja
  a sémát/portot tartalmazó domaint; a `verify-production-stack.sh` éles
  módban bukásnak számolja a hiányzó vagy nem `wss://` LiveKit címet, és az
  API által **ténylegesen kiadott** címet is `wss://`-re kényszeríti
  (`check-api.mjs --require-wss`). Szárazon és helyi demó szerveren mérve
  (`ws://` → bukik, `wss://` → átmegy), éles gépen nem.
- **Javítva ebben az ágban:** a `check-api.mjs` a refresh-újrahasználat
  próbája után a már visszavont access tokennel folytatta, így a
  `--email` ág minden további ellenőrzése 401-gyel bukott (mérve helyi demó
  szerveren: `GET /v1/productions → 401`). Most újra bejelentkezik.
  **Fontos:** ez a próba a fiók *összes* munkamenetét megszünteti, tehát az
  éles ellenőrzéshez **külön ellenőrző fiók** kell, különben egy stábtag
  telefonja forgatás közben kijelentkezik.
- **Teendő:** a `verify-production-stack.sh --domain … --livekit wss://… --email …`
  zöld futása az éles gépen, a kimenet csatolva a kiadási jegyhez.
- Konténernapló-rotáció és megőrzési idő (`docs/PRIVACY.md` D3).

## 8. Bolti adatlap — teendő

- Név: Flycom; alcím, leírás, kulcsszavak — **magyarul** (és angolul, ha nem
  csak magyar storefront). **DÖNTÉS SZÜKSÉGES:** mely országok.
- Kategória: Business (javaslat), korhatár: 4+ (nincs felhasználói tartalom
  böngészés, csak zárt stábkommunikáció — a kérdőívben a „korlátlan
  webhozzáférés" és „felhasználók közötti kommunikáció" kérdésekre figyelni).
- Képernyőképek: 6,9" és 6,5" iPhone (a mostani követelmény szerint);
  a sötét és a napfény téma is.
- Support URL és marketing URL. **DÖNTÉS SZÜKSÉGES.**
- **DÖNTÉS SZÜKSÉGES:** nyilvános App Store vagy *Unlisted App* / Apple
  Business Manager (Custom App) terjesztés. Zárt stábeszköznél az utóbbi
  egyszerűbb review-t és kisebb nyilvánosságot jelent.

## 9. TestFlight pilot terv — teendő

Cél: a ROADMAP M1 elfogadási feltétele és az M4 „TestFlight pilot produkció"
**mérve**, nem feltételezve.

**0. fázis — belső (1 hét), 2–3 fő, belső tesztelők (nincs Beta App Review):**

- két fizikai iPhone **két különböző mobilszolgáltatón**: PTT és nyitott
  mikrofon, bontás után automatikus újracsatlakozás (M1 elfogadás);
- lezárt képernyős háttér-PTT;
- Wi-Fi ↔ mobil váltás beszéd közben;
- UDP-tiltó hálózat (pl. céges Wi-Fi vagy VPN) → a 7881/TCP tartalékút;
- minden hibáról incidensnapló (`docs/INCIDENT_RESPONSE.md` B).

**1. fázis — pilot produkció (1 forgatási nap), 6–10 fő, külső tesztelők
(Beta App Review kell, a 3. és 6. pont szövegével):**

- tartalék kommunikáció (kézi rádió) **végig párhuzamosan** jelen van;
- előtte: `verify-production-stack.sh` zöld, mentés (`data.sh backup`),
  szárazgyakorlat (`INCIDENT_RESPONSE.md` B.3);
- mérni: kiesések száma és hossza, RTT/csomagvesztés a MONITOR fülről
  (képernyőkép óránként), akku-fogyás 8 óra alatt, hány Talk volt
  „nem hallották";
- utána: kitöltött incidensnaplók és egy rövid stáb-kérdőív.

**Kilépési feltétel a nyilvános kiadáshoz — DÖNTÉS SZÜKSÉGES a pontos
számokról.** Javaslat: egy teljes forgatási nap S1 incidens nélkül, és a 8–12
órás soak teszt (ROADMAP M4) lefutott.

## 10. Amit ez az ág NEM mért

- semmi nem futott fizikai iPhone-on;
- nem készült archív (aláírt) build, nem volt App Store Connect feltöltés,
  így a privacy report és az export compliance kérdőív sem;
- éles szerveren nem futott a módosított telepítő és ellenőrző szkript
  (csak `bash -n` és száraz próba hamis címekkel).
