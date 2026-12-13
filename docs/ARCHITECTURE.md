# Önerilen Mimari: Native, Hafif, Güvenli macOS Donanım İzleme ve Adaptif Fan Kontrol Uygulaması

Bu doküman, [RESEARCH.md](RESEARCH.md) raporundaki 6 projenin kaynak kod analizine dayanarak önerilen nihai yazılım mimarisini ve her mimari kararın teknik gerekçesini tanımlar.

---

## 1. Temel Mimari İlkeler ve Teknoloji Seçimi

| Karar | Seçim | Gerekçe (Araştırma Bulgularına Dayalı) |
| :--- | :--- | :--- |
| **Dil & Derleme** | **Swift 6.0+ (Strict Concurrency) + SwiftPM** | `kinginu/FanControl` ve `alvinmr/macfan` sıfır harici bağımlılıkla en yüksek tip/concurrency güvenliğini ve yüzlerce donanımsız birim testini SwiftPM ile kanıtladı. |
| **Hedef İşletim Sistemi** | **macOS 15+ (Sequoia)** *(opsiyonel macOS 14 uyumu)* | `SMAppService.daemon`, `NSXPCConnection.setCodeSigningRequirement`, `@Observable`, `Synchronization.Mutex` doğrudan sistem SDK'sında yer alır. |
| **Harici Bağımlılık** | **0 (Sıfır üçüncü parti paket)** | Yalnızca Apple sistem framework'leri (`Foundation`, `IOKit`, `Security`, `ServiceManagement`, `AppKit`, `SwiftUI`, opsiyonel dinamik `libIOReport`). Tedarik zinciri ve bakım maliyeti sıfıra iner. |
| **Ağ / Telemetri / Güncelleyici** | **%100 Çevrimdışı (Sıfır ağ çağrısı)** | `URLSession`, Sparkle, bulut API veya otomatik sürüm kontrolü yok. Sıfır arka plan ağı, sıfır gizlilik yüzeyi. |
| **Yetki Ayrımı** | **`SMAppService.daemon` + XPC (In-Process SMC)** | `stats`'ın `Process()` ile `smc` spawn etme TOCTOU riskini, `macos-fan-control`'ün `/usr/local` sudoers riskini ve `macfanpro`'nun UID-only Unix socket sınırını ortadan kaldırır. |
| **Donanım Hedefi** | **Öncelik Apple Silicon (M1–M6, özellikle M4 `Mac16,10`) + Intel uyumlu SMC katmanı** | Salt-okunur sensör keşfi ve `SMCCodec` tüm Mac'leri destekler; fan yazımı `F%dmd` (M5+), `F%dMd` + `Ftst` (M1–M4) ve `FS! ` (Intel) akışlarını dinamik olarak algılar. |
| **Lisans** | **MIT Lisansı** | İncelenen 6 projenin tamamı MIT lisanslıdır; esinlenilen/uyarlanan desenler için telif bildirimleri (`NOTICE.md`) korunarak tam uyumluluk sağlanır. |

---

## 2. Yüksek Seviye Sistem Mimarisi

