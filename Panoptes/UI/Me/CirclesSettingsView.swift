import SwiftUI

struct CirclesSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showNew = false
    @State private var showJoin = false

    var body: some View {
        List {
            if let circles = model.circles {
                Section {
                    ForEach(circles.circles) { circle in
                        NavigationLink {
                            CircleDetailView(circleID: circle.id)
                        } label: {
                            LabeledContent {
                                Text(circle.isSharing ? "Sharing" : "Paused")
                                    .foregroundStyle(circle.isSharing ? Color.secondary : Color.orange)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(circle.name)
                                    Text("\(circle.members.count) member\(circle.members.count == 1 ? "" : "s")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section {
                    Button("New Circle", systemImage: "plus.circle.fill") { showNew = true }
                    Button("Join with Code", systemImage: "number.circle.fill") { showJoin = true }
                }
            }
        }
        .navigationTitle("Circles")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .sheet(isPresented: $showNew) { NewCircleSheet() }
        .sheet(isPresented: $showJoin) { JoinCircleSheet(initialCode: "") }
    }
}

struct CircleDetailView: View {
    let circleID: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var showInvite = false
    @State private var confirmLeave = false
    @State private var error: String?

    var body: some View {
        if let circles = model.circles, let circle = circles.circles.first(where: { $0.id == circleID }) {
            let isOwner = circle.ownerId == circles.meID
            Form {
                Section("Name") {
                    TextField("Name", text: $name)
                        .disabled(!isOwner)
                        .onSubmit { Task { try? await circles.rename(circleID, to: name) } }
                }
                Section {
                    Toggle(
                        "Share My Location",
                        isOn: Binding(
                            get: { circle.isSharing },
                            set: { enabled in Task { await run { try await circles.setSharing(enabled, in: circleID) } } }
                        ))
                } footer: {
                    Text("Pause to hide your location from this circle only.")
                }
                Section("Members") {
                    ForEach(circle.members) { member in
                        HStack(spacing: 12) {
                            AvatarView(name: member.name, url: member.avatarURL, size: 32)
                            Text(member.id == circles.meID ? "\(member.name) (You)" : member.name)
                            Spacer()
                            if member.role == .owner {
                                Text("Owner").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            if isOwner && member.id != circles.meID {
                                Button("Remove", role: .destructive) {
                                    Task { await run { try await circles.remove(memberID: member.id, from: circleID) } }
                                }
                            }
                        }
                    }
                    Button("Invite People", systemImage: "person.badge.plus") { showInvite = true }
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
                Section {
                    Button(isOwner ? "Delete Circle" : "Leave Circle", role: .destructive) { confirmLeave = true }
                }
            }
            .navigationTitle(circle.name)
            .navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .onAppear { name = circle.name }
            .sheet(isPresented: $showInvite) { InviteSheet(circleID: circleID) }
            .confirmationDialog(
                isOwner ? "Delete \(circle.name)?" : "Leave \(circle.name)?",
                isPresented: $confirmLeave, titleVisibility: .visible
            ) {
                Button(isOwner ? "Delete Circle" : "Leave Circle", role: .destructive) {
                    Task {
                        await run { try await circles.leave(circleID) }
                        if error == nil { dismiss() }
                    }
                }
            } message: {
                Text(isOwner ? "Everyone is removed and the circle is gone for good." : "You'll stop seeing and sharing with this circle.")
            }
        }
    }

    private func run(_ action: () async throws -> Void) async {
        do {
            try await action()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
