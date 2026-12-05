import SwiftUI

struct NewCircleSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var error: String?
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                } footer: {
                    Text(error ?? "Like Family, Roommates or Road Trip. You can invite people next.")
                        .foregroundStyle(error == nil ? Color.secondary : Color.red)
                }
            }
            .navigationTitle("New Circle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", systemImage: "checkmark") { Task { await create() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
                }
            }
        }
        .presentationDetents([.medium])
        .opaqueSheetBackground()
    }

    private func create() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await model.circles?.createCircle(name: name.trimmingCharacters(in: .whitespaces))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct JoinCircleSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var initialCode: String
    @State private var code = ""
    @State private var error: String?
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("ABC123", text: $code)
                        .font(.title2.monospaced())
                        .multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onChange(of: code) { _, new in
                            let cleaned = InviteCode.clean(new)
                            if cleaned != new { code = cleaned }
                        }
                } header: {
                    Text("Invite Code")
                } footer: {
                    Text(error ?? "Ask someone in the circle to share their invite.")
                        .foregroundStyle(error == nil ? Color.secondary : Color.red)
                }
            }
            .navigationTitle("Join Circle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Join", systemImage: "checkmark") { Task { await join() } }
                        .disabled(code.count != 6 || isWorking)
                }
            }
            .onAppear { if code.isEmpty { code = initialCode } }
        }
        .presentationDetents([.medium])
        .opaqueSheetBackground()
    }

    private func join() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await model.circles?.join(code: code)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct InviteSheet: View {
    let circleID: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var invite: Invite?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                if let invite {
                    VStack(spacing: 8) {
                        Text("Invite Code")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(invite.code)
                            .font(.system(size: 44, weight: .bold, design: .monospaced))
                            .tracking(6)
                            .textSelection(.enabled)
                        Text("Expires \(invite.expiresAt, format: .relative(presentation: .named))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ShareLink(
                        item: invite.url,
                        subject: Text("Join \(circleName) on Panoptes"),
                        message: Text("Join \(circleName) on Panoptes with code \(invite.code)")
                    ) {
                        Label("Share Invite", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                } else if let error {
                    ContentUnavailableView("Couldn't Create Invite", systemImage: "exclamationmark.triangle", description: Text(error))
                } else {
                    ProgressView()
                }
            }
            .padding(24)
            .frame(maxHeight: .infinity)
            .navigationTitle(circleName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .opaqueSheetBackground()
        .task {
            do {
                invite = try await model.circles?.invite(to: circleID)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private var circleName: String {
        model.circles?.circles.first { $0.id == circleID }?.name ?? "Circle"
    }
}