```mermaid
flowchart TD
    subgraph UI["Kullanıcı Süreci (Standart Kullanıcı - Yetkisiz)"]
        App["MonitorApp (AppKit NSStatusItem + SwiftUI Popover)"]
        Occ["WhileVisibleModifier (Occlusion Gate)"]
        Poller["HardwarePoller Actor (.utility QoS)"]
        Sensors["HardwareSensors (SMC + IOHID + Opsiyonel IOReport)"]
        Engine["ThermalControlCore (Filter -> EMA -> PCHIP/Linear -> Stabilizer)"]
        XPCClient["HelperXPCClient (Mutual Code-Signing Pinning)"]
    end

    subgraph Helper["Privileged Helper (Root - SMAppService.daemon, On-Demand)"]
        XPCListener["NSXPCListener (Team ID / cdhash Pinning)"]
        Session["SessionRegistry (Tek Sahip + 15s Heartbeat Watchdog)"]
        ThermalFloor["Root ThermalFloor (95°C Bağımsız Acil Override)"]
        Power["IORegisterForSystemPower (Sleep Hand-back / Wake Recovery)"]
        Handoff["FanHandoff (M1-M4 Ftst 20s / M5 F0md / Intel FS!)"]
        SMC_H["HardwareSMC (In-Process AppleSMC, Mutex)"]
    end

    subgraph Kernel["macOS Çekirdeği / Donanım"]
        AppleSMC["IOKit: AppleSMC"]
        IOHID["IOKit: IOHIDEventSystemClient (dlopen)"]
        IORep["libIOReport (Opsiyonel Güç Ölçümü)"]
    end

    App <--> Occ
    App --> Poller
    Poller --> Sensors
    Sensors -->|"Salt-okunur"| AppleSMC
    Sensors -->|"Eksik SSD + Pil Çakışma Filtresi"| IOHID
    Sensors -->|"Opsiyonel Watt"| IORep
    Poller --> Engine
    Engine -->|"Yalnızca Hedef Değişince + 5s Heartbeat"| XPCClient
    XPCClient <-->|"Düz Plist XPC"| XPCListener
    XPCListener --> Session
    Session --> Handoff
    ThermalFloor -->|"1s Kontrol (Yalnız Hold Aktifken)"| SMC_H
    ThermalFloor -->|"≥95°C -> Max RPM"| Handoff
    Power -->|"WillSleep -> Auto / DidWake -> Emergency only"| Handoff
    Handoff --> SMC_H
    SMC_H -->|"Yetkili Yazma (Ftst, F*Md/md, F*Tg)"| AppleSMC
```

---

## 3. SwiftPM Modül Yapısı ve Sorumluluk Sınırları

Her modül tek bir sorumluluğa sahiptir ve donanım/XPC I/O katmanları protokollere (`SMCTransport`, `FanCommandTransport`) ayrılarak **%100 donanımsız birim testine** olanak tanır:

1. **`CHardwarePrivate` (Minimal C Hedefi)**
   - `_Static_assert(sizeof(SMCParamStruct) == 80)` ile C ABI garantili 80 baytlık `SMCParamStruct`.
   - Private `IOHIDEventSystemClient*` ve `IOReport*` çağrıları için hard-link yerine **`dlopen`/`dlsym` sarmalayıcıları** (Apple gelecekte bir private sembolü değiştirirse uygulama çökmeden zarifçe geri düşer).
   - `exelban/stats/Modules/Sensors/bridge.h` kopyalanmaz; lisans hijyeni için sıfırdan temiz tanımlanır.

2. **`HardwareSMC` (Thread-Safe SMC İstemcisi ve Codec)**
   - **Referans:** `kinginu/FanControl` (`FanControlSMC`) + `macfanpro` (`SMCKeyInventory`).
   - `SMCConnection`: `Synchronization.Mutex<io_connect_t>` ile tüm `read`/`write`/`close` çağrıları serileştirilir; `outputSize == 80`, `kern_return_t == kIOReturnSuccess` ve `output.result == 0` birlikte doğrulanır.
   - `SMCClient`: `Mutex<[UInt32: SMCKeyInfo]>` önbelleği + 100 ms bütçeli `SMCKeyInventory` (olmayan anahtarlara tekrar tekrar `IOConnectCallStructMethod` atılmasını önler; uyanmada geçersiz kılınır) + **`isAllowedWriteKey` sabit yazma allowlist'i** (yalnızca `Ftst`, `FS! `, `F[0-9]Md`, `F[0-9]md`, `F[0-9]Tg` yazılabilir; diğer tüm anahtarlar `.notWritable` ile reddedilir).
   - `SMCCodec`: `flt ` (4B LE), `ioft` (8B LE 16.16 fixed-point), tüm `fpXY` ve **işaretli ikiye tümleyen düzeltmeli `spXY`** (2B BE), `ui8/16/32/64`, `si8/16/32/64`, `flag`, `{fds`/`ch8*`. NaN ve aralık dışı yazımları reddeder.

