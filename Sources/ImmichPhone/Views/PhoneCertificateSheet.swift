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

    private var validityText: String? {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        switch (refusal.notBefore, refusal.notAfter) {
        case (.some(let start), .some(let end)):
            return "\(formatter.string(from: start)) – \(formatter.string(from: end))"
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
                            ? "Zertifikat hat sich geändert"
                            : "Server-Zertifikat prüfen")
                            .font(.title3.bold())
                            .accessibilityAddTraits(.isHeader)

                        Text(verbatim: "Die Verbindung zu \(refusal.host) verwendet ein Zertifikat, dem iOS nicht automatisch vertraut. Vergleiche den SHA-256-Fingerabdruck mit deinem Server.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                }

                if refusal.otherName || refusal.trustedUntilNow != nil || refusal.isExpired {
                    Section("Warnungen") {
                        if refusal.otherName {
                            Label {
                                Text(verbatim: "Hostname-Mismatch: Zertifikat passt nicht zu \(refusal.host).")
                            } icon: {
                                Image(systemName: "exclamationmark.shield.fill")
                            }
                            .foregroundStyle(.red)
                        }
                        if let previous = refusal.trustedUntilNow {
                            VStack(alignment: .leading, spacing: 4) {
                                Label {
                                    Text("Abweichend vom bisherigen Pin")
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
                                Text("Zertifikat ist abgelaufen")
                            } icon: {
                                Image(systemName: "clock.badge.exclamationmark")
                            }
                            .foregroundStyle(.orange)
                        }
                    }
                }

                Section("Zertifikatdetails") {
                    detailRow(label: "Host", value: refusal.host, monospaced: false)
                    if let subject = refusal.subjectSummary, !subject.isEmpty {
                        detailRow(label: "Betreff (Subject)", value: subject, monospaced: false)
                    }
                    if let issuer = refusal.issuerSummary, !issuer.isEmpty {
                        detailRow(
                            label: "Aussteller",
                            value: refusal.isSelfSigned ? "\(issuer) (selbstsigniert)" : issuer,
                            monospaced: false
                        )
                    } else if refusal.isSelfSigned {
                        detailRow(label: "Aussteller", value: "Selbstsigniert", monospaced: false)
                    }
                    if let validityText {
                        detailRow(label: "Gültigkeit", value: validityText, monospaced: false)
                    }
                    detailRow(label: "SHA-256-Fingerabdruck", value: refusal.sha256, monospaced: true)
                }

                Section {
                    Button("Vertrauen & erneut verbinden", role: .destructive) {
                        dismiss()
                        onTrust()
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("phoneTrustCertificateButton")

                    Button("Abbrechen", role: .cancel) {
                        dismiss()
                        onCancel()
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("phoneCancelCertificateButton")
                }
            }
            .navigationTitle("Server-Zertifikat")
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
