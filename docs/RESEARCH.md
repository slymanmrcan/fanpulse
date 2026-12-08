# macOS Donanım İzleme ve Adaptif Fan Kontrolü — Karşılaştırmalı Kaynak Kod Araştırması

Bu rapor, 6 açık kaynak macOS donanım izleme / fan kontrol projesinin README dosyaları yerine **doğrudan kaynak kodları incelenerek** hazırlanmış karşılaştırmalı teknik analizidir. Değerlendirme popülerlik yerine **gerçek kod kalitesi, güvenlik, donanım uyumluluğu (özellikle Apple Silicon M1–M5+), hata dayanıklılığı ve sürdürülebilirlik** ölçütlerine göre yapılmıştır.

> **Kapsam Notu:** Bu aşamada hiçbir uygulama kodu yazılmamış, hiçbir privileged helper/daemon kurulmamış ve donanıma (SMC) hiçbir yazma işlemi gerçekleştirilmemiştir.

---

## 1. Mevcut Hedef Mac Donanım Profili (Salt-Okunur Tespit)

`sysctl`, `sw_vers`, `uname` ve `system_profiler` komutlarıyla salt-okunur olarak tespit edilen geliştirme/test makinesi profili:

| Özellik | Tespit Edilen Değer |
| :--- | :--- |
| **Model Kimliği (`hw.model`)** | `Mac16,10` (Mac mini, Apple M4, 2024) |
| **İşlemci (`machdep.cpu.brand_string`)** | `Apple M4` (`arm64`) |
| **Çekirdek Topolojisi** | 10 çekirdek (4 Performance + 6 Efficiency) |
| **Bellek (`hw.memsize`)** | 16 GB (`17,179,869,184` bayt) |
| **İşletim Sistemi** | macOS `27.2.1` (Build `26B131`) |

### `Mac16,10` (Apple M4) İçin Kritik Donanım Bulguları
Kaynak kod incelemelerinden (özellikle `macfanpro` ve `macos-fan-control`) M4 nesli için çıkan kritik teknik gerçekler:
1. **`F0Mn` salt-okunurdur (`0x86`):** Intel/eski Mac'lerde çalışan "taban hız yükseltme" (`MODE_FLOOR` / `F0Mn` yazma) yöntemi M4 Mac mini'de reddedilir. Zorunlu olarak `F0Md = 1` + `F0Tg` (`MODE_FORCE`) yolu gerekir.
2. **`Ftst` kilidi ve yavaş devralma:** M4'te `thermalmonitord` kontrolünü devralmak için `Ftst = 1` yazılması gerekir; ayrıca tamamen durmuş/düşük devirdeki M4 fanları `F0Md = 1` yazımını **10 saniyeden uzun süre** reddedebilir. Kısa retry pencereleri (ör. 1 sn) başarısız olur; ~20 saniyelik paylaşımlı devralma bütçesi gerekir.
3. **Otomatiğe dönüş (release) tuhaflığı:** Durmuş M4 fanları sistem modundayken (`3`) `F0Md = 0` yazımını reddedebilir. Güvenilir dönüş için önce `Ftst = 0` yazıldıktan sonra taze okuma ile modun `0` (auto) veya `3` (system) olduğu doğrulanmalıdır.
4. **Sahte soğuk çekirdek okumaları:** Power-gated M4 `Tp*` die sensörleri ara sıra `< 10 °C` (1.5–5.2 °C gibi) yer tutucu değerler döner; bu değerler filtrelenmezse adaptif eğri hatalı tepki verir.
5. **Sensör anahtarı çakışması:** Bazı M4/M5 nesilleri arasında `TG0B`/`TG0H`/`TG0V` anahtarları bir nesilde pil gaz göstergesi, diğerinde GPU sensörü olabilmektedir; IOHID `Product` çapraz doğrulaması gerekir.

---

## 2. İncelenen Projeler Özeti

| Proje | Dil / Derleme | Lisans | Harici Bağımlılık | Test Sayısı | Mimari Tür |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`kinginu/FanControl`** | Swift 6.0 (SwiftPM) | MIT | **0** | **587 `@Test`** | SwiftUI + `SMAppService` XPC Daemon |
| **`macfanpro/macfanpro`** | Swift 5.9+ (SwiftPM) | MIT | 1 (CLI: `ArgumentParser`), Core/App: **0** | **182 `@Test`** | SwiftUI + CLI + LaunchDaemon (Unix Socket) |
| **`alvinmr/macfan`** | Swift 6.2 (SwiftPM) | MIT | 1 (App: `Sparkle`), Core/SMC/Helper: **0** | **149 `@Test`** | SwiftUI + CLI + `SMAppService` XPC Daemon |
| **`exelban/stats`** | Swift 5.0 (Xcode) + Obj-C | MIT | 0 SPM (vendored `libleveldb.a`) | 127 test | AppKit Menü Çubuğu + XPC Helper (CLI spawn) |
| **`raminsharifi/MacFanControl`** | Rust 2024 (Cargo) | MIT | 1 (TUI: `ratatui`), Lib: **0** | 14 test | `sudo` ile çalışan tek süreçli TUI/CLI |
| **`beomwookang/macos-fan-control`** | C11 + Swift (Makefile) | MIT | **0** | Sadece Swift UI/Watch (C: 0) | C LaunchDaemon + `sudoers` + AppKit UI |