3. **`HardwareSensors` (Hibrit Sensör Keşfi ve Temizleme)**
   - **Referans:** `alvinmr/macfan` (`CompositeSensorProvider`) + `macfanpro` (`SMCSensorFilter`) + `exelban/stats` (M1–M6 anahtar kataloğu ve opsiyonel `IOReport`).
   - **Keşif:** Başlangıçta bir kez `#KEY` ile tüm `T*` SMC anahtarları taranır ve önbelleğe alınır. Platform-farkında statik katalog (`M1`–`M6`, Intel) okunabilir isim ve kategori (`cpuP`, `cpuE`, `gpu`, `memory`, `storage`, `battery`, `ambient`) atar.
   - **IOHID Tamamlama ve Çakışma Filtresi:**
     - `macfanpro`'nun M4 Max bulgusu: IOHID `Product` adıyla pil gaz göstergesi olduğu anlaşılan `TG0B`/`TG0H`/`TG0V` anahtarları GPU grubundan elenir.
     - `alvinmr/macfan`'ın deseni: SMC'de olmayan kategoriler (Apple Silicon SSD/NAND gibi) IOHID'den tamamlanır; `tcal` sabitleri ve `Ta0?` sahte okumaları hariç tutulur.
   - **Gürültü Filtresi (`TemperatureSampleFilter`):** `kinginu/FanControl` + `macfanpro` birleşimi — die sensörlerinde (`Tp*`/`Te*`/`Tg*`/`TC*`) `< 10 °C` (M4 power-gated yer tutucuları) veya `> 130 °C` okumaları reddeder; en fazla 5 tur son geçerli değeri tutar, devam ederse aynı gruptaki en sıcak sağlıklı sensöre düşer (**fail-hot**).
   - **Opsiyonel Güç İzleme:** `IOReport` `"Energy Model"` ile CPU/GPU/ANE/DRAM güç tüketimi (Watt) yalnızca kullanıcı donanım panelini açtığında veya menü çubuğunda güç göstergesini etkinleştirdiğinde okunur.

