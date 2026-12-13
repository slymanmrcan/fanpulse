# FanPulse güvenlik düzeltmeleri

12 Aralık 2026 · Yerel macOS derlemesi · Yayınlanmamış değişiklikler

İlk incelemede yedi hata sanal donanımla yeniden üretildi. Aşağıdaki **Düzeltildi** durumu, kaynak kodun ve ilgili testlerin sonucunu gösterir. Çalışan uygulamaya ve sistemdeki ayrıcalıklı servise kurulum yapılmadı.

| Bulgu | Durum | Kodda değişen davranış | Doğrulama |
| --- | --- | --- | --- |
| Acil devir komutu başarısız olunca koruma etkin görünüyordu | Düzeltildi | [HelperController](../Sources/FanControlHelperCore/HelperController.swift) komut başarılı olana kadar etkinlik bildirmez. Sıcaklık 95 °C eşiğini geçtikten sonra 90 °C altına düşene kadar başarısız komutu yeniden dener. | `auditEmergencyRetry` |
| Donanım okunamadığında otomatik moda dönüş başarılı sayılıyordu | Düzeltildi | [FanHandoff.release](../Sources/ThermalControlCore/FanHandoff.swift) son bilinen fanları korur. Eksik veya geçersiz fan sayısında yeniden deneme bekler. | `auditCapabilities` |
| Fan modu değişse de kontrol kilidi açık kalabiliyordu | Düzeltildi | [FanHandoff](../Sources/ThermalControlCore/FanHandoff.swift) mevcutsa `Ftst` değerinin sıfır olduğunu ve fan modlarını geri okur. [Durum paneli](../Sources/MonitorApp/HelperStatusView.swift) bekleyen doğrulamayı gösterir. | `auditFtst` |
| Geçersiz azami devir düşük bir hedefe dönüşebiliyordu | Düzeltildi | [Uygulama](../Sources/MonitorAppCore/HardwarePoller.swift) geçersiz sınırlarla hedef üretmez ve aktif kontrolü bırakmayı dener. [Servis](../Sources/ThermalControlCore/FanHandoff.swift) ayrıca sınırları kontrol eder ve tahmini bir maksimum kullanmaz. | `auditInvalidBounds`, `auditHelperBounds` |
| Fan kaybolduğunda eski manuel oturum yenileniyordu | Düzeltildi | [HardwarePoller](../Sources/MonitorAppCore/HardwarePoller.swift) oturumu yenilemeyi keser, otomatik moda dönüş ister ve sensörleri yeniden tarar. | `auditFanLoss` |
| Açılışta geçici okuma hatası manuel fanı gözden kaçırabiliyordu | Düzeltildi | [StartupFanReconcile](../Sources/FanControlHelperCore/StartupFanReconcile.swift) eksik okumayı bildirir. Servis yeni hedefleri bekletir ve sonraki denetimde tekrar kontrol eder. | `auditStartup` |
| Servis yanıt vermese bile istenen devir uygulanmış görünüyordu | Düzeltildi | [HardwarePoller](../Sources/MonitorAppCore/HardwarePoller.swift) uygulanan hedef alanına yalnızca servisin onayladığı değeri yazar. Fiziksel devir ayrı ölçülür. | `auditUnconfirmedTargets` |
| Yerel root kurucusu yardımcı programı doğrulamıyordu | Düzeltildi | [Kurucu](../scripts/install-helper-dev.sh) özel bir geçici kopyada iki imzayı, uygulama kimliklerini ve paketteki yardımcı program özetini kontrol eder. Doğrulama başarısızsa mevcut servise dokunmaz. | [Paket doğrulama testi](../scripts/test-helper-verification.sh) |

## Ekran kilidi ve gerçek fan devri

**13 Aralık güncellemesi · Kilit geçici olarak kontrolü macOS’a bırakır.** [Uygulama](../Sources/MonitorApp/MonitorAppDelegate.swift) ekran kilidi bildirimini veya kullanıcı oturumunun devreden çıkmasını dinler. [Profil seçimi](../Sources/MonitorApp/MonitorAppState.swift), eğri ve manuel hedefler kayıtlı kalır. Uyanma veya kilit açma bildirimi yalnızca oturum denetimini tetikler. Açılışta ve kilit sonrasında kayıtlı profil ancak oturum etkin ve kilit açıkken uygulanır. Kullanıcının seçtiği Silent da korunur.

