import SwiftUI

/// Commercial license & 14-day offline trial management sheet.
struct LicenseSheetView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var keyInput: String = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "key.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("ResolveSync License")
                        .font(.title3.bold())
                    Text("Offline-capable perpetual license (works without internet on location)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            statusCard

            VStack(alignment: .leading, spacing: 6) {
                Text("Enter Perpetual License Key")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                TextField("RSYNC1.<payload>.<signature>", text: $keyInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack {
                    Button("Activate Key") {
                        do {
                            try vm.activateLicenseKey(keyInput)
                            keyInput = ""
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if case .licensed = vm.entitlement {
                        Button("Deactivate", role: .destructive) {
                            vm.deactivateLicense()
                        }
                    }

                    Spacer()

                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    @ViewBuilder
    private var statusCard: some View {
        switch vm.entitlement {
        case .licensed(let licenseId, let name, let email, _):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Licensed — Perpetual v1")
                        .font(.headline)
                    Text("\(name) (\(email)) • Order \(licenseId)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            .background(Color.green.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))

        case .trialActive(let daysRemaining, _):
            HStack(spacing: 10) {
                Image(systemName: "clock.badge.checkmark")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("14-Day Full-Featured Trial Active")
                        .font(.headline)
                    Text("\(daysRemaining) day(s) remaining with full FCPXML, AAF, and Resolve Studio export.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            .background(Color.blue.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))

        case .trialExpired(_, let clockTampered):
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(clockTampered ? "Trial Paused (Clock Change Detected)" : "14-Day Trial Expired")
                        .font(.headline)
                    Text("You can still inspect timelines, but FCPXML/AAF export requires a perpetual license key.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            .background(Color.orange.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