4. **`ThermalControlCore` (Saf, Deterministik, Yük-Farkında Proaktif Kontrol Motoru)**
   - **Referans:** `kinginu/FanControl` (`FanControlCore`) + `macfanpro` (`FanHandoff`, `ThermalFloor`) + **Feedforward (Yük + $dT/dt$) Genişletmesi**.
   - **Neden Yalnızca Sıcaklık Yetmez?** Apple Silicon (özellikle Mac mini M4) 4–5 dakikalık derleme/build yüklerinde çekirdek sıcaklığını saniyeler içinde 85–90 °C'ye çıkarır; yalnızca sıcaklığa tepki veren ve uzun bekleme (dwell) uygulayan eğriler kasa ısındıktan sonra geç kalır. Bu yüzden motor **geri besleme (sıcaklık) + ileri besleme (CPU/GPU yükü ve sıcaklık artış hızı $dT/dt$)** birleşimiyle çalışır:
   - **Kontrol Boru Hattı:**
     1. `TemperatureSampleFilter` → `SensorAggregator` (`agg:cpu`, `agg:cpu.p`, `agg:cpu.e`, `agg:gpu`).
     2. `LoadSampler` (mikrosaniye maliyetli, `KERN_PROC_ALL` yok): `host_statistics(HOST_CPU_LOAD_INFO)` ile toplam CPU % + `IOAccelerator` `PerformanceStatistics` ile GPU % (+ opsiyonel `IOReport` SoC Watt).
     3. `TemperatureSmoother`: Çok hızlı yükselme tepkili asimetrik EMA (ör. **1.5 sn yükselme** / **20 sn düşme**).
     4. **Hibrit Hedef Hesabı (Proaktif + Agresif):**
        - **Sıcaklık Eğrisi (`FanCurve`):** Lineer veya **PCHIP (monoton kübik Hermite)** eğrisi.
        - **Yük Ön-Beslemesi (`LoadFeedforward`):** CPU veya GPU yükü kısa anlık sıçramaları (1–3 sn tarayıcı/Spotlight) yok saymak için **4 sn sürdürülmüş** şekilde eşiğin üstüne çıkarsa (ör. > %60), sıcaklık henüz 60–65 °C iken bile fanı proaktif taban devrine (%35–55) çıkarır.
        - **Artış Hızı Desteği ($dT/dt$ Boost):** Sıcaklık hızla tırmanıyorsa (ör. ≥ +2.5 °C/s), tepeye ulaşmadan anlık ek RPM katkısı ekler.
        - **Nihai Hedef:** $\max\big(\text{Curve}(T),\; \text{LoadFloor}(\text{CPU\%}, \text{GPU\%}),\; \text{Curve}(T) + \text{RateBoost}(dT/dt)\big)$.
     5. `SafetyPolicy`: Kritik eşikte (CPU/GPU ≥ 95 °C, 90 °C histerezis; batarya ≥ 55 °C, SSD ≥ 75 °C) stabilizer'ı atlayarak anında **%100 Max RPM** zorlar; birincil die sensör kaybında (3 ardışık hata) macOS otomatiğine döner ve batarya/SSD sensörü 3 ardışık tick kaybolursa acil latch'i temizleyerek %100'de takılı kalmayı önler.
     6. `FanTargetStabilizer`: Yükselişte **0 sn dwell** ve yüksek slew-rate (hızlı devirlenme: 500–800 RPM/s); düşüşte **12–15 sn soğutma beklemesi (post-load cooldown)** + yumuşak azaltma (120–150 RPM/s) + 150 RPM deadband.
   - **Hazır Profiller:**
     - **`Silent`** 70 °C’de fanın devir aralığının %15’inden başlar ve hedefi 85 °C’ye kadar doğrusal artırır. 85 °C’de yükselme hız sınırını atlayarak maksimum devri ister. 67 °C altında macOS’a döner. Her fanın modunu ve varsa `Ftst` değerini okuyarak geçişi doğrular. Kilit veya kalıcı devir sapması sırasında `automaticOnly` bu eğriyi devre dışı bırakır. Kilit yalnızca geçici ayarları değiştirir.
     - **`Balanced`:** Hafif proaktif; 62 °C'de tırmanış, 90 °C'de %100.
     - **`Aggressive / Build` (Önerilen Aktif Profil):** Yük > %55–60 (4 sn) olunca fan hemen kımıldar (%35–50 ön-devir), 55 °C'de eğri başlar, 75 °C'de ~%75, **83–85 °C'de %100 Full**, build bitince 15 sn kasadaki ısıyı atıp sessize döner.
     - **`Custom`:** Kullanıcının kendi sıcaklık eğrisi + yük ön-besleme hassasiyeti.
   - **Donanım Devralma Protokolü (`FanHandoff`) — M4 `Mac16,10` ve M5+ Uyumlu:**
     - **Algılama (başlangıçta 1 kez):** `F0md` okunabiliyorsa `modeKey = F%dmd` (M5+); değilse `F0Md` okunabiliyorsa `F%dMd` (M1–M4); ikisi de yoksa `FS! ` (Intel). `getKeyInfo("Ftst")` boyutu > 0 ise `hasFtst = true`.
     - **Manuel Kontrol Alma (`acquire`):**
       1. Hedef fan zaten mod `1` ise atla.
       2. `hasFtst == true` ise `Ftst = 1` yaz ve 500 ms bekle.
       3. **20 saniyelik paylaşımlı devralma bütçesi** içinde (100 ms aralıklarla) her hedef fan için `modeKey = 1` yaz ve readback doğrula (durmuş M4 fanlarının `thermalmonitord` kilidini bırakmasını güvenle bekler). `shouldAbort` callback'i uyku veya kapanma sinyali alırsa döngü ve 500 ms settle beklemesi anında iptal edilip `release()` ile geri alınır (`HelperController`'da `state` kilidi yerine ayrı `hardwareLock` + `abortTakeover` kullanılır, böylece `WillSleep`/`SIGTERM` asla 20 sn bloklanmaz).
       4. Tüm mod yazımları başarılı olduktan sonra donanım `[F%dMn, F%dMx]` aralığına kıstırılmış `F%dTg` değerlerini yaz. Kısmi hata olursa anında rollback (`release`) uygula.
     - **Otomatiğe Dönüş (`release`):**
       1. Her fan için `modeKey = 0` yaz. (Intel'de `FS! ` bitini temizle.)
       2. `hasFtst == true` ve manuelde fan kalmadıysa `Ftst = 0` yaz.
       3. **M4 doğrulaması:** `modeKey = 0` yazımı hata döndüren fanlar için `Ftst = 0` sonrasında taze readback yap; mod `0` (auto) veya `3` (system) ise başarılı kabul et. Başarısız kalırsa `releasePending = true` işaretle ve watchdog tick'inde yeniden dene.
       4. `kinginu/FanControl`'ün kritik bulgusu: Mod kontrollü Apple Silicon fanlarında `F%dTg = 0` yazımına güvenme (olası `F*Md=0` başarısızlığında fanı 0 RPM'de kilitlememek için).