Uygulama açılışta ve aktif kontrol sırasında [macOS konsol oturumunu](https://developer.apple.com/documentation/coregraphics/cgsessioncopycurrentdictionary()) da denetler. Kilit için kullanılan [bildirim adı](https://resources.jetbrains.com/storage/products/kotlinconf-2025/may-22/Building%20a%20macOS%20screen%20saver%20with%20Kotlin%20_%20Marton%20Braun.pdf#page=53) ve `CGSSessionScreenIsLocked` alanı belgelenmiş bir macOS garantisi taşımaz. Sadece ekranın kararması kilit olayı sayılmaz.

**Devir sapması kalıcıysa Silent eğrisi dahil tüm hedefler durdurulur.** [HardwarePoller](../Sources/MonitorAppCore/HardwarePoller.swift) her fanın anlık ölçümünü önceki onaylı hedefiyle karşılaştırır. Mutlak fark hem 400 RPM’i hem hedefin %20’sini aşarsa süre başlar. Pozitif hedefte sıfır veya negatif ölçüm de sapma sayılır. Bu eşikler uygulamanın varsayılanlarıdır. Hedef değiştiğinde henüz uygulanmamış yeni değeri eski ölçümle karşılaştırmaz.

Sapma 10 saniye boyunca sürerse uygulama otomatik moda geçiş ister, menü çubuğunda uyarı gösterir ve yerel kayda `fanSpeedMismatch` yazar. Geçerli bir ölçümün tolerans içine dönmesi, uyanma veya 7,5 saniyeden uzun ölçüm arası süreyi sıfırlar. [Canlı sekmesi](../Sources/MonitorApp/PopoverRootView.swift) her fanın hedef ve ölçülen devrini ayrı gösterir. Okunamayan devir sıfır olarak gelebilir. Bu uyarı tek başına mekanik arıza kanıtı değildir.

İki durumda da servis acil soğutma uyguluyorsa mevcut 90 °C altına düşme koşulu korunur. Silent seçimi fiziksel devrin anında değiştiğini göstermez.

## Testler

[Servis testleri](../Tests/HelperXPCTests/HelperXPCTests.swift) ve [uygulama testleri](../Tests/MonitorAppCoreTests/MonitorAppCoreTests.swift) bellek içi donanım kullanır. Yedi hatayı kapsayan sekiz test, `swift test --filter audit` ile ayrı çalıştırılabilir. Mevcut XPC testi de arka plan sorgusunun başlamasını sınırlı süre bekleyecek şekilde düzeltildi.

| Kontrol | Sonuç |
| --- | --- |
| `make build` ve `make test` | Derleme başarılı. Yedi test grubunda 77 test geçti. |
| `make app` | Yerel imzalı `dist/FanPulse.app` oluşturuldu ve imzalar doğrulandı. |
| `./scripts/test-helper-verification.sh` | Geçerli paket kabul edildi. Değiştirilmiş yardımcı program ve yanlış CDHash içeren yeniden imzalanmış paket reddedildi. |

[Kilit testi](../Tests/MonitorAppTests/MonitorAppTests.swift) kaydedilen tercihi ve yeniden açılışı denetler. [Kontrol testleri](../Tests/MonitorAppCoreTests/MonitorAppCoreTests.swift) geç dönen servis yanıtını, geçici ve kalıcı sapmaları, ikinci fanı ve elle yeniden etkinleştirmeyi kapsar.

## Kapsam ve sınırlar

- Gerçek fanlara yazılmadı. Fiziksel fan arızası, ekran kilidi, yüksek sıcaklık ve uyku sırasında servis çökmesi gerçek cihazda denenmedi.
- Otomatik moda dönüşün doğrulanması için donanımın yanıt vermesi gerekir. Yeniden denemeler yardımcı servis çalışırken yapılır.
- Yerel ad-hoc imza, paketi kimin ürettiğini kanıtlamaz. Yalnızca güvenilen kaynaklardan derlenen paketler kurulmalıdır.
- Klasik LaunchDaemon kurulumunda uygulama ve yardımcı program birbirinin imza özetine bağlıdır. Yeni sürümü devreye alırken ikisi birlikte güncellenmelidir.
