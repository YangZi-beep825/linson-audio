import CryptoKit
import Foundation

enum ProfileReceipt {
    static let key = "LinsonProfileReceiptV1"
    static let idleRequest = "LinsonCheckIdleV2"

    struct Pair: Codable, Equatable, Sendable {
        let build: String
        let fingerprints: Data
    }

    static func pair(at root: URL, watchSide: Bool) throws -> Pair {
        guard let expectedID = Bundle.main.bundleIdentifier,
              watchSide == expectedID.hasSuffix(".watchkitapp") else { throw Failure.missing }
        let extensionID = expectedID + (watchSide ? ".widgets" : ".liveactivity")
        let child = root.appendingPathComponent(watchSide ? "PlugIns/JottoWatchWidgets.appex" : "PlugIns/JottoLiveActivity.appex")
        var fingerprints = Data()
        var build: String?
        for (url, expected) in [(root, expectedID), (child, extensionID)] {
            let raw = try Data(contentsOf: url.appendingPathComponent("Info.plist"))
            guard let info = try PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any],
                  info["CFBundleIdentifier"] as? String == expected,
                  let version = info["CFBundleVersion"] as? String, Int(version).map({ $0 > 0 }) == true,
                  build == nil || build == version else { throw Failure.missing }
            let data = try Data(contentsOf: url.appendingPathComponent("embedded.mobileprovision"))
            guard !data.isEmpty else { throw Failure.missing }
            fingerprints.append(contentsOf: SHA256.hash(data: data))
            build = version
        }
        guard let build else { throw Failure.missing }
        return Pair(build: build, fingerprints: fingerprints)
    }

    static func combined(phone: Pair, watchData: Data) throws -> String {
        guard watchData.count <= 512, let other = try? JSONDecoder().decode(Pair.self, from: watchData),
              other.build == phone.build, other.fingerprints.count == 64, phone.fingerprints.count == 64 else {
            throw Failure.missing
        }
        var payload = Data("\(key):\(phone.build):".utf8)
        payload.append(phone.fingerprints)
        payload.append(other.fingerprints)
        return Data(SHA256.hash(data: payload)).base64EncodedString()
    }

    struct Reservation: Codable, Sendable {
        let ticket: String
        let issued: Date
        let profiles: Data
    }

    @MainActor
    enum Hold {
        static let key = "linson.renewal-hold.v1"

        static func active(at now: Date = .now, defaults: UserDefaults = .standard) -> Bool {
            let issued = defaults.double(forKey: key)
            return issued > 0 && (-2..<30).contains(now.timeIntervalSince1970 - issued)
        }

        static func begin(at date: Date, defaults: UserDefaults = .standard) {
            defaults.set(date.timeIntervalSince1970, forKey: key)
        }
    }

    static func idleProof(phone: Pair, reservation: Reservation, ticket: String, started: Date, now: Date = .now) throws -> String {
        guard (0...10).contains(now.timeIntervalSince(started)), UUID(uuidString: ticket) != nil,
              reservation.ticket == ticket, reservation.issued >= started.addingTimeInterval(-2),
              (-2...10).contains(now.timeIntervalSince(reservation.issued)) else { throw Failure.busy }
        let digest = try combined(phone: phone, watchData: reservation.profiles)
        let issued = min(now, reservation.issued).timeIntervalSince1970.rounded(.down)
        return "idle2|\(phone.build)|\(issued)|\(digest)"
    }

    enum Failure: LocalizedError {
        case missing, busy, renewing
        var errorDescription: String? {
            switch self {
            case .missing: String(localized: "The matching watch signing receipt is still pending.")
            case .busy: String(localized: "Renewal postponed until both devices are idle and transfers are complete.")
            case .renewing: String(localized: "Renewing. Try recording again in 30 seconds.")
            }
        }
    }
}