5. **`HelperXPC` ve `FanControlHelper` (Root Daemon)**
   - **Kurulum:** `SMAppService.daemon(plistName:)` (`RunAtLoad = false`, `ProcessType = Adaptive`). Uygulama paketi içinde gömülü; `/usr/local` veya `sudoers` kullanılmaz.
   - **Çift Yönlü XPC İmza Doğrulaması (`kinginu/FanControl` modeli):**
     - Release (Developer ID): `anchor apple generic and identifier "<bundleID>" and certificate leaf[subject.OU] = "<TEAM_ID>"`
     - Yerel geliştirme (ad-hoc): `identifier "<bundleID>" and cdhash H"<40-hex>"` (strict parser ile `or`/enjeksiyon korumalı, fail-closed).
     - **Asla** yalnızca `identifier` kontrolüne düşmez (`alvinmr/macfan`'daki ad-hoc zaafını kapatır).
   - **Minimal XPC Arayüzü (Yalnızca Düz Property-List Tipleri — `NSSecureCoding` yok):**
     - `protocolVersion(reply:)`
     - `setFanTargets(_ targets: [NSNumber: NSNumber], reply:)` *(fanIndex → targetRPM; helper kendisi `Ftst`/`F*Md`/`F*md`/`F*Tg` orkestrasyonunu ve `[F*Mn, F*Mx]` sınır doğrulamasını yapar; istemci keyfi SMC anahtarı gönderemez!)*
     - `heartbeat(reply:)`
     - `restoreAutomatic(reply:)`
     - `getHelperState(reply:)` *(aktif hold, thermalFloor durumu, son hata)*
   - **Helper İçi Güvenlik Otoritesi:**
     - **Tek-sahip oturum (`SessionRegistry`)** — `(pid, connectionID)`.
     - **Bağımsız Root `ThermalFloor` (`macfanpro` modeli):** Aktif bir manuel/eğri hold varken helper kendi içinde 1 saniyede bir `lightweight: true` ile yalnızca kritik CPU/GPU die sensörlerini okur; GUI donmuş veya hatalı RPM göndermiş olsa bile **≥ 95 °C** olduğunda tüm fanları anında `maxRPM`'e çeker, `< 90 °C` olunca hold'u veya otomatiği geri yükler. 3 ardışık sensör okuma hatasında (`nil`) `.sensorFaultFallbackToAuto` ile override'ı ve oturumu temizleyip macOS otomatiğine bırakır (asla %100'de kilitlenmez). Hold yokken **0 SMC okuması** yapar.

---

## 4. Crash, Kill, Sleep ve Wake Dayanıklılık Matrisi

```mermaid
stateDiagram-v2
    [*] --> Auto: Başlangıç / StartupFanReconcile
    Auto --> ManualHold: setFanTargets (Ftst + F*Md + F*Tg)
    ManualHold --> ThermalOverride: Root ThermalFloor >= 95°C
    ThermalOverride --> ManualHold: Sıcaklık < 90°C (Hold aktifse)
    ThermalOverride --> Auto: Sıcaklık < 90°C (İstemci düşmüşse) veya 3x Sensör Kaybı
    ManualHold --> SleepAuto: kIOMessageSystemWillSleep -> abortTakeover + release() + IOAllowPowerChange
    SleepAuto --> Auto: Uyanma sonrası yeni hedef beklenir
    SleepAuto --> ThermalOverride: Acil soğutma hâlâ etkin
    ManualHold --> Auto: restoreAutomatic / XPC invalidation / 15s Heartbeat timeout / SIGTERM
    Auto --> [*]: Helper idle exit
```

