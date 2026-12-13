<p align="center">
  <img src="assets/AppIcon-1024.png" alt="FanPulse İkonu" width="112" height="112" />
</p>

<h1 align="center">FanPulse</h1>

<p align="center">
  <strong>macOS için native, ultra hafif, sıfır telemetrili donanım izleme ve yük-farkında adaptif fan kontrol uygulaması.</strong>
</p>

<p align="center">
  <a href="README.md">English</a> · <a href="README.tr.md">Türkçe</a>
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/macOS-15%2B%20(Sequoia)-000000?logo=apple" />
  <img alt="Swift" src="https://img.shields.io/badge/Swift-6.0%20Strict%20Concurrency-F05138?logo=swift&logoColor=white" />
  <img alt="Bağımlılık" src="https://img.shields.io/badge/Bağımlılık-0-2ea44f" />
  <img alt="Lisans" src="https://img.shields.io/badge/Lisans-MIT-blue.svg" />
</p>

---

## Neden FanPulse?

Apple Silicon Mac'ler sessizliği önceliklendirdiği için ağır derleme veya GPU yüklerinde bile çip sıcaklığı 85–90 °C'ye dayanana kadar fanları neredeyse rölantide (`~1000 RPM`) tutabilir.

**FanPulse**, **Swift 6** ile **sıfır harici bağımlılık** kullanılarak sıfırdan geliştirildi:

- **Proaktif, Yük-Farkında Soğutma**: Sürekli CPU/GPU yükünü (`LoadFeedforward`) ve ani sıcaklık artış hızını (`dT/dt`) algılayarak termal kısma (throttling) başlamadan fanı ön-devire alır; asimetrik filtre ve soğuma beklemesi ile gereksiz devir dalgalanmasını önler.
- **Çok Düşük Kaynak Tüketimi**: Apple M4 (`Mac16,10`) üzerinde boşta **%0.14 CPU**, **7.7 MB RAM (RSS)** ve **84 KB** sabit bellekli `RingBuffer` ile doğrulandı; popover kapalıyken sıfır UI yeniden çizimi yapar.
- **Çok Katmanlı Güvenlik & Fail-Safe**: `SMAppService.daemon` yetki ayrımı, sabit SMC yazma izin listesi, fail-closed çift yönlü XPC imza doğrulama, 15 sn heartbeat watchdog ve bağımsız root `ThermalFloor` (≥ 95 °C acil Max RPM).
- **Tamamen Çevrimdışı & Çift Dilli**: Sıfır ağ bağlantısı, sıfır telemetri; macOS sistem dilini otomatik tanır ve uygulama içinden anlık **English / Türkçe** geçişi sunar.

---

## Ekran Görüntüleri

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/live-dark.png" alt="FanPulse Canlı Telemetri" width="270" /><br /><sub><strong>Canlı Telemetri</strong> — Canlı grafikler &amp; sensör özeti</sub></td>
    <td align="center"><img src="docs/screenshots/curve-dark.png" alt="FanPulse Eğri Editörü" width="270" /><br /><sub><strong>Eğri Editörü</strong> — PCHIP / Lineer &amp; yük ön-besleme</sub></td>
    <td align="center"><img src="docs/screenshots/settings-dark.png" alt="FanPulse Ayarlar" width="270" /><br /><sub><strong>Ayarlar</strong> — TR/EN dil seçici, tarama &amp; helper</sub></td>
  </tr>
</table>

---

## Öne Çıkan Özellikler

- **İşlemler** sekmesi, beş saniyede bir kendi hesabında en çok CPU kullanan beş uygulamayı, toplam RAM kullanımını ve her gruptaki en yoğun işlemin PID’sini gösterir. CPU yüzdesi tüm çekirdeklerin toplamına göredir.
  - FanPulse açıkken ekran kilitli olsa da ölçüm sürer. 80 °C ve üzerinde geçen her kesintisiz dönem için en yüksek sıcaklık, saat ve o örnekteki uygulama adları ile CPU payları kaydedilir. Son 20 olay yalnızca `~/Library/Logs/FanPulse/Activity/peaks.json` dosyasında tutulur. Komut satırı ve ortam değişkenleri okunmaz.
  - Bir olayı açarak o sıradaki ilk beş uygulamaya bakabilirsin. Kısa işlemler örnekler arasında bitebilir. Eşzamanlı CPU yükü tek başına ısınmanın nedenini kanıtlamaz.
