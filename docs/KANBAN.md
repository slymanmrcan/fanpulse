# Proje Kanban Panosu — macOS Donanım İzleme & Adaptif Fan Kontrolü

Hedef: `Mac16,10` (Apple M4) başta olmak üzere Apple Silicon (ve Intel uyumlu) Mac'ler için **native, hafif, sıfır telemetrili, yük-farkında agresif soğutmalı** açık kaynak uygulama.

> Referanslar: [RESEARCH.md](RESEARCH.md) · [ARCHITECTURE.md](ARCHITECTURE.md)

---

## ✅ Done (Tamamlananlar)

- [x] **`P0-1` Donanım Tespiti (Salt-Okunur):** `Mac16,10` (Mac mini, Apple M4, 10 çekirdek [4P+6E], 16 GB RAM, macOS `27.2.1`).
- [x] **`P0-2` Karşılaştırmalı Kaynak Kod Araştırması:** 6 açık kaynak repo (`stats`, `macfan`, `MacFanControl`, `macfanpro`, `macos-fan-control`, `FanControl`) 11 teknik başlıkta incelendi → `RESEARCH.md`.
- [x] **`P0-3` Mimari & Proaktif Kontrol Tasarımı:** Swift 6 / sıfır bağımlılık / XPC + root `ThermalFloor` + yük-farkında `Aggressive / Build` profili tasarlandı → `ARCHITECTURE.md`.
- [x] **`P1-1` SwiftPM Proje İskeleti:** `Package.swift` (Swift 6 strict concurrency, 0 harici bağımlılık) ve `CHardwarePrivate` (80 bayt `_Static_assert` `SMCParamStruct` + `dlopen` IOHID sarmalayıcısı).
- [x] **`P1-2` `HardwareSMC` Modülü:** `Mutex` korumalı salt-okunur `SMCConnection`, `SMCClient`, 100 ms bütçeli `SMCKeyInventory`, tam `SMCCodec` (`flt`, `ioft`, işaretli düzeltmeli `spXY`, `fpXY`, `ui*`, `{fds`) ve `InMemorySMCTransport`.
- [x] **`P1-3` `HardwareSensors` Modülü:** `#KEY` dinamik tarama + M1–M6 sensör kataloğu + `< 10 °C` M4 die filtresi + IOHID pil-GPU çakışma filtresi ve eksik SSD/NAND tamamlama.
- [x] **`P1-4` `LoadSampler` Modülü:** Mikrosaniyelik CPU % (`host_statistics`) + GPU % (`IOAccelerator`) okuyucu.
- [x] **`P1-5` Salt-Okunur `probe` CLI & M4 Canlı Doğrulama:** `Mac16,10` üzerinde 1369 SMC anahtarı (~9 ms), 157 geçerli sensör, `FNum=1`/`F0Ac=1001 RPM`/`F0Mn=1000`/`F0Mx=4900`/`F0Md=0`/`Ftst=absent` ve canlı CPU/GPU yükü doğrulandı; 14/14 birim testi geçti.
- [x] **`P2-1` Hibrit Kontrol Boru Hattı:** `ThermalControlCore` içinde `SensorAggregator`, asimetrik EMA `TemperatureSmoother` (1.5s ↑ / 20s ↓), Lineer & Fritsch–Carlson PCHIP `FanCurve`, 4 sn sustain + histerezisli `LoadFeedforward` ve $dT/dt$ `ThermalRateEstimator` eklendi.
- [x] **`P2-2` Güvenlik & Stabilizer:** `SafetyPolicy` (CPU/GPU 95 °C acil Max / 90 °C histerezis, pil 55 °C, SSD 75 °C, 3 sensör kaybında auto fallback) ve `FanTargetStabilizer` (yükselişte 0s dwell + hızlı slew, düşüşte 12–15s cooldown + 150 RPM deadband + acil bypass) tamamlandı.
- [x] **`P2-3` `FanHandoff` Durum Makinesi:** `HardwareSMC` yazma desteği + `InMemorySMCTransport` interceptor eklendi; M1–M4 (`F%dMd` + `Ftst` 500 ms settle + 20s paylaşımlı bütçe + `Ftst=0` sonrası mod `0`/`3` readback doğrulaması + `releasePending` yeniden deneme), M5 (`F%dmd`), Intel (`FS! `) ve kısmi hata rollback'i gerçeklendi (`F%dTg=0` yazımı yok).
- [x] **`P2-4` Profiller & Simülasyon Testleri:** `Silent`, `Balanced`, `Aggressive / Build`, `Custom` profilleri, `ThermalControlEngine` ve 4.5 dk M4 build / 3s spike filtresi / 15s cooldown / 96 °C acil / sensör kopma / M4 yavaş devralma simülasyonları yazıldı; 27/27 test (14 Faz 1 + 13 Faz 2) geçti.
- [x] **`P3-1` `HelperXPC` Protokolü & İmza Doğrulama:** Düz property-list XPC arayüzü (`protocolVersion`, `setFanTargets`, `heartbeat`, `restoreAutomatic`, `getHelperState`), `HelperXPCClient`, `HelperDaemonService` (`SMAppService.daemon`) ve fail-closed `CodeSigningPolicy` (Developer ID Team ID + strict 40-hex `cdhash` pinning; `or`/enjeksiyon ve identifier-only reddi) tamamlandı.
- [x] **`P3-2` `FanControlHelper` Daemon:** `FanControlHelperCore` + `fan-control-helper` root daemon (`RunAtLoad = false`, `ProcessType = Adaptive`), in-process `HardwareSMC`, tek-sahip `SessionRegistry`, `HelperXPCServer` `invalidationHandler` ve 15 sn heartbeat watchdog gerçeklendi.
- [x] **`P3-3` Root `ThermalFloor` & Sinyal Dayanıklılığı:** Bağımsız root `RootThermalFloor` (hold yokken 0 SMC okuması, ≥ 95 °C acil Max RPM, < 90 °C geri yükleme/auto), `SignalGuard` (`SIGTERM`/`SIGINT` temiz dönüş) ve `SIGKILL` sonrası `StartupFanReconcile` tamamlandı.
- [x] **`P3-4` Uyku/Uyanma & XPC Testleri:** `SystemPowerObserver` (`IORegisterForSystemPower`: `WillSleep` → auto + `IOAllowPowerChange`, `DidWake` → önbellek temizliği + `[0, 1, 3]s` reapply) ve 12 uçtan uca anonim XPC güvenlik/crash/watchdog/ThermalFloor/sleep-wake testi yazıldı; toplam 39/39 test (0 uyarı) geçti.
- [x] **`P4-1` `MonitorApp` İskeleti:** `MonitorAppCore` + `monitor-app` (AppKit `NSStatusItem` yalnızca değişince güncellenen başlık + `.accessory` menü çubuğu politikası + SwiftUI `@Observable` popover + `NSWindow.didChangeOcclusionStateNotification` tabanlı `WhileVisibleModifier` + 3 sn zaman aşımlı temiz çıkış `applicationShouldTerminate`).
- [x] **`P4-2` Güç Verimliliği & Geçmiş:** `PollingIntervalPolicy` (`2s` AC / `10s` batarya `IOPSCopyPowerSourcesInfo` / Silent+kapalı+metriksiz tam duraklama + popover kapalıyken hafif die-only SMC tarama), sabit bellekli `RingBuffer` & `ThermalHistoryStore` (`< 0.5 MB` tavan, canlıda `84 KB`) ve yerel SwiftUI `Canvas` canlı sparkline grafikleri.
- [x] **`P4-3` Kontrol Arayüzü:** Tek tık profil seçici (`Silent`, `Balanced`, `Aggressive / Build`, `Custom`, `Manual` RPM kaydırıcı), sürüklenebilir PCHIP/Lineer `FanCurveEditorView` + yük ön-besleme / `dT/dt` / soğuma editörü ve `SMAppService.daemon` `HelperStatusView` paneli tamamlandı.
- [x] **`P4-4` Gerçek Donanım Doğrulaması (`Mac16,10`) & Testler:** Release `monitor-app` boşta **`%0.140` CPU**, **`7.67 MB` RSS** ve **`84.0 KB` RingBuffer** ile bütçenin (`< %0.3 CPU`, `< 25 MB RAM`, `< 512 KB`) çok altında doğrulandı; gerçek `swift build -c release` yükünde macOS otomatiği fanı `1000 RPM`'de tutarken (`87.7 °C` pik) `Aggressive / Build` profili hedefi anında `4218 → 4900 RPM`'e çekip 15 sn soğuma beklemesini korudu; 46/46 test geçti.
- [x] **`P5-1` `.app` Paketleme, İmzalama & `Makefile`:** `scripts/bundle-app.sh` (`MonitorApp.app` + `Contents/Library/LaunchDaemons/FanControlHelper` + `com.machardvare.FanControlHelper.plist` + ad-hoc `--pin-enclosing-app` veya Developer ID `--team-id` çift yönlü imza pinning + `codesign --verify --deep --strict`) ve kök [Makefile](../Makefile) (`make test`, `make app`, `make install`, `make run`, `make probe`, `make clean`) eklendi.
- [x] **`P5-2` Güvenlik & Fail-Safe Sertleştirme:**
  - `SMCClient.isAllowedWriteKey`: Yalnızca fan kontrol anahtarlarına (`Ftst`, `FS! `, `F[0-9]Md`, `F[0-9]md`, `F[0-9]Tg`) yazma izni veren sabit allowlist.
  - `RootThermalFloor`: 3 ardışık `nil` okumada `.sensorFaultFallbackToAuto` ile %100 kilidini kaldırıp macOS Auto'ya düşme + root daemon içinde `lightweight: true` die-only sensör okuma.
  - `SafetyPolicy`: Batarya/SSD sensörü 3 ardışık tick kaybolursa acil latch'i temizleme (takılı kalmayı önleme).
  - `FanHandoff` & `HelperController`: `shouldAbort` + `hardwareLock` / `abortTakeover` ile uyku (`WillSleep`) veya kapanmada (`SIGTERM`) 20 sn'lik devralma kilidini beklemeden anında iptal ve `Ftst = 0` rollback.
  - `HardwarePoller`: Aktif fan kontrolü açıkken pilde/uzun aralıkta polling'i `<= heartbeatIntervalSeconds` (5 sn) ile sınırlayarak 15 sn watchdog'a karşı ≥ 3× güvenlik payı.
  - 5 yeni güvenlik regresyon testi eklendi; toplam **51/51 birim testi** (0 uyarı) geçti ve güncel `dist/MonitorApp.app` build edildi.

---

## 🚧 In Progress (Şu An Üzerinde Çalışılan)

*(Tüm planlanan fazlar ve güvenlik sertleştirmeleri tamamlandı)*

---

## 📦 Backlog

*(İsteğe bağlı: Apple Developer ID sertifikası ile noter onaylı / notarized dağıtım paketi oluşturma — `MACHARDVARE_SIGN_IDENTITY` ve `MACHARDVARE_TEAM_ID` ortam değişkenleriyle `make app`)*
