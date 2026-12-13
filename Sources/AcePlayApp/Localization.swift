import AceCore
import Foundation

public struct L10n: Sendable {
    public let lang: AppLanguage

    public init(_ lang: AppLanguage) {
        self.lang = lang
    }

    public func callAsFunction(_ en: String, _ vi: String) -> String {
        lang == .vietnamese ? vi : en
    }

    public func peers(_ count: Int) -> String {
        lang == .vietnamese ? "\(count) nguồn" : "\(count) peers"
    }

    public func activeCount(_ count: Int) -> String {
        lang == .vietnamese ? "\(count) đang phát" : "\(count) active"
    }

    public func starting(_ title: String) -> String {
        lang == .vietnamese ? "Đang khởi động \(title)" : "Starting \(title)"
    }

    public func reconnecting(_ attempt: Int, _ maxAttempts: Int) -> String {
        lang == .vietnamese
            ? "Mất kết nối — đang kết nối lại (\(attempt)/\(maxAttempts))…"
            : "Stream interrupted — reconnecting (\(attempt)/\(maxAttempts))…"
    }

    public func buffering(percent: Int?) -> String {
        if let percent, (1..<100).contains(percent) {
            return self("Buffering \(percent)%…", "Đang tải đệm \(percent)%…")
        }
        return self("Buffering…", "Đang tải đệm…")
    }

    public func audioLabel(_ trackTitle: String) -> String {
        lang == .vietnamese ? "Âm thanh: \(trackTitle)" : "Audio: \(trackTitle)"
    }

    public func audioLanguageName(code: String) -> String {
        switch code {
        case "vi":
            return self("Vietnamese (VI)", "Tiếng Việt (VI)")
        case "en":
            return self("English (EN)", "Tiếng Anh (EN)")
        case "es":
            return self("Spanish (ES)", "Tiếng Tây Ban Nha (ES)")
        case "fr":
            return self("French (FR)", "Tiếng Pháp (FR)")
        case "de":
            return self("German (DE)", "Tiếng Đức (DE)")
        case "ja":
            return self("Japanese (JA)", "Tiếng Nhật (JA)")
        case "und":
            return self("Original (UND)", "Gốc (UND)")
        default:
            return code.uppercased()
        }
    }

    public func settingsTabTitle(_ tab: PlayerCoordinator.SettingsTab) -> String {
        switch tab {
        case .engine:
            return self("Engine", "Engine")
        case .playback:
            return self("Playback", "Phát lại")
        }
    }

    public var resolutionHelpTooltip: String {
        self(
            "Cap render resolution (Original / 1080p / 720p / 480p). 720p and 480p scale down the entire libmpv video and subtitle render surface to reduce GPU and battery load.",
            "Giới hạn độ phân giải hiển thị (Gốc / 1080p / 720p / 480p). 720p và 480p giảm tỷ lệ toàn bộ bề mặt dựng video và phụ đề của libmpv để giảm tải GPU và tiết kiệm pin."
        )
    }
}