- **Tek Tıkla 5 Profil**:
  - FanPulse açılışta son seçtiğin profili yükler. Ekran kilitlenince veya kullanıcı değişince fanı geçici olarak macOS’a bırakır. Oturumun yeniden etkinleşip kilit açılınca profil devam eder. Kalıcı devir sapması olursa yeniden profil seçene kadar kontrol macOS’ta kalır.
  - `Silent` — Başlangıçta 70 °C altında fanı macOS yönetir. En sıcak CPU/GPU sensörü 70 °C’ye ulaştığında FanPulse, fanın minimum ve maksimum devri arasındaki aralığın %15’inden başlayarak hedefi doğrusal artırır. 85 °C’de maksimum devri ister. Sıcaklık 67 °C’nin altına düşünce kontrolü macOS’a bırakır. Yardımcı servis hedefi onaylamazsa uyarı gösterir.
  - `Balanced` — Hafif proaktif eğri (62 °C tırmanış, 90 °C %100).
  - `Aggressive / Build` — CPU/GPU yükü 4 sn boyunca > %55 olduğunda ön-devir, 84 °C %100, 15 sn soğuma beklemesi.
  - `Custom` — Sürüklenebilir **PCHIP** veya **Lineer** eğri editörü + yük ön-besleme, `dT/dt` ve soğuma ayarları.
  - `Manual` — Fan başına sabit hedef RPM (root güvenlik tavanı her zaman aktif).
- **Donanım Telemetrisi (`HardwareSMC` + `HardwareSensors`)**:
  - `#KEY` ile dinamik SMC tarama (M4 üzerinde ~9 ms) + M1–M6 ve Intel sensör kataloğu.
  - SSD/NAND için IOHID sıcaklık desteği ve hatalı düşük sensör (`< 10 °C`) filtrelemesi.
- **Salt-Okunur Tanılama CLI (`fanpulse-probe`)**:
  - Root yetkisi gerekmeden SMC anahtarlarını, fanları, sıcaklıkları ve CPU/GPU yükünü inceleme (`--json`, `--summary`, `--version`, `--help`).

---

## Güvenlik ve Fail-Safe Mimarisi

FanPulse, hata sonrasında kontrolü macOS’a devretmeyi dener. Donanım yanıt vermediğinde geçiş doğrulanamayabilir. [Düzeltmeler ve test sonuçları](docs/SAFETY-FIXES.tr.md)

| Katman | Koruma |
| :--- | :--- |
| **SMC Yazma İzin Listesi** | `SMCClient` yalnızca `Ftst`, `FS! `, `F[0-9]Md`, `F[0-9]md` ve `F[0-9]Tg` anahtarlarına yazmaya izin verir. |
| **Çift Yönlü XPC Pinning** | `CodeSigningPolicy` Developer ID Team ID veya sıkı 40-hex `cdhash` eşleşmesi zorunlu kılar (fail-closed). |
| **Heartbeat Watchdog** | Servis, 15 saniyelik zaman aşımını 5 saniyede bir kontrol eder. Acil soğutma ve devam eden devralma dışında süresi dolan oturumu kapatır ve otomatik moda dönüşü doğrulamayı dener. |
| **Root `ThermalFloor`** | FanPulse fanı yönetirken çip 95 °C’ye ulaşırsa bağımsız servis en yüksek devri ister. Sıcaklık 90 °C altına inince bu ek koruma sona erer. Üç ardışık sensör hatasında servis otomatik moda dönüşü dener. |
| **Uyku / Sinyaller** | `WillSleep`, `SIGTERM` ve `SIGINT` anında aktif devralmayı kesip kontrolü macOS'a geri verir. |

Detaylar ve güvenlik açığı bildirimi için [SECURITY.md](SECURITY.md) dosyasına bakın.

---

## Kurulum (Kaynak Koddan Derleme)

### Gereksinimler
- macOS 15 (Sequoia) veya üzeri (Apple Silicon & Intel)
- Xcode 16+ veya Swift 6.0+ araç zinciri

### Derleme & Kurulum

```bash
git clone https://github.com/slymanmrcan/fanpulse.git
cd fanpulse

# Tüm birim testlerini çalıştır (root gerekmez)
make test

# Release derle, ad-hoc imzala ve dist/FanPulse.app paketini oluştur
make app

# Veya doğrudan /Applications/FanPulse.app olarak kur
make install
```

> **İsteğe Bağlı Developer ID İmzalama**:
> ```bash
> FANPULSE_SIGN_IDENTITY="Developer ID Application: Ad Soyad (TEAMID)" \
> FANPULSE_TEAM_ID="TEAMID" \
> make app
> ```

### Salt-Okunur CLI (`fanpulse-probe`)

```bash
# Okunabilir özet + sensör raporu
make probe

# JSON çıktısı (script'ler ve hata bildirimleri için)
make probe-json
```

---

## Dokümantasyon

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Modül mimarisi, XPC protokolü ve kontrol boru hattı
- [DESIGN.md](DESIGN.md) — Görsel tasarım sistemi ve UI iyileştirme rehberi
- [SECURITY.md](SECURITY.md) — Güvenlik mimarisi ve sorumlu bildirim politikası
- [CONTRIBUTING.md](CONTRIBUTING.md) — Katkı ve geliştirme rehberi
- [CHANGELOG.md](CHANGELOG.md) — Sürüm geçmişi

---

## Lisans

[MIT Lisansı](LICENSE) altında yayınlanmıştır.