---

## 3. 11 Teknik Başlıkta Karşılaştırmalı Analiz

### 3.1. SMC ve IOKit Erişim İmplementasyonları

Tüm projeler `IOServiceMatching("AppleSMC")` → `IOServiceOpen(..., 0, &conn)` → `IOConnectCallStructMethod(conn, 2, &in, 80, &out, &outSize)` akışını ve 80 baytlık `SMCParamStruct` yapısını kullanır (`data8`: `5=read`, `6=write`, `8=keyAtIndex`, `9=keyInfo`). Farklılıklar thread güvenliği, ek IOKit/IOHID/IOReport kullanımı ve hata denetimindedir:

| Proje | SMC Thread Güvenliği | `outSize` / `result` Denetimi | `IOHIDEventSystemClient` | `IOReport` | Diğer IOKit API'leri |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`FanControl`** | Swift 6 `Synchronization.Mutex` (`SMCConnection.swift:31`) + `Mutex` keyInfo önbelleği | `outputSize == 80` + `kr` + `output.result` (`0x84`) | Yok | Yok | `IOPSCopyPowerSourcesInfo`, `IOAccelerator`, `IOPMrootDomain` (kapak), `IORegisterForSystemPower` |
| **`macfanpro`** | Harici kilitleme (`ThermalMonitor` serial queue / `DaemonServer.smcLock`) | `kr` + `output.result == 0` | `dlopen`/`dlsym` ile yalnızca pil sensörü çakışmasını elemek için (`SMCSensorFilter.swift:48`) | Yok | `IORegisterForSystemPower`, `Metal` (kalibrasyon stres testi) |
| **`macfan`** | `NSLock` (`SMCConnection.swift:22`) + `infoCache` | `kr` + `output.result` (`0x84`) | Var (`CPrivateIOKit.h` `__asm` alias; SMC'de eksik kategoriler — ör. SSD — için `HIDSensorProvider`) | Yok | `AppleSmartBattery`, `IOPSCopyPowerSourcesInfo`, private `coalitions`/`libproc` |
| **`stats`** | **Eksik:** `read()`/`close()` `NSLock` korumalı ama `write()`, `getAllKeys()`, `_fanModeKeyIsLower` kilitsiz (`SMC/smc.swift:687,321,370`) | `kr` + `output.result` (`0x84`) | Var (`Modules/Sensors/reader.m`, 60 sn önbellekli `StatsHIDSensorSource`) | **Var** (`libIOReport.tbd`: `"Energy Model"` CPU/GPU/ANE/DRAM/PCI güç tüketimi) | `AppleARMPE` (E/M/P çekirdek topolojisi) |
| **`MacFanControl`** | `!Sync` (`RefCell` cache); UI ve Worker ayrı 2 `Smc` bağlantısı açar | `kr` + `output.result` (`out_len` kontrol edilmiyor) | Yok | Yok | Yok |
| **`macos-fan-control`** | **Yok** (global `static io_connect_t g_conn`, tek thread'li daemon) | `kr` + `output.result` + `skey_write_confirm` readback | Yok | Yok | `IOAccelerator` (GPU kullanımı, `app/ProcessWatch.swift:370`) |

**Öne çıkanlar:**
- **En temiz ve thread-safe SMC istemcisi:** `kinginu/FanControl` (`FanControlSMC`) ve `alvinmr/macfan` (`SMCKit`). Her ikisi de 80 bayt boyutunu derleme/çalışma zamanında doğrular ve birim testleri için `SMCTransport` / `SMCKeyAccess` soyutlaması sunar.
- **Güç tüketimi (Watt) ve IOHID tamamlayıcılığı:** `exelban/stats` tek `IOReport` referansıdır; `alvinmr/macfan`'ın `CompositeSensorProvider` deseni (SMC öncelikli + eksik SSD/NAND için IOHID) ve `macfanpro`'nun `dlopen` tabanlı `SMCSensorFilter` (M4 Max pil-GPU anahtar çakışması koruması) çok değerlidir.

---

### 3.2. Apple Silicon Nesilleri Arasındaki Uyumluluk (M1–M6 ve Intel)

| Proje | M1 / M2 | M3 / M4 (`Ftst` + yavaş devralma) | M5+ (`F%dmd` küçük harf, `Ftst` yok) | M6 | Intel (`FS! `, `fpe2`, `sp78`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`macfanpro`** | Evet | **En iyi:** 20 sn paylaşımlı devralma, M4 release doğrulaması, `<10°C` filtre, M4 Max pil çakışması | **Evet** (`F0md` probe + `hasFtst` kontrolü) | **Evet** (`GenerationThermalKeys.swift`) | **Yok** (sadece Apple Silicon) |
| **`macfan`** | Evet (M1 Pro doğrulanmış) | Kısmi (`Ftst` var ama retry yalnızca 1 sn — durmuş M4 fanında yetersiz kalabilir) | **Evet** (M5 Pro `Mac17,9` doğrulanmış, `F%dmd`) | Dinamik `T*` keşfi ile | **Evet** (`FS! `, `fpe2`, `sp78`) |
| **`stats`** | Evet | Evet (`Ftst` + 3 sn bekleme + 300×100ms retry) | **Evet** (`F0md` probe + doğrudan mod yazımı) | **Evet** (`SensorsList` M6 anahtarları) | **Evet** (`FS! `, `fpe2`, `sp78`) |
| **`MacFanControl`** | Evet | Evet (`Ftst` + 3 sn bekleme + 300×100ms retry) | Evet (`F%dmd` ilk deneniyor, donanımda test edilmemiş) | Dinamik `T*` keşfi ile | Evet (`FS! `, `fpe2`, test edilmemiş) |
| **`macos-fan-control`** | Evet | **Kısmi:** M4 `F0Mn` salt-okunur fallback'i var ama **`Ftst` hiç yazılmıyor** | Sadece `F%dMd` (`F%dmd` yok) | Brute-force `Tp`/`Tg`/`Tm` | Kısmi (`F%dMn` floor çalışır, `FS! ` yok) |
| **`FanControl`** | Evet (M2 Pro `Mac14,9` doğrulanmış) | **Kritik Eksik:** `Ftst` desteklenmiyor ve helper allowlist'inde **bilinçli olarak engelli** | **Eksik** (`F%dmd` yok, sadece `F%dMd`) | Dinamik `T*` keşfi | **Engelli** (`unsupportedPlatform`) |

**Kritik Sonuç:** `kinginu/FanControl`'ün mimarisi ne kadar temiz olursa olsun, `Ftst` anahtarını engellediği ve `F%dmd` desteklemediği için **M4 (`Mac16,10`) ve M5+ üzerinde doğrudan kullanılamaz**. Donanım devralma (handoff) protokolü mutlaka `macfanpro`'nun M4/M5 bulgularını temel almalıdır.

---

### 3.3. Sensör Keşfi ve Veri Tipi Çözümleme

| Proje | Keşif Yöntemi | Desteklenen SMC Veri Tipleri | Endianness / Hata Notları | Gürültü / Bozuk Okuma Filtresi |
| :--- | :--- | :--- | :--- | :--- |
| **`FanControl`** | Hibrit: `#KEY` dinamik tarama (önbellekli) + `SensorCatalog` + sanal agregatlar (`agg:cpu`, `agg:gpu`) | **En kapsamlı:** `flt `, `ioft`, tüm `fpXY`/`spXY`, `ui8/16/32/64`, `si8/16/32/64`, `flag`, `ch8*` | `flt `/`ioft` LE; `fp`/`sp`/`ui`/`si` BE; tam boyut ve NaN kontrolü | `TemperatureSampleFilter`: die sensörleri `< 10 °C` ise 5 tura kadar son geçerli değer, sonra grup içi en sıcak sensör (fail-hot); `-20...130 °C` |
| **`macfan`** | Hibrit: `#KEY` dinamik tarama + wildcard `SensorCatalog` + eksik kategorilerde IOHID | `flt `, `fpXY`, `spXY`, `ui8/16/32`, `si8/16`, `char` (`ioft` yok) | `flt ` LE; `fp`/`sp`/`ui`/`si` BE; strict boyut kontrolü | `5 < °C < 130`, `Ta0?` ve HID `tcal` hariç |
| **`macfanpro`** | Hibrit: 58 statik anahtar + 100 ms bütçeli `SMCKeyInventory` önbelleği (yoksa atla) | Yalnızca `flt `, `ioft`, `ui8 ` (`sp78`/`fpe2` yok; `size` üzerinden karar verir) | `flt ` ve `ioft` LE (`16.16` fixed-point) | `0 < °C < 150`, die `< 10 °C` ret, IOHID ile pil anahtarı eleme |
| **`stats`** | Hibrit: `#KEY` + platform etiketli statik `SensorsList` + opsiyonel IOHID + `IOReport` | `flt `, `fpe2`, `sp*`, `ui8/16/32`, `{fds` (`fp2e` eksik, `flag` yok) | **Hata:** `sp*` işaretli tipleri işaretsiz (`UInt16`) çözer — negatif değerler devasa pozitif çıkar | Init: `0 < °C <= 110`; poll: CPU `< 10 || > 120` eski değeri korur |
| **`MacFanControl`** | %100 dinamik `#KEY` + `'T'` öneki (isim haritası yok) | `flt `, `fpe2`, `sp78`, `ui8/16/32` | `flt ` LE; `fpe2`/`sp78`/`ui*` BE | `15.0...115.0 °C`; geçersiz okuma önbellekte tutulmaz |
| **`macos-fan-control`** | `#KEY` yok; 620 anahtar brute-force (`Tp`/`Tg`/`Tm` × 62) + 6 Intel anahtarı | `flt `, `sp78`, `fp1f/4c/5b/6a/79/88/e2`, `ui8/16/32`, `si8/16` | `flt ` LE; diğerleri BE | `5.0 < °C < 125.0`, `TCMz` hariç, `isfinite` |

---

### 3.4. Fan Kontrolü ve macOS Otomatik Kontrolüne Dönüş

| Proje | Kontrol Algoritması | Histerezis / Slew / Dwell | Acil Termal Güvenlik (Failsafe) | Otomatiğe Dönüş Sırası |
| :--- | :--- | :--- | :--- | :--- |
| **`FanControl`** | Otomatik, Sabit, Lineer veya **PCHIP monoton kübik eğri** | Asimetrik EMA (3s ↑ / 25s ↓), 150 RPM deadband, 10s aşağı dwell, 500 RPM/poll slew | **95 °C** (`90 °C` histerezis) → tüm fanlar Max; sensör kaybında fail-hot (`maxRPM`) | Önce `F<n>Md = 0` (2× retry); idle'da `F<n>Tg = 0` yazmaz (fanı durdurmamak için). *`Ftst` yok.* |
| **`macfanpro`** | 5 profil (easeIn, lineer, S-eğri + dT/dt, kalibrasyon) | ≥5 °C deadband, 4–8s sustained trigger, rampUp/rampDown limit, 5s `FanOffGate` | **Çift katmanlı 95 °C (`90 °C`):** Hem istemcide hem **root daemon içinde bağımsız `ThermalFloor`** | `F%dMd/md = 0` → `F%dTg = 0` → `Ftst = 0` → **taze readback ile mod `0` veya `3` doğrulaması** |
| **`macfan`** | Otomatik, Parçalı-Lineer Eğri (2–16 nokta), Sabit, Max | Anında artış, düşüşte %2 deadband + maks %4/s azaltma | Kategori bazlı: CPU/GPU ≥100 °C, Batarya ≥55 °C, SSD ≥75 °C, RAM ≥85 °C (5 °C histerezis) → macOS kontrolüne dönüş | `F%dMd/md = 0` (readback doğrulamalı) veya `FS! ` bit temizle → tüm fanlar auto ise `Ftst = 0` |
| **`macos-fan-control`** | Kademeli eğri (`step_for`) | Asimetrik EWMA, 5 °C histerezis, 8s ↑ / 30s ↓ dwell, 200 ↑ / 120 ↓ RPM/s slew | Ham pik **≥ 98 °C** (EWMA/dwell/slew bypass → Max); 3 ardışık sensör hatasında otomatik kontrol | `F%dMn` (yazılabilirse) + `F%dMd = 0` (readback onaylı). Taban hızda `F%dMd = 0` bırakır |
| **`MacFanControl`** | Parçalı-lineer eğri | **Yok** (sadece `< 1 RPM` deadband) | **Yok!** Sensörler okunamazsa eğri durur ama fanlar son manuel RPM'de kalır | `F%dMd/md = 0` (veya `FS! `) → `F%dTg = 0` → manuel fan kalmadıysa `Ftst = 0` |
| **`stats`** | Sadece sabit manuel RPM / Off / Turbo (eğri yok) | Yok | Yok | `F%dMd/md = 0` + `F%dTg = 0`; tüm fanlar auto olunca ayrı `resetFanControl()` ile `Ftst = 0` |

---

### 3.5. Root Helper Güvenliği ve Yetkilendirme

| Proje | Yetkilendirme Mekanizması | IPC Protokolü | İstemci Doğrulama | Saldırı Yüzeyi / Güvenlik Bulguları |
| :--- | :--- | :--- | :--- | :--- |
| **`FanControl`** | **`SMAppService.daemon`** (dağıtım) / manuel LaunchDaemon | XPC (`NSXPCConnection`), yalnızca düz property-list tipleri | **En güçlü:** Çift yönlü `setCodeSigningRequirement` (Team ID + leaf OU **veya** strict parsed `cdhash` pinning); `SecRequirementCreateWithString` ile fail-closed | Allowlist (`^F[0-9](Tg\|Md)$`, 4 bayt ASCII), donanım `[Mn, Mx]` clamping, tek-sahip oturum. En düşük saldırı yüzeyi. |
| **`macfan`** | **`SMAppService.daemon`** | XPC (yalnızca 3 metod: `protocolVersion`, `setTargetRPM`, `restoreSystemControl`) | `setCodeSigningRequirement` (Team ID varken güçlü; **ad-hoc release'lerde yalnızca `identifier` kontrolüne düşüyor** — `SECURITY.md`'de belgeli zafiyet) | Keyfi SMC yazımı yok, RPM clamping var. Developer ID veya `cdhash` pinning ile kapanır. |
| **`macfanpro`** | Klasik `LaunchDaemon` (`osascript` / `sudo` ile kurulum) | `/var/run/macfanpro.sock` Unix socket (`0600`, `ownerUID`), uzunluk önekli JSON (4 KB limit) | `getpeereid` (`uid == 0 \|\| uid == ownerUID`); **kod imzası / audit token kontrolü yok** | Aynı kullanıcı altındaki herhangi bir süreç socket'e yazabilir (ancak RPM sınırları + root 95 °C `ThermalFloor` + rate limiter + 8 bağlantı limiti donanım hasarını önler). Kurulum tarafı `flock`, symlink reddi ve `codesign --verify` ile çok sağlam. |
| **`stats`** | `SMAppService.daemon` (macOS 13+) / `SMJobBless` (macOS 12) | XPC → helper dışarıdaki `smc` CLI ikilisini `Process()` ile spawn eder | Private KVC `auditToken` → `SecCodeCopyStaticCode` → sertifika eşitliği (`kSecCSDoNotValidateResources`) | **Riskler:** (1) `matchesSelf` ile `task.run()` arası **TOCTOU**; (2) Bundle ID/designated requirement yerine yalnız sertifika kontrolü; (3) `disable-library-validation = true`; (4) Updater'da deprecated `AuthorizationExecuteWithPrivileges` + `/bin/bash`. |
| **`macos-fan-control`** | `LaunchDaemon` + `/etc/sudoers.d/fanctl` (`NOPASSWD: /usr/local/libexec/fanctl-admin`) | `sudo -n fanctl-admin <verb>` + `/usr/local/etc/fanctl.conf` | Yalnızca `%admin` grubu | **Kritik Risk:** Homebrew kullanan Mac'lerde `/usr/local/libexec` ve `/usr/local/bin` kullanıcı yazılabilir olabilir → ikili değiştirme ile şifresiz root yetki yükseltme. Ayrıca `setconf` boyut/aralık doğrulaması zayıf (`critical_temp = 9999` kabul edilir). |
| **`MacFanControl`** | Yetki ayrımı yok; tüm TUI `sudo` ile root çalışır | Yok | Yok | Tüm `ratatui`/`crossterm` TUI root (`uid 0`); `persist.rs` symlink/`O_NOFOLLOW` olmadan root olarak kullanıcı dizinine yazıp `chown` yapıyor; `Command::new("sysctl")` PATH araması yapıyor. |

---

### 3.6. Crash, Kill, Sleep ve Wake Senaryoları

| Proje | İstemci Crash / `SIGKILL` | Helper `SIGTERM` / `SIGKILL` | Uyku (`Sleep`) | Uyanma (`Wake`) |
| :--- | :--- | :--- | :--- | :--- |
| **`FanControl`** | XPC `invalidationHandler` anında `F<n>Md=0` + **5 sn `kill(pid,0)` watchdog** | `SIGTERM`/`SIGINT` → `SessionRegistry.shutdown()` → restore. `SIGKILL` sonrası app açılışta orphan tespit eder | **Helper-side `IORegisterForSystemPower`:** `kIOMessageSystemWillSleep` → fanları SMC'ye devreder, `IOAllowPowerChange`. App poll yazımını duraklatır (30s timeout) | Helper `[0, 1, 3]s` ve App `[0, 2, 5]s` aralıklarla aktif profili/hedefi yeniden uygular |
| **`macfanpro`** | **15 sn heartbeat watchdog** (5s aralıkla `.heartbeat` beklenir; gelmezse `resetAuto()`; 95°C aktifse soğuyana kadar Max tutar) | `SIGTERM` → `smcLock` altında restore. **`SIGKILL` sonrası `launchd` yeniden başlatır ve `StartupFanReconcile` fanları auto'ya alır!** | Helper `IORegisterForSystemPower` (`IOAllowPowerChange`); uykuda fanları bırakmaz, uyanmada tazeler | 2.0s sonra SMC envanterini geçersiz kılar ve aktif hold'u yeniden uygular |
| **`macfan`** | XPC `invalidationHandler` (açık bağlantı `0` olunca) + **20 sn watchdog** (5s tick, hata olursa yeniden dener) | `SIGTERM` → senkron restore | Yalnızca App-side `NSWorkspace.willSleepNotification` (async `suspend()` → restore; `IOAllowPowerChange` ile uyku bekletme yok) | App `didWakeNotification` → `resume()` + `refreshNow()` |
| **`macos-fan-control`** | Daemon bağımsız çalışır; GUI kapansa da daemon kontrolü sürdürür | `SIGTERM`/`SIGINT` → `fanset_release` (`ExitTimeOut=10`); `SIGKILL` sonrası `KeepAlive` yeniden başlatır | **Yok** (uyku öncesi bırakma yok) | **Hata:** `CLOCK_MONOTONIC` gap `> 60` kullanır ama Darwin'de `CLOCK_MONOTONIC` uykuda durur → uyku algılanmaz |
| **`MacFanControl`** | `Ctrl-C` / unwind panic → `Worker::drop` restore; **`SIGTERM`/`SIGHUP`/`SIGKILL` fanları manuelde kilitli bırakır** | Helper yok | Yok | 2 sn timeout ile pasif `reassert()` (firmware resetlediyse yeniden yazar) |
| **`stats`** | **Kritik Eksik:** Helper'da watchdog yok, `invalidationHandler` fanları sıfırlamaz → crash/kill sonrası fanlar manuelde ve `Ftst=1` kilitli kalır | `SIGTERM` handler yok | App `NSWorkspace.willSleepNotification` → `setFanMode(0)` (`Ftst` temizlemez) | App `didWakeNotification` → 3 sn sonra eski hızı yazar + HID reset |

---

### 3.7. CPU ve RAM Tüketimi Mimarisi

- **En düşük kaynak tüketimi desenleri:**
  - **`alvinmr/macfan`**: `WhileVisibleModifier` (`NSWindow.didChangeOcclusionStateNotification`) ile pencere/popover gizliyken SwiftUI yeniden çizimini tamamen durdurur (`displayRevision` artmaz); `ActivityMonitor` yalnızca izleyen görünüm varken çalışır; `RingBuffer` sabit bellekli (300 ham + 360 10sn ortalama).
  - **`kinginu/FanControl`**: Tek `.utility` QoS custom-executor Swift actor (`FanControlPoller`), 2s AC / **10s batarya** (`PollingIntervalPolicy`), gizliyken duraklama/yavaşlama, `TemperatureHistory` sabit halka tampon (~0.5 MB üst sınır), helper talep üzerine (`RunAtLoad = false`, `ProcessType = Adaptive`) çalışır.
  - **`exelban/stats`**: %100 AppKit menü çubuğu (düşük RAM), lazy popup oluşturma/yıkma; ancak gömülü LevelDB (`libleveldb.a`), modül başına çoklu serial queue ve her fan komutunda yeni `smc` süreci spawn etme maliyeti vardır.
- **Kaçınılması gereken tüketim tuzakları:**
  - **`macfanpro`**: Menü çubuğu uygulaması `Silent` moddayken bile **10 Hz (100 ms)** SMC taraması ve 2 saniyede bir `sysctl(KERN_PROC_ALL)` çalıştırır (gereksiz uyanma/CPU yükü).
  - **`macos-fan-control`**: Menü çubuğu uygulaması her 3 saniyede bir yeni `/usr/local/bin/fanctl -j status` süreci başlatır ve her çalıştırmada **~620 SMC anahtarını sıfırdan brute-force tarar**.
  - **`MacFanControl`**: TUI döngüsü boşta bile 100 ms'de bir (~10 FPS) terminali yeniden çizer.

---

### 3.8. Kod Kalitesi, Test Kapsamı ve Bağımlılıklar

1. **`kinginu/FanControl` (En Yüksek Kod Kalitesi & Test):** Swift 6.0 strict concurrency, sıfır harici bağımlılık, 587 test (in-memory SMC fake, uçtan uca anonim XPC testleri, Mac14,9 donanım fixture'ları), tertemiz katmanlı SwiftPM modülleri. *Not:* `Package.swift` hedefi `.macOS("26.0")` olarak ayarlı (macOS 15'e düşürmek kolay).
2. **`macfanpro/macfanpro` (En İyi Donanım & Güvenilirlik Testleri):** Core/App sıfır bağımlılık, 182 `@Test` (30 dosya), saf karar tipleri (`FanHandoff`, `ThermalFloor`, `StartupFanReconcile`, `RateLimiter`, `PeerAuthorizer`, `SMCKeyInventory`) I/O'dan ayrıştırılmış.
3. **`alvinmr/macfan` (Modern Swift 6.2 & Temiz Domain):** Core/SMC/Helper sıfır bağımlılık, 149 `@Test`, `FakeSMC` ve `FakeCommander` ile yarış koşulu (async `suspend()` race) testleri dahil.
4. **`exelban/stats`:** Olgun ama büyük monolitik `Kit` bağımlılığı; 127 testin ~97'si `SMC/smc.swift` üzerinde (Python script ile derleme-zamanı mock), ancak `SensorsReader`, `IOReport`, `Helper` XPC ve sleep/wake hiç test edilmemiş.
5. **`raminsharifi/MacFanControl`:** Temiz ve okunaklı Rust (~2.800 satır, yalnızca 7 `unsafe` blok), ama sadece 14 birim testi var (`fan.rs` ve `control.rs` için mock/test yok).
6. **`beomwookang/macos-fan-control`:** Temiz C11 kodu ama **C tarafında %0 test kapsamı** (`smc.c` ve `fanctl.c` test edilmemiş).

---

### 3.9. Lisans Uyumluluğu

İncelenen **6 projenin tamamı MIT Lisansı** altındadır. Açık kaynak (MIT/Apache-2.0) veya ticari yeni bir projede telif/lisans bildirimini korumak koşuluyla tamamen uyumludur.
- **Dikkat edilecek tek alt-bileşen:** `exelban/stats` içindeki `Modules/Sensors/bridge.h:11` yorumunda `yujitach/MenuMeters` (GPL-2.0) anılmaktadır; bu dosya yalnızca Apple'ın herkese açık/private IOKit/IOReport C başlık imzalarını içerdiği için kendi temiz C başlığımızı sıfırdan yazmak lisans hijyeni açısından en doğru yaklaşımdır. `stats`'taki `libleveldb.a` (BSD-3-Clause) zaten gereksizdir.

---

### 3.10. Gereksiz Ağ Bağlantıları, Telemetri ve Güncelleme Servisleri

| Proje | Telemetri / Analitik | Otomatik Güncelleme | Diğer Ağ Çağrıları | Değerlendirme |
| :--- | :--- | :--- | :--- | :--- |
| **`FanControl`** | **Yok** | **Yok** | **Yok** | Tamamen çevrimdışı (En temiz) |
| **`MacFanControl`** | **Yok** | **Yok** | **Yok** | Tamamen çevrimdışı (En temiz) |
| **`macos-fan-control`** | **Yok** | **Yok** | **Yok** | Tamamen çevrimdışı (En temiz) |
| **`macfan`** | **Yok** | **Sparkle** (`appcast.xml`, 24 saatte bir, EdDSA imzalı, kapatılabilir) | Yok (yalnızca statik GitHub linkleri) | Core/Helper temiz; App'te Sparkle var |
| **`macfanpro`** | **Yok** | **Otomatik `HEAD` isteği** (`UpdateChecker.swift`, her 6 saatte bir `github.com/macfanpro/macfanpro/releases/latest`, UI'da kapatma seçeneği yok) | Kullanıcı tetiklemeli `curl` güncelleme betiği | Daemon/CLI temiz; App'te 6 saatlik ağ isteği var |
| **`stats`** | **`SystemStats` bulut servisi** (`api/oauth/broker.system-stats.com`, kalıcı `remote_id` / eski `telemetry_id` UUID; gönderim OAuth gerektirir) | **Varsayılan aktif sessiz güncelleyici** (`api.mac-stats.com/release/latest?macOS=...` + GitHub fallback + root bash betiği) | `ip.mac-stats.com`, `google.com`, `NSAllowsArbitraryLoads = true`, bağış/destek bildirimleri | **Gereksiz ağ yüzeyi yüksek; olduğu gibi alınmamalı** |

---

### 3.11. Yeniden Kullanılabilecek Bağımsız Modüller

Hiçbir projeyi tek başına fork etmek en iyi sonucu vermiyor; ancak aşağıdaki **bağımsız modüller ve tasarımlar** MIT lisansı altında doğrudan referans/temel alınabilir:

| Kaynak Proje | Modül / Dosya | Neden Değerli? | Kullanım Notu / Gerekli İyileştirme |
| :--- | :--- | :--- | :--- |
| **`kinginu/FanControl`** | `FanControlCore` (`SMCCodec`, `TemperatureSampleFilter`, `TemperatureSmoother`, `FanCurve+PCHIP`, `FanTargetStabilizer`, `PollingIntervalPolicy`) | Sıfır bağımlılık, Swift 6, 587 test, en eksiksiz SMC codec ve kararlı kontrol boru hattı | `macOS 14/15` uyumu için gerekirse `Mutex`→`OSAllocatedUnfairLock` uyarlaması |
| **`kinginu/FanControl`** | `FanControlSMC` (`SMCConnection`, `SMCClient`, `SMCParamStruct`) | Thread-safe (`Mutex`), 80B doğrulamalı, `outputSize` kontrollü, test edilebilir `SMCTransport` | Doğrudan temel alınabilir |
| **`kinginu/FanControl`** | `FanControlXPC` (`CodeSigningRequirement`, `PowerTransitionPolicy`, `SessionRegistry`) | Çift yönlü XPC imza doğrulaması (Team ID + strict `cdhash`), `IORegisterForSystemPower` uyku/uyanma | Allowlist'e `Ftst` ve `F[0-9]md` (M5+) desteği eklenmeli |
| **`macfanpro/macfanpro`** | `FanHandoff`, `ThermalFloor`, `StartupFanReconcile`, `SMCKeyInventory`, `SMCSensorFilter` | **M4/M5/M6 gerçek donanım uyumluluğu** (20s devralma, M4 release doğrulaması, 95°C root failsafe, `SIGKILL` açılış temizliği, M4 Max pil-GPU filtresi) | XPC helper içine entegre edilmeli (Unix socket yerine) |
| **`alvinmr/macfan`** | `CompositeSensorProvider` (SMC+IOHID), `WhileVisibleModifier` (UI occlusion gate), `HistoryStore` (`RingBuffer`) | Apple Silicon SSD/NAND sensör tamamlama ve gizli pencerede sıfır SwiftUI çizim yükü | `CPrivateIOKit` yerine `dlopen`/`dlsym` tercih edilerek ABI kırılganlığı azaltılabilir |
| **`exelban/stats`** | `Modules/Sensors/values.swift` (M1–M6 sensör anahtar haritası) ve `IOReport` `"Energy Model"` okuma mantığı | En güncel M1–M6 + Intel sensör isimlendirmesi ve Watt bazlı güç tüketimi referansı | `Kit` bağımlılıklarından arındırılıp saf veri tablolarına dönüştürülmeli; `sp*` signed hatası alınmamalı |

---

## 4. Genel Karşılaştırma Puanlaması (Öznel Olmayan Teknik Kriterler)

| Kriter | `FanControl` | `macfanpro` | `macfan` | `stats` | `MacFanControl` | `macos-fan-control` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **SMC & Codec Kalitesi** | ★★★★★ | ★★★☆☆ | ★★★★★ | ★★★☆☆ | ★★★★☆ | ★★★★☆ |
| **M4 / M5+ Uyumluluğu** | ★★☆☆☆ | ★★★★★ | ★★★★☆ | ★★★★★ | ★★★★☆ | ★★★☆☆ |
| **Helper Güvenliği** | ★★★★★ | ★★★☆☆ | ★★★★☆ | ★★☆☆☆ | ★☆☆☆☆ | ★★☆☆☆ |
| **Crash / Kill / Sleep Dayanıklılığı** | ★★★★★ | ★★★★★ | ★★★★☆ | ★☆☆☆☆ | ★★☆☆☆ | ★★★☆☆ |
| **CPU / RAM Verimliliği** | ★★★★★ | ★★★☆☆ | ★★★★★ | ★★★☆☆ | ★★★★☆ | ★★☆☆☆ |
| **Test Kapsamı & Sürdürülebilirlik** | ★★★★★ | ★★★★★ | ★★★★☆ | ★★★☆☆ | ★★☆☆☆ | ★★☆☆☆ |
| **Ağ / Telemetri Temizliği** | ★★★★★ | ★★★★☆ | ★★★★☆ | ★★☆☆☆ | ★★★★★ | ★★★★★ |

**Özet Çıkarım:**
- **Mimari, XPC güvenliği, Swift 6 kalitesi ve kontrol matematiği** açısından açık ara en güçlü temel **`kinginu/FanControl`**'dür.
- **M4 (`Mac16,10`) ve M5+ gerçek donanım devralma, root-seviyesi 95 °C `ThermalFloor` ve `SIGKILL` sonrası toparlanma** açısından en olgun mühendislik **`macfanpro/macfanpro`**'dadır.
- **UI güç verimliliği (occlusion gating) ve SMC+IOHID hibrit sensör keşfi** açısından **`alvinmr/macfan`** en temiz çözümleri sunar.
- **`IOReport` güç ölçümü ve M1–M6 sensör isimlendirme kataloğu** açısından **`exelban/stats`** referans alınmalıdır.

Bu bulgulara dayanan önerilen nihai uygulama mimarisi [ARCHITECTURE.md](ARCHITECTURE.md) dosyasında detaylandırılmıştır.
