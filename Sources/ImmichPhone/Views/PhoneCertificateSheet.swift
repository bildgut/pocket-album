import SwiftUI

/// Zeigt auf iOS ein abgelehntes Server-Zertifikat zur Prüfung an (reines `.sheet`,
/// ohne `.confirmationDialog`, und alle dynamischen Werte mit `Text(verbatim:)`).
struct PhoneCertificateSheet: View {
    let refusal: ServerTrust.Refused
    let onTrust: () -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var hasChangedCertificate: Bool {
        refusal.trustedUntilNow != nil
    }

    private static let validityDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private var validityText: String? {
        switch (refusal.notBefore, refusal.notAfter) {
        case (.some(let start), .some(let end)):
            return "\(Self.validityDateFormatter.string(from: start)) – \(Self.validityDateFormatter.string(from: end))"
        case (.none, .some(let end)):
            return end.formatted(date: .abbreviated, time: .omitted)
        case (.some(let start), .none):
            return start.formatted(date: .abbreviated, time: .omitted)
        case (.none, .none):
            return nil
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: hasChangedCertificate || refusal.otherName
                            ? "exclamationmark.triangle.fill"
                            : "lock.trianglebadge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(hasChangedCertificate || refusal.otherName ? .red : .orange)
                            .accessibilityHidden(true)

                        Text(hasChangedCertificate
                            ? String(localized: "Certificate has changed")
                            : String(localized: "Verify Server Certificate"))
                            .font(.title3.bold())
                            .accessibilityAddTraits(.isHeader)

                        Text(String(localized: "The connection to \(refusal.host) uses a certificate that iOS does not automatically trust. Compare the SHA-256 fingerprint with your server."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                }

                if refusal.otherName || refusal.trustedUntilNow != nil || refusal.isExpired {
                    Section("Warnings") {
                        if refusal.otherName {
                            Label {
                                Text(String(localized: "Hostname mismatch: Certificate does not match \(refusal.host)."))
                            } icon: {
                                Image(systemName: "exclamationmark.shield.fill")
                            }
                            .foregroundStyle(.red)
                        }
                        if let previous = refusal.trustedUntilNow {
                            VStack(alignment: .leading, spacing: 4) {
                                Label {
                                    Text("Differs from previous pin")
                                } icon: {
                                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                }
                                .foregroundStyle(.red)
                                Text(verbatim: previous)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        if refusal.isExpired {
                            Label {
                                Text("Certificate has expired")
                            } icon: {
                                Image(systemName: "clock.badge.exclamationmark")
                            }
                            .foregroundStyle(.orange)
                        }
                    }
                }

                Section("Certificate Details") {
                    detailRow(label: String(localized: "Host"), value: refusal.host, monospaced: false)
                    if let subject = refusal.subjectSummary, !subject.isEmpty {
                        detailRow(label: String(localized: "Subject"), value: subject, monospaced: false)
                    }
                    if let issuer = refusal.issuerSummary, !issuer.isEmpty {
                        detailRow(
                            label: String(localized: "Issuer"),
                            value: refusal.isSelfSigned ? String(localized: "\(issuer) (self-signed)") : issuer,
                            monospaced: false
                        )
                    } else if refusal.isSelfSigned {
                        detailRow(label: String(localized: "Issuer"), value: String(localized: "Self-signed"), monospaced: false)
                    }
                    if let validityText {
                        detailRow(label: String(localized: "Validity"), value: validityText, monospaced: false)
                    }
                    detailRow(label: String(localized: "SHA-256 Fingerprint"), value: refusal.sha256, monospaced: true)
                }

                Section {
                    Button(String(localized: "Trust & Reconnect"), role: .destructive) {
                        dismiss()
                        onTrust()
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("phoneTrustCertificateButton")

                    Button(String(localized: "Cancel"), role: .cancel) {
                        dismiss()
                        onCancel()
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("phoneCancelCertificateButton")
                }
            }
            .navigationTitle("Server Certificate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) {
                        dismiss()
                        onCancel()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func detailRow(label: String, value: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(monospaced ? .footnote.monospaced() : .body)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}
