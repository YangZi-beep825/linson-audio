import SwiftUI

struct NASBackupSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var address = ""
    @State private var key = ""
    @State private var problem: NASBackupFailure?
    @FocusState private var field: Field?
    private enum Field { case address, key }
    private var backup: NASBackup { .shared }
    private var configuration: NASBackupConfiguration? { backup.snapshot?.configuration }
    private var enabled: Bool { configuration?.enabledSince != nil }
    private var savedAddress: String { configuration?.endpoint.url.absoluteString ?? "" }
    private var editing: Bool { address.trimmingCharacters(in: .whitespacesAndNewlines) != savedAddress || !key.isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageHeader(title: "NAS audio backup", detail: "nas.overview") { dismiss() }

                CardSection("Upload address and key") {
                    HStack(spacing: 8) {
                        TextField("HTTPS upload address", text: $address, axis: .vertical)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...4)
                            .focused($field, equals: .address)
                            .accessibilityIdentifier("nasBackupAddress")
                        if !address.isEmpty {
                            Button {
                                address = ""
                                field = .address
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Color.jText3)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Clear address")
                            .accessibilityIdentifier("nasBackupClearAddress")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    SecureField(locale.ui(configuration == nil ? "Upload-only key" : "Replacement key (optional)"), text: $key)
                        .focused($field, equals: .key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .accessibilityIdentifier("nasBackupKey")
                        .padding(16)
                    actionRow("Save settings", id: "nasBackupSave", action: save)
                        .disabled(!editing || address.isEmpty)
                }
                footnote("The key stays in this iPhone’s Keychain and is tied to the saved upload address.")

                CardSection("Automatic backup") {
                    Toggle("Back up new iPhone and Apple Watch audio", isOn: Binding(get: { enabled }, set: setEnabled))
                        .toggleStyle(JottoToggleStyle())
                        .accessibilityIdentifier("nasBackupEnable")
                        .padding(.horizontal, 16)
                        .frame(minHeight: 56)
                        .disabled(!enabled && (configuration == nil || editing))
                }
                footnote("nas.scope")

                CardSection("iPhone storage") {
                    Toggle("Remove local audio after backup", isOn: Binding(
                        get: { configuration?.releaseSince != nil },
                        set: { on in perform { try backup.setReleaseEnabled(on) } }
                    ))
                    .toggleStyle(JottoToggleStyle())
                    .accessibilityIdentifier("nasBackupRelease")
                    .padding(.horizontal, 16)
                    .frame(minHeight: 56)
                    .disabled(!enabled || editing)
                }
                footnote("nas.release")

                CardSection("Status") {
                    statusRow("Upload", uploadStatus)
                    statusRow("Awaiting receipt", segmentCount(backup.snapshot?.waiting ?? 0))
                    if let parked = backup.snapshot?.parked, parked > 0 {
                        statusRow("Waiting for original address", segmentCount(parked))
                    }
                    statusRow("Last backup", backup.snapshot?.latestSuccess?.formatted(.dateTime.year().month().day().hour().minute().locale(locale)) ?? locale.ui("None yet"))
                        .accessibilityIdentifier("nasBackupLastSuccess")
                    if let pending = backup.snapshot?.awaitingRelease, pending > 0 {
                        statusRow("Awaiting removal", configuration?.releaseSince == nil ? locale.ui("Paused · %@", segmentCount(pending)) : segmentCount(pending))
                        if let failure = backup.releaseIssue { statusRow("Local audio", message(for: failure)) }
                    }
                    if backup.captureFailed || (enabled && ((backup.snapshot?.waiting ?? 0) > 0 || (backup.snapshot?.awaitingRelease ?? 0) > 0)) {
                        actionRow("Retry now", id: "nasBackupRetry") { perform(backup.retryNow) }
                            .disabled(backup.isUploading || editing)
                    }
                    statusRow("Connection test", connectionStatus)
                        .accessibilityIdentifier("nasBackupConnection")
                    actionRow("Send synthetic test tone", id: "nasBackupTest") { backup.testConnection() }
                        .disabled(configuration == nil || editing || backup.connectionTest == .testing)
                }
                footnote("The test sends a synthetic tone to the saved address. The NAS keeps the sample if the test succeeds.")
                if let problem { footnote("\(message(for: problem))", color: .jLive) }
                if backup.captureFailed {
                    footnote("Some segments could not be saved or queued. Check iPhone storage and tap Retry now.", color: .jLive)
                }
                footnote("nas.offline")
                    .padding(.top, 12)
            }
            .foregroundStyle(Color.jText)
            .padding(.horizontal, 20)
            .padding(.bottom, 48)
        }
        .scrollDismissesKeyboard(.interactively)
        .statusBarCover()
        .background(Color.jBg)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { address = configuration == nil ? Self.suggestedAddress : savedAddress }
        #if DEBUG && targetEnvironment(simulator)
        .task { await NASBackupSimulatorSmoke.run() }
        .onChange(of: savedAddress) {
            if NASBackupSimulatorSmoke.requested { address = savedAddress }
        }
        #endif
    }

    private static let suggestedAddress = ""

    private var uploadStatus: String {
        if let failure = backup.storageIssue { return message(for: failure) }
        if backup.isUploading { return locale.ui("Uploading…") }
        guard enabled else { return locale.ui("Off") }
        if let failure = backup.snapshot?.latestFailure { return message(for: failure) }
        return locale.ui(backup.snapshot?.waiting == 0 ? "Waiting for new segments" : "Queued")
    }

    private var connectionStatus: String {
        switch backup.connectionTest {
        case .idle: return locale.ui("Not tested")
        case .testing: return locale.ui("Waiting for NAS receipt…")
        case .verified(let date): return locale.ui("Receipt verified · %@", date.formatted(.dateTime.hour().minute().locale(locale)))
        case .failed(.awaitingReadback): return locale.ui("The NAS has not returned a readback receipt.")
        case .failed(let failure): return message(for: failure)
        }
    }

    private func segmentCount(_ count: Int) -> String {
        locale.ui(count == 1 ? "%lld segment" : "%lld segments", count)
    }

    private func statusRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(Color.jText2).multilineTextAlignment(.trailing)
        }
        .font(.reading)
        .padding(16)
        .accessibilityElement(children: .combine)
    }

    private func actionRow(_ title: LocalizedStringKey, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.reading)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier(id)
    }

    private func footnote(_ text: LocalizedStringKey, color: Color = .jText2) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .padding(.top, 8)
    }

    private func save() {
        perform {
            try backup.save(address: address, key: key)
            address = savedAddress
            key = ""
            field = nil
        }
    }

    private func setEnabled(_ on: Bool) { perform { try backup.setEnabled(on) } }

    private func perform(_ action: () throws -> Void) {
        do { try action(); problem = nil }
        catch { problem = error as? NASBackupFailure ?? .storage }
    }

    private func message(for failure: NASBackupFailure) -> String {
        switch failure {
        case .invalidAddress: locale.ui("Enter the full HTTPS address without login details, query parameters or a fragment.")
        case .invalidKey: locale.ui("The key contains invalid characters.")
        case .missingKey: locale.ui("Save an upload-only key for this address.")
        case .keychainLocked: locale.ui("Waiting for iPhone to unlock.")
        case .keychain: locale.ui("Keychain is temporarily unavailable.")
        case .storage: locale.ui("Cannot read or save the backup queue right now.")
        case .offline: locale.ui("Offline. Jotto will retry automatically.")
        case .network: locale.ui("Cannot reach the NAS. Jotto will retry automatically.")
        case .tls: locale.ui("HTTPS certificate verification failed. Check the server address and certificate.")
        case .redirected: locale.ui("The server redirected the request. Enter the final HTTPS address.")
        case .http(401), .http(403): locale.ui("The upload key was not authorized.")
        case .http(409): locale.ui("The NAS has a different segment with the same ID.")
        case .http(let status): locale.ui("The NAS returned HTTP %lld.", status)
        case .awaitingReadback: locale.ui("Waiting for NAS readback verification. Jotto will retry automatically.")
        case .invalidReceipt: locale.ui("NAS receipt missing or mismatched.")
        case .unreadableSegment: locale.ui("Cannot read or verify the queued audio.")
        case .localAudioMismatch: locale.ui("Could not match the local audio to the NAS receipt. The segment has been kept.")
        }
    }
}
