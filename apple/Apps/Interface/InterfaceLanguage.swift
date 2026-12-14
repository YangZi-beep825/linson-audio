import SwiftUI

enum InterfaceLanguage: String, CaseIterable {
    case chinese = "zh-Hans"
    case english = "en"

    static let key = "jotto.interfaceLanguage"
    static let initial: Self = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .chinese : .english
    static var current: Self {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? initial
    }

    var locale: Locale { Locale(identifier: rawValue) }
    var name: String { self == .chinese ? "中文" : "English" }
}

struct LanguageSwitch: View {
    @AppStorage(InterfaceLanguage.key) private var language = InterfaceLanguage.initial

    var body: some View {
        let next: InterfaceLanguage = language == .chinese ? .english : .chinese
        Button { language = next } label: {
            Label(next.name, systemImage: "globe")
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("App language")
        .accessibilityValue(Text(verbatim: language.name))
        .accessibilityHint("Switch to \(next.name)")
        .accessibilityIdentifier("interfaceLanguageSwitch")
    }
}

extension Locale {
    func ui(_ key: String, _ arguments: CVarArg...) -> String {
        let localized = Bundle.main.localizedString(forKey: key, value: key, table: nil, localizations: [language])
        guard !arguments.isEmpty else { return localized }
        return String(format: localized, locale: self, arguments: arguments)
    }

    func todaySummary(count: Int, minutes: Int) -> String {
        guard count > 0 else { return ui("Nothing yet today") }
        let length = minutes < 60 ? ui("%lld min", minutes) : ui("%lld h %02lld min", minutes / 60, minutes % 60)
        return ui("%lld today · %@", count, length)
    }
}

#if os(iOS)
extension Locale {
    func recordingLength(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int((seconds / 60).rounded()))
        if minutes < 1 { return ui("%lld s", max(0, Int(seconds))) }
        if minutes < 60 { return ui("%lld min", minutes) }
        if minutes.isMultiple(of: 60) { return ui("%lld h", minutes / 60) }
        return ui("%lld h %lld min", minutes / 60, minutes % 60)
    }

    func recordingCount(_ count: Int) -> String {
        ui(count == 1 ? "%lld recording" : "%lld recordings", count)
    }

    func partCount(_ count: Int) -> String {
        ui(count == 1 ? "%lld part" : "%lld parts", count)
    }

    func speakerName(_ label: String?) -> String {
        guard let label, let number = Int(label) else { return ui("Speaker") }
        return ui("Speaker %lld", number + 1)
    }

    func processingMessage(_ message: String) -> String {
        let preparing = "Getting the "
        let model = " speech model ready"
        if message.hasPrefix(preparing), message.hasSuffix(model) {
            let name = message.dropFirst(preparing.count).dropLast(model.count)
            return ui("Getting the %@ speech model ready", String(name))
        }
        let unavailable = "On-device transcription isn't available for "
        if message.hasPrefix(unavailable) {
            let identifier = String(message.dropFirst(unavailable.count))
            return ui("On-device transcription isn't available for %@", localizedString(forIdentifier: identifier) ?? identifier)
        }
        for prefix in ["Couldn't reach the transcription service. ", "Couldn't start recording. ",
                       "The download stopped. ", "Downloaded, but it didn't load. "] where message.hasPrefix(prefix) {
            let reason = String(message.dropFirst(prefix.count))
            let retry = "; jotto will try again."
            if reason.hasPrefix("It answered "), reason.hasSuffix(retry),
               let status = Int(reason.dropFirst("It answered ".count).dropLast(retry.count)) {
                return ui("Transcription service returned HTTP %lld. Jotto will retry.", status)
            }
            return ui(prefix + "%@", ui(reason))
        }
        return ui(message)
    }
}
#endif
