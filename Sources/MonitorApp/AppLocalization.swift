import Foundation
import HelperXPC
import MonitorAppCore

/// User-selectable UI language (persisted in UserDefaults; switches live without restart).
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english
    case turkish

    public var id: String { rawValue }

    public enum Resolved: Sendable, Equatable {
        case en
        case tr
    }

    public var resolved: Resolved {
        switch self {
        case .english:
            return .en
        case .turkish:
            return .tr
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            return preferred.hasPrefix("tr") ? .tr : .en
        }
    }
}

/// Centralized EN / TR strings for FanPulse UI.
public struct AppStrings: Sendable {
    public let lang: AppLanguage.Resolved

    public init(_ language: AppLanguage) {
        self.lang = language.resolved
    }

    private func t(_ en: String, _ tr: String) -> String {
        lang == .tr ? tr : en
    }

    // MARK: - Tabs & Language Picker

    public func tabTitle(_ tab: MonitorTab) -> String {
        switch tab {
        case .live: return t("Live", "Canlı")
        case .curve: return t("Curve", "Eğri")
        case .processes: return t("Processes", "İşlemler")
        case .settings: return t("Settings", "Ayarlar")
        }
    }

    var cpuLeaders: String { t("Top CPU users in your account", "Hesabında en çok CPU kullananlar") }
    var appColumn: String { t("Application", "Uygulama") }
    var processNote: String {
        t("CPU is a share of the whole Mac. PID identifies the busiest process in each group.",
          "CPU, Mac’in toplam kapasitesindeki paydır. PID, grupta en çok CPU kullanan işlemi gösterir.")
    }
    var samplingProcesses: String { t("Measuring CPU usage…", "CPU kullanımı ölçülüyor…") }
    var noProcesses: String { t("No readable processes", "İşlem verisi okunamadı") }
    var heatEvents: String { t("Temperature history", "Sıcaklık geçmişi") }
    var noHeatEvents: String { t("No peaks at or above 80 °C yet.", "Henüz 80 °C ve üzerinde bir olay yok.") }
    var localHeatEvents: String {
        t("The last 20 peaks and concurrent CPU usage stay on this Mac.",
          "Son 20 olay ve o sıradaki CPU kullanımı yalnızca bu Mac’te saklanır.")
    }
    var saveEventsFailed: String { t("Could not save history to disk.", "Geçmiş diske kaydedilemedi.") }

    public func languageOptionTitle(_ option: AppLanguage) -> String {
        switch option {
        case .system: return t("System", "Sistem")
        case .english: return "English"
        case .turkish: return "Türkçe"
        }
    }

    // MARK: - Header & Profiles

    public var emergencyMaxBadge: String { t("EMERGENCY MAX", "ACİL MAX") }
    var thermalWarningBadge: String { t("HIGH TEMP", "YÜKSEK ISI") }
    var automaticConfirmed: String { t("macOS Auto · Ramp at 70 °C · Max at 85 °C", "macOS otomatik · 70 °C’de artış · 85 °C’de tam devir") }
    var silentCoolingUnavailable: String {
        t("Cooling unconfirmed. Check the helper.", "Soğutma doğrulanamadı. Yardımcı servisi kontrol et.")
    }
    var fanControlStopped: String {
        t("Fan control paused. Check the fan and select a profile.", "Fan kontrolü duraklatıldı. Fanı kontrol edip bir profil seç.")
    }
    var retryAutomatic: String {
        t("Auto unconfirmed. Select Silent again to retry.", "Otomatik mod doğrulanamadı. Tekrar Silent’ı seç.")
    }
    var coolingBeforeRelease: String {
        t("Emergency cooling active until below 90 °C", "Acil soğutma etkin · 90 °C altında macOS’a döner")
    }
    public var powerBattery: String { t("Battery", "Batarya") }
    public var powerAC: String { t("AC Power", "AC Güç") }
    public var pollingPaused: String { t("Paused", "Duraklatıldı") }
    public var noHardwareFan: String { t("No hardware fan detected", "Donanım fanı algılanmadı") }
    public var offlineFooter: String { t("Offline · Zero Telemetry", "Çevrimdışı · Sıfır Telemetri") }
    public var quitReturnAuto: String { t("Quit (Restore Auto)", "Çıkış (Otomatiğe Dön)") }
    public var quitSimple: String { t("Quit FanPulse", "FanPulse'tan Çık") }
    public var monitorOnlyBadge: String { t("Monitor Only", "Sadece İzleme") }
    public var fanlessMacNotice: String {
        t(
            "Fanless Mac detected — running in read-only thermal & load monitor mode.",
            "Fansız Mac algılandı — salt-okunur sıcaklık ve yük izleme modunda çalışıyor."
        )
    }

