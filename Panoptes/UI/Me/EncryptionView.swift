import SwiftUI

/// What end-to-end encryption covers, key change notices, and per-person security codes.
struct EncryptionView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("End-to-End Encrypted", systemImage: "lock.shield.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                    Text(
                        "Your location, places, pings, ETAs, SOS and trip details, and Talk audio are encrypted on this iPhone before they leave it. The Panoptes server only passes them along and can't read them."
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } footer: {
                Text(
                    "Keys use ML-KEM-768 with X25519 (X-Wing) and are signed with ML-DSA-65 and Ed25519, so recordings of today's traffic stay private even against future quantum computers."
                )
            }

            if let crypto = model.crypto {
                Section("This iPhone") {
                    LabeledContent("Key Storage", value: crypto.identity?.usesSecureEnclave == true ? "Secure Enclave" : "Keychain")
                    if let keyId = crypto.identity?.keyId {
                        LabeledContent("Key ID") {
                            Text(keyId.prefix(6).map { String(format: "%02X", $0) }.joined(separator: " "))
                                .font(.callout.monospaced())
                        }
                    }
                }

                if !crypto.keyChanges.isEmpty {
                    Section {
                        ForEach(crypto.keyChanges) { change in
                            NavigationLink {
                                SecurityCodeView(userID: change.userId)
                            } label: {
                                KeyChangeRow(change: change, name: name(of: change.userId))
                            }
                        }
                    } header: {
                        Text("Key Changes")
                    } footer: {
                        Text(
                            "A new key usually means a new phone or a reinstall. If you didn't expect it, compare security codes before sharing anything sensitive."
                        )
                    }
                }

                Section {
                    let people = model.circles?.everyone ?? []
                    if people.isEmpty {
                        Text("People you share with appear here.").foregroundStyle(.secondary)
                    }
                    ForEach(people) { member in
                        NavigationLink {
                            SecurityCodeView(userID: member.id)
                        } label: {
                            HStack(spacing: 12) {
                                AvatarView(name: member.name, url: member.avatarURL, size: 32)
                                Text(member.name).foregroundStyle(Color.primary)
                                Spacer()
                                if crypto.isVerified(member.id) {
                                    Image(systemName: "checkmark.seal.fill")
                                        .foregroundStyle(.green)
                                        .accessibilityLabel("Verified")
                                }
                            }
                        }
                    }
                } header: {
                    Text("Security Codes")
                } footer: {
                    Text("Compare a code with that person to confirm only their devices can read what you send.")
                }
            }
        }
        .navigationTitle("Encryption")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func name(of userID: String) -> String {
        model.circles?.name(of: userID) ?? "Someone"
    }
}

private struct KeyChangeRow: View {
    let change: KeyChange
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(change.added == 1 ? "\(name) has a new device key" : "\(name) has \(change.added) new device keys")
                .foregroundStyle(Color.primary)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(change.wasVerified ? .orange : .secondary)
        }
    }

    private var detail: String {
        let when = Date(millisecondsSince1970: change.at).formatted(.relative(presentation: .named))
        return change.wasVerified ? "\(when.capitalized) · You'd verified \(name). Check again." : when.capitalized
    }
}

/// A 60-digit code to compare in person. Matching codes mean no one else's key is in the loop.
struct SecurityCodeView: View {
    let userID: String
    @Environment(AppModel.self) private var model
    @State private var code: String?
    @State private var isLoading = true
    @State private var isVerified = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 18) {
                    AvatarView(name: name, url: model.circles?.member(id: userID)?.avatarURL, size: 64)
                    if let code {
                        Grid(horizontalSpacing: 18, verticalSpacing: 10) {
                            ForEach(0..<3, id: \.self) { row in
                                GridRow {
                                    ForEach(0..<4, id: \.self) { column in
                                        Text(group(code, row * 4 + column))
                                            .font(.title3.monospacedDigit())
                                    }
                                }
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(code.map { String($0) }.joined(separator: " "))
                        .textSelection(.enabled)
                    } else if isLoading {
                        ProgressView()
                    } else {
                        Text("\(name) hasn't set up encryption yet. They need the latest version of Panoptes.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } footer: {
                Text(
                    "Compare these numbers with the ones on \(name)'s screen, in person or on a call you trust. If they match, only your devices and \(name)'s can read what you share with each other. The code changes when either of you adds or replaces a device."
                )
            }

            if code != nil, let crypto = model.crypto {
                Section {
                    Button(isVerified ? "Clear Verification" : "Mark as Verified") {
                        isVerified.toggle()
                        crypto.setVerified(userID, isVerified)
                    }
                    LabeledContent("Devices", value: "\(crypto.deviceCount(for: userID))")
                }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            code = await model.crypto?.safetyNumber(with: userID)
            isVerified = model.crypto?.isVerified(userID) ?? false
            isLoading = false
        }
    }

    private var name: String { model.circles?.name(of: userID) ?? "Someone" }

    private func group(_ code: String, _ index: Int) -> String {
        let start = code.index(code.startIndex, offsetBy: index * 5)
        return String(code[start..<code.index(start, offsetBy: 5)])
    }
}