| Senaryo | Tasarlanan Davranış | Garantilenen Sonuç |
| :--- | :--- | :--- |
| **Uygulama normal kapanışı** | `applicationShouldTerminate` → `.terminateLater` (maks 3 sn) → `restoreAutomatic()` + XPC kapatma | Fanlar temiz şekilde macOS otomatiğine döner (`F*Md=0`, `Ftst=0`). |
| **Uygulama crash / `SIGKILL`** | XPC `invalidationHandler` anında `restoreAutomatic()` çağırır + yedek olarak **15 sn heartbeat watchdog** (5 sn tick) devrededir | Maksimum milisaniyeler içinde (en kötü 15 sn'de) fanlar macOS'a iade edilir. |
| **Uygulama donması (hang / deadlock)** | İstemci 5 sn'lik heartbeat gönderemez → 15 sn'de watchdog tetiklenir; sıcaklık yükselirse 1 sn içinde root `ThermalFloor` devreye girer | Donmuş GUI hiçbir zaman cihazı aşırı ısıtamaz. |
| **Helper `SIGTERM` / `SIGINT`** | `DispatchSource.makeSignalSource` → oturumu `.terminated` yapar → `smcLock` altında `release()` → temiz çıkış | Kapanırken fanlar manuelde bırakılmaz. |
| **Helper `SIGKILL` / Crash** | Uygulama `HelperState` üzerinden orphan manuel fan tespit ederse veya `launchd` helper'ı yeniden başlattığında `StartupFanReconcile` (`F*Md==1 \|\| Ftst!=0`) çalışır | Öksüz kalmış manuel kilit bir sonraki açılışta otomatik temizlenir. |
| **Sistem Uykusu (`Sleep`)** | Helper `IORegisterForSystemPower` (`kIOMessageSystemWillSleep`) → fanları macOS'a bırakır (`release()`), eski istemci oturumunu kapatır → `IOAllowPowerChange`. App yazımları duraklatır | Uyku sırasında fanlar kilitli kalmaz, uyku gecikmez. |
| **Uyanma (`Wake`)** | Helper `kIOMessageSystemHasPoweredOn` → SMC key envanterini temizler → yalnızca etkin acil soğutmayı 0, 1 ve 3. saniyelerde yeniden dener | Uygulama etkin ve kilidi açık oturumu doğruladıktan sonra yeni hedef gönderir. |

---

## 5. CPU ve RAM Bütçesi (Hafiflik Tasarımı)

- **Tarama Sıklığı (`PollingIntervalPolicy`):**
  - Prizde (AC): **2.0 sn** (kullanıcı ayarlı `1–10 sn`).
  - `HardwarePoller` Silent profilinde tarama aralığını bataryada ve göstergeler gizliyken de en fazla 2 saniye olarak ayarlar. Diğer aktif profillerde üst sınır 5 saniyedir. Silent etkin olduğunda pencere kapalıyken de batarya ve depolama sensörleri okunur. Oturum kilidi veya koruma nedeniyle kontrol duraklatıldığında kapalı panelde yalnızca CPU/GPU sıcaklıkları ve fan verileri okunur.
- **UI Çizim İzolasyonu (`WhileVisibleModifier`):** Popover veya ayar penceresi kapalı/gizliyken (`NSWindow.didChangeOcclusionStateNotification`) SwiftUI state/grafik güncellemeleri tamamen susturulur; yalnızca menü çubuğu metni değer değiştiğinde güncellenir.
- **İşlem geçmişi** her beş saniyede yalnızca uygulamanın çalıştığı hesaba ait işlemleri örnekler. İşlem sahibi doğrulanamazsa kayıt atlanır. Ekran kilitliyken de ölçüm sürer. Sıcaklıklar servis yanıtı beklenmeden 64 örneklik tamponda tutulur. 80 °C altına düşüşler ayrı olayları ayırır. Aynı beş saniye içindeki zirveler aynı CPU ölçümünü paylaşır.
- **Sabit Bellekli Geçmiş (`RingBuffer`):** Sensör başına sabit kapasiteli dairesel tampon (ör. 512 örnek × maks 32 sensör ≈ **< 0.5 MB**). Aylarca açık kalsa bile bellek sızıntısı/büyümesi olmaz; gömülü veritabanı (LevelDB/SQLite) kullanılmaz.
- **Hedef Kaynak Bütçesi (Apple M4 `Mac16,10`):**
  - Boşta (menü çubuğu simgesi açık, popover kapalı): **< %0.3 CPU**, **< 25 MB RAM** (App) + **< 5 MB RAM** (Helper, yalnızca manuel/eğri modda aktif).

---

## 6. Önerilen Geliştirme Yol Haritası (Fazlar)

Kodlamaya geçildiğinde riski en düşükten yükseğe yöneten 4 fazlı plan:

1. **Faz 1 — Salt-Okunur Çekirdek ve Donanım Doğrulaması (Helper Yok, Yazma Yok):**
   - `CHardwarePrivate`, `HardwareSMC` (read-only), `HardwareSensors` ve kapsamlı birim testleri.
   - `Mac16,10` (Apple M4) üzerinde yalnızca **salt-okunur** CLI tanılama aracıyla `#KEY`, `FNum`, `F0Ac`/`F0Mn`/`F0Mx`/`F0Md`/`Ftst`, `Tp*`/`Tg*`/`Tm*` ve IOHID sensörlerinin canlı doğrulanması.
2. **Faz 2 — Deterministik Kontrol Motoru ve Simülasyon Testleri:**
   - `ThermalControlCore` (`TemperatureSampleFilter`, `TemperatureSmoother`, `FanCurve` PCHIP/Linear, `FanTargetStabilizer`, `SafetyPolicy`, `FanHandoff`).
   - Sahte SMC (`InMemorySMC`) ile M1–M4 (`Ftst` 20s gecikme, M4 release mode `3`), M5 (`F0md`), Intel (`FS! `) ve sensör kopma / 95 °C acil durum testleri.
3. **Faz 3 — Güvenli Privileged Helper ve XPC Katmanı:**
   - `HelperXPC` + `FanControlHelper` (`SMAppService.daemon`, mutual `setCodeSigningRequirement`, `SessionRegistry`, 15s watchdog, root `ThermalFloor`, `IORegisterForSystemPower`).
   - Anonim XPC dinleyici ile uçtan uca güvenlik ve crash/sleep/wake testleri.
4. **Faz 4 — Hafif Native Menü Çubuğu Uygulaması:**
   - `MonitorApp`: AppKit `NSStatusItem` + SwiftUI `@Observable` popover, `WhileVisibleModifier`, profil/eğri editörü, manuel/otomatik tek tık geçiş, sıfır telemetri.

---

## 7. Derleme, Paketleme ve Çalıştırma

Kök dizindeki [Makefile](../Makefile) ve [scripts/bundle-app.sh](../scripts/bundle-app.sh) standart geliştirme ve dağıtım giriş noktalarıdır:

| Komut | İşlev |
| :--- | :--- |
| `make test` | Tüm SwiftPM birim testlerini (`51` test) çalıştırır |
| `make app` | Release `monitor-app` + `fan-control-helper` derler, çift yönlü CDHash (veya `MACHARDVARE_TEAM_ID` ile Developer ID) pin'ler ve `dist/MonitorApp.app` oluşturur |
| `make install` | `dist/MonitorApp.app` paketini derleyip `/Applications/MonitorApp.app` dizinine kurar |
| `make run` | Bundle'ı derleyip `MonitorApp.app` uygulamasını başlatır |
| `make probe` | Salt-okunur `hardware-probe` CLI tanılama aracını çalıştırır |
| `make clean` | `.build/` ve `dist/` klasörlerini temizler |