    // MARK: - Startup, Shortcuts & Quick Menu

    public var startupShortcutsSectionTitle: String { t("Startup & Shortcuts", "Başlangıç ve Kısayollar") }
    public var launchAtLoginToggle: String { t("Launch at Login", "Sistem Açılışında Başlat") }
    public var launchAtLoginNeedsApproval: String {
        t("Approve FanPulse in System Settings → Login Items.", "Sistem Ayarları → Giriş Öğeleri bölümünden onaylayın.")
    }
    public var launchAtLoginOutsideBundle: String {
        t("Available when running from FanPulse.app.", "FanPulse.app paketinden çalıştırıldığında etkinleşir.")
    }
    public func launchAtLoginError(_ description: String) -> String {
        t("Login item error: \(description)", "Giriş öğesi hatası: \(description)")
    }
    public var globalHotkeyToggle: String { t("Global Shortcut (⌃⌥F)", "Genel Kısayol (⌃⌥F)") }
    public var globalHotkeyFootnote: String {
        t(
            "Press ⌃⌥F anywhere to toggle Silent ↔ Aggressive / Build · Right-click menu bar icon for quick profile switch.",
            "Herhangi bir yerden ⌃⌥F ile Silent ↔ Build geçişi yapın · Hızlı profil menüsü için menü çubuğu simgesine sağ tıklayın."
        )
    }
    public var quickMenuOpenPopover: String { t("Open FanPulse", "FanPulse'ı Aç") }
    public var quickMenuProfileHeader: String { t("Fan Profile", "Fan Profili") }
    public var quickMenuToggleBuild: String { t("Toggle Silent ↔ Build (⌃⌥F)", "Silent ↔ Build Geçişi (⌃⌥F)") }

    public func profileDescription(_ mode: ProfileMode) -> String {
        switch mode {
        case .silent:
            return t("Silent cooling · Ramp at 70 °C · Max at 85 °C", "Sessiz soğutma · 70 °C’de artış · 85 °C’de tam devir")
        case .balanced:
            return t("Mildly proactive, 62°C ramp, 90°C 100%", "Hafif proaktif, 62°C tırmanış, 90°C %100")
        case .aggressiveBuild:
            return t("Load >55% (4s) pre-spin, 84°C 100%, 15s cooldown", "Yük >%55 (4s) ön-devir, 84°C %100, 15s soğuma")
        case .custom:
            return t("Custom temperature curve & load sensitivity", "Özel sıcaklık eğrisi ve yük hassasiyeti")
        case .manual:
            return t("Fixed target RPM (thermal safety floor active)", "Sabit hedef RPM (güvenlik tavanı aktif)")
        }
    }

    // MARK: - Live Tab

    public var chartTemperature: String { t("Temperature", "Sıcaklık") }
    public var chartSystemLoad: String { t("System Load", "Sistem Yükü") }
    public var chartFanSpeed: String { t("Fan Speed", "Fan Hızı") }
    public var fanActualLabel: String { t("Actual", "Gerçek") }
    public var fanTargetLabel: String { t("Target", "Hedef") }
    public var batterySensorLabel: String { t("Battery", "Batarya") }

    public func sensorSummaryTitle(count: Int) -> String {
        t("Sensor Summary (\(count) active sensors)", "Sensör Özeti (\(count) aktif sensör)")
    }

    // MARK: - Curve Editor

    public var temperatureCurveTitle: String { t("Temperature Curve", "Sıcaklık Eğrisi") }
    public var interpolationLabel: String { t("Interpolation", "İnterpolasyon") }
    public var linearLabel: String { t("Linear", "Lineer") }
    public var emergencyAxisLabel: String { t("95°C Emergency", "95°C Acil") }
    public var loadFeedforwardToggle: String { t("Load Feedforward", "Yük Ön-Beslemesi (Feedforward)") }
    public var cpuGpuThreshold: String { t("CPU/GPU Threshold", "CPU/GPU Eşiği") }
    public var sustainDuration: String { t("Sustain Window", "Sustain Süresi") }
    public var preSpinFloor: String { t("Pre-Spin Floor", "Ön-Devir Tabanı") }
    public var rateBoostToggle: String { t("Rapid-Rise Boost (dT/dt ≥ 2.5°C/s)", "Hızlı Artış Desteği (dT/dt ≥ 2.5°C/s)") }
    public var cooldownDelay: String { t("Cooldown Hold", "Soğuma Beklemesi") }
    public var secondsUnit: String { t("s", "sn") }

    // MARK: - Settings Tab

