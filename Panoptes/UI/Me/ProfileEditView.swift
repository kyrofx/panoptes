import PhotosUI
import SwiftUI

/// Edits the profile stored in the user's KyroNET (Aegis) account: photo, names, username, bio.
struct ProfileEditView: View {
    @Environment(AuthService.self) private var auth
    @Environment(\.dismiss) private var dismiss

    @State private var loaded: AegisProfile?
    @State private var firstName = ""
    @State private var lastName = ""
    @State private var displayName = ""
    @State private var username = ""
    @State private var bio = ""
    @State private var photoItem: PhotosPickerItem?
    @State private var newPhoto: UIImage?
    @State private var removePhoto = false
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var error: String?

    private var api: AccountAPI { AccountAPI(auth: auth) }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    avatar
                    HStack(spacing: 16) {
                        PhotosPicker(selection: $photoItem, matching: .images, photoLibrary: .shared()) {
                            Text(hasPhoto ? "Change Photo" : "Add Photo")
                        }
                        if hasPhoto {
                            Button("Remove", role: .destructive) {
                                newPhoto = nil
                                photoItem = nil
                                removePhoto = true
                            }
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .buttonStyle(.borderless)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .listRowBackground(Color.clear)

            Section("Name") {
                TextField("First Name", text: $firstName)
                    .textContentType(.givenName)
                TextField("Last Name", text: $lastName)
                    .textContentType(.familyName)
                TextField("Display Name", text: $displayName, prompt: Text(suggestedDisplayName))
                    .textContentType(.nickname)
            }

            Section {
                TextField("Username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Username")
            } footer: {
                if !username.isEmpty && !ProfilePatch.isValidUsername(username) {
                    Text("3 to 32 letters, numbers, dashes or underscores.").foregroundStyle(.red)
                }
            }

            Section {
                TextField("A little about you", text: $bio, axis: .vertical)
                    .lineLimit(3...6)
            } header: {
                Text("Bio")
            } footer: {
                Text(
                    "Your profile lives in your KyroNET account and is shown to the people you share with. Photos are resized and stripped of location and camera details before upload."
                )
            }

            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button("Save", systemImage: "checkmark") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
        }
        .disabled(isLoading)
        .overlay { if isLoading { ProgressView() } }
        .task { await load() }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    newPhoto = image
                    removePhoto = false
                }
            }
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let newPhoto {
            Image(uiImage: newPhoto)
                .resizable()
                .scaledToFill()
                .frame(width: 96, height: 96)
                .clipShape(.circle)
        } else {
            AvatarView(name: previewName, url: removePhoto ? nil : (loaded?.avatarUrl ?? auth.user?.picture), size: 96)
        }
    }

    private var hasPhoto: Bool {
        newPhoto != nil || (!removePhoto && (loaded?.avatarUrl ?? auth.user?.picture) != nil)
    }

    private var suggestedDisplayName: String {
        let full = [firstName, lastName].filter { !$0.isEmpty }.joined(separator: " ")
        return full.isEmpty ? "Display Name" : full
    }

    private var previewName: String {
        displayName.isEmpty
            ? (suggestedDisplayName == "Display Name" ? (auth.user?.displayName ?? "Me") : suggestedDisplayName) : displayName
    }

    private var canSave: Bool {
        !isLoading && (username.isEmpty || ProfilePatch.isValidUsername(username)) && bio.count <= 500
            && firstName.count <= 50 && lastName.count <= 50 && displayName.count <= 100
    }

    private func load() async {
        defer { isLoading = false }
        if auth.isDemo {
            displayName = auth.user?.name ?? ""
            username = auth.user?.preferredUsername ?? ""
            return
        }
        do {
            let profile = try await api.profile()
            loaded = profile
            firstName = profile.firstName ?? ""
            lastName = profile.lastName ?? ""
            displayName = profile.displayName ?? ""
            username = profile.username ?? ""
            bio = profile.bio ?? ""
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() async {
        isSaving = true
        error = nil
        defer { isSaving = false }
        let trimmed = { (value: String) in value.trimmingCharacters(in: .whitespacesAndNewlines) }
        #if DEBUG
        if auth.isDemo {
            auth.applyDemo(name: trimmed(displayName).isEmpty ? previewName : trimmed(displayName), username: trimmed(username))
            dismiss()
            return
        }
        #endif
        do {
            var profile = try await api.update(
                ProfilePatch(
                    username: trimmed(username).isEmpty ? nil : trimmed(username),
                    displayName: trimmed(displayName), firstName: trimmed(firstName),
                    lastName: trimmed(lastName), bio: trimmed(bio)
                ))
            if let newPhoto {
                profile = try await api.uploadAvatar(newPhoto)
            } else if removePhoto {
                profile = try await api.removeAvatar()
            }
            auth.apply(profile)
            await auth.reloadUser()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