    public var languageSectionTitle: String { t("Language", "Dil") }
    public var menuBarSectionTitle: String { t("Menu Bar Indicators", "Menü Çubuğu Göstergeleri") }
    public var toggleTemperature: String { t("Temperature (°C)", "Sıcaklık (°C)") }
    public var toggleCPULoad: String { t("CPU Load (%)", "CPU Yükü (%)") }
    public var toggleGPULoad: String { t("GPU Load (%)", "GPU Yükü (%)") }
    public var toggleFanRPM: String { t("Fan Speed (RPM)", "Fan Hızı (RPM)") }
    public var pollingSectionTitle: String { t("Power-Efficient Polling", "Güç Verimli Tarama Sıklığı") }
    public var acPollingInterval: String { t("AC Power Interval", "AC Güç Aralığı") }
    public var pollingFootnote: String {
        t(
            "Silent checks temperatures at least every 2s, including on battery. Processes update every 5s.",
            "Silent modunda sıcaklık bataryada da en geç 2 saniyede bir kontrol edilir. İşlemler 5 saniyede bir güncellenir."
        )
    }

    // MARK: - Helper Status

    public var helperTitle: String { t("Privileged Helper (SMAppService)", "Privileged Helper (SMAppService)") }
    public var helperInstallButton: String { t("Install / Enable", "Kur / Etkinleştir") }
    public var helperRemoveButton: String { t("Remove", "Kaldır") }
    public var helperLoginItemsButton: String { t("Login Items", "Giriş Öğeleri") }
    public var helperRefreshHelp: String { t("Refresh helper status", "Helper durumunu yenile") }
    public var helperAutoNoHold: String { t("Auto (No Hold)", "Otomatik (Hold Yok)") }
    var helperReleasePending: String { t("Auto unconfirmed", "Otomatik mod doğrulanamadı") }
    var lockProtection: String {
        t("FanPulse remembers your profile. macOS controls the fans while locked. Your profile resumes after unlock.",
          "FanPulse son profilini hatırlar. Ekran kilitliyken fanı macOS yönetir. Kilidi açınca seçtiğin profil devam eder.")
    }
    var lockedStop: String {
        t("Profile paused until the session is active and unlocked.",
          "Oturum etkinleşip kilit açılana kadar profil duraklatıldı.")
    }
    func speedFault(_ fault: FanSpeedFault) -> String {
        let target = String(format: "%.0f", fault.targetRPM)
        let actual = String(format: "%.0f", fault.actualRPM)
        return t("Fan \(fault.index + 1) speed mismatch. Target \(target), measured \(actual) RPM. Control paused. Check the fan.",
                 "Fan \(fault.index + 1) devir farkı. Hedef \(target), ölçüm \(actual) RPM. Kontrol durduruldu. Fanı kontrol et.")
    }
    var helperCheckRequired: String { t("Check helper", "Servisi kontrol et") }
    public var helperThermalFloorEmergency: String { t("EMERGENCY OVERRIDE (≥95°C)", "ACİL OVERRIDE (≥95°C)") }
    public var helperThermalFloorReady: String { t("Armed (Standby)", "Hazır (Beklemede)") }
    public var ringBufferMemoryLabel: String { t("RingBuffer Memory Usage", "RingBuffer Bellek Kullanımı") }

    public func helperActiveHold(ownerPID: Int32) -> String {
        t("Active Hold (PID \(ownerPID))", "Aktif Hold (PID \(ownerPID))")
    }

    public func helperStatusBadge(_ status: HelperDaemonStatus) -> String {
        switch status {
        case .enabled: return t("Enabled", "Etkin")
        case .requiresApproval: return t("Needs Approval", "Onay Gerekli")
        case .notRegistered: return t("Not Installed", "Kurulu Değil")
        case .notFound: return t("Outside Bundle", "Bundle Dışı")
        case .unknown: return t("Unknown", "Bilinmiyor")
        }
    }

    public var helperApprovalNeededMessage: String {
        t("Approve in System Settings → Login Items.", "Sistem Ayarları → Giriş Öğeleri bölümünden onaylayın.")
    }

    public var helperRegisteredMessage: String {
        t("Helper registered successfully.", "Helper başarıyla kaydedildi.")
    }

    public func helperRegisterError(_ description: String) -> String {
        t("Registration error: \(description)", "Kayıt hatası: \(description)")
    }

    public var helperUnregisteredMessage: String {
        t("Helper unregistered.", "Helper kaydı kaldırıldı.")
    }

    public func helperUnregisterError(_ description: String) -> String {
        t("Removal error: \(description)", "Kaldırma hatası: \(description)")
    }
}
