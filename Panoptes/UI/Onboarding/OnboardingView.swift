import AuthenticationServices
import CoreLocation
import SwiftUI

/// First run: 1) sign in with Aegis, 2) allow location, 3) create or join a circle.
struct OnboardingView: View {
    @Binding var pendingInviteCode: String?
    @Environment(AppModel.self) private var model
    @Environment(AuthService.self) private var auth
    @Environment(LocationService.self) private var location
    @State private var step: Step = .signIn

    enum Step: Int, CaseIterable { case signIn, location, circle }

    var body: some View {
        ZStack {
            switch step {
            case .signIn:
                SignInStep { advance() }
                    .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading)).combined(with: .opacity))
            case .location:
                LocationStep { advance() }
                    .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading)).combined(with: .opacity))
            case .circle:
                CircleStep(pendingInviteCode: $pendingInviteCode) {
                    model.hasCompletedOnboarding = true
                }
                .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading)).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.4), value: step)
        .safeAreaInset(edge: .top) {
            StepIndicator(current: step.rawValue, total: Step.allCases.count)
                .padding(.top, 8)
        }
        .onAppear { step = initialStep }
    }

    private var initialStep: Step {
        if !auth.isSignedIn { return .signIn }
        if location.authorization == .notDetermined { return .location }
        return .circle
    }

    private func advance() {
        if step == .signIn && location.authorization != .notDetermined {
            step = .circle
        } else if let next = Step(rawValue: step.rawValue + 1) {
            step = next
        }
    }
}

private struct StepIndicator: View {
    let current: Int
    let total: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<total, id: \.self) { index in
                Capsule()
                    .fill(index <= current ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(width: index == current ? 22 : 8, height: 8)
            }
        }
        .animation(.smooth, value: current)
        .accessibilityElement()
        .accessibilityLabel("Step \(current + 1) of \(total)")
    }
}

// MARK: Step 1

private struct SignInStep: View {
    let onDone: () -> Void
    @Environment(AuthService.self) private var auth
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 6) {
                        Image("BrandMark")
                            .resizable()
                            .frame(width: 84, height: 84)
                            .accessibilityHidden(true)
                            .padding(.bottom, 10)
                        Text("KYRONET")
                            .font(.footnote.weight(.semibold))
                            .tracking(3)
                            .foregroundStyle(.secondary)
                        Text("Panoptes")
                            .font(.largeTitle.bold())
                    }
                    .padding(.top, 48)

                    VStack(alignment: .leading, spacing: 22) {
                        FeatureRow(
                            symbol: "person.2.fill", color: .blue, title: "Private Circles",
                            detail: "Share your live location only with the people you choose.")
                        FeatureRow(
                            symbol: "mappin.and.ellipse", color: .red, title: "Places",
                            detail: "Get notified when someone arrives or leaves.")
                        FeatureRow(
                            symbol: "bus.fill", color: .orange, title: "Blacksburg Transit",
                            detail: "Live buses, stops and arrival times.")
                        FeatureRow(
                            symbol: "lock.fill", color: .green, title: "Private by Default",
                            detail: "Your history stays on your devices and your iCloud.")
                    }
                    .padding(.horizontal, 8)
                }
                .padding(.horizontal, 24)
            }
            .scrollBounceBehavior(.basedOnSize)

            VStack(spacing: 12) {
                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                Button {
                    Task { await signIn() }
                } label: {
                    Group {
                        if auth.isWorking {
                            ProgressView()
                        } else {
                            Label("Sign in with Aegis", systemImage: "person.badge.key.fill")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(auth.isWorking)

                #if DEBUG
                Button("Try the Demo") {
                    auth.startDemo()
                    onDone()
                }
                .font(.subheadline)
                #endif
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }

    private func signIn() async {
        error = nil
        do {
            try await auth.signIn { url in
                try await webAuthenticationSession.authenticate(
                    using: url,
                    callback: .customScheme(AppConfig.callbackScheme),
                    preferredBrowserSession: .shared,
                    additionalHeaderFields: [:]
                )
            }
            onDone()
        } catch AuthError.cancelled {
            // User closed the sheet; stay here quietly.
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct FeatureRow: View {
    let symbol: String
    let color: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Step 2

private struct LocationStep: View {
    let onDone: () -> Void
    @Environment(LocationService.self) private var location
    @State private var isRequesting = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 28) {
                    Image(systemName: "location.circle.fill")
                        .font(.system(size: 72))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.blue)
                        .padding(.top, 48)
                    VStack(spacing: 8) {
                        Text("Share Your Location")
                            .font(.title.bold())
                        Text("Panoptes needs your location to show you on the map and share it with your circles.")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    VStack(alignment: .leading, spacing: 22) {
                        FeatureRow(
                            symbol: "clock.arrow.circlepath", color: .blue, title: "Choose “Always”",
                            detail: "Keeps your circles up to date and place alerts working when Panoptes is closed.")
                        FeatureRow(
                            symbol: "battery.75percent", color: .green, title: "Battery Friendly",
                            detail: "Updates slow down automatically while you're still.")
                        FeatureRow(
                            symbol: "pause.circle.fill", color: .orange, title: "You're in Control",
                            detail: "Pause sharing for any circle, any time.")
                    }
                    .padding(.horizontal, 8)
                }
                .padding(.horizontal, 24)
            }
            .scrollBounceBehavior(.basedOnSize)

            VStack(spacing: 12) {
                Button {
                    Task {
                        isRequesting = true
                        await location.requestAuthorization()
                        _ = await NotificationService.requestAuthorization()
                        isRequesting = false
                        onDone()
                    }
                } label: {
                    Text("Allow Location Access")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(isRequesting)

                Button("Not Now", action: onDone)
                    .font(.subheadline)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }
}

// MARK: Step 3

private struct CircleStep: View {
    @Binding var pendingInviteCode: String?
    let onDone: () -> Void
    @Environment(AppModel.self) private var model
    @State private var mode: Mode = .create
    @State private var name = ""
    @State private var code = ""
    @State private var isWorking = false
    @State private var error: String?
    @FocusState private var focused: Bool

    enum Mode: String, CaseIterable {
        case create = "Create"
        case join = "Join"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 28) {
                    if !focused {
                        Image(systemName: "person.3.fill")
                            .font(.system(size: 56))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.tint)
                            .padding(.top, 56)
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                    VStack(spacing: 8) {
                        Text("Your First Circle")
                            .font(.title.bold())
                        Text("Circles are private groups, like family, friends or roommates. Each one is separate.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Picker("Mode", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)

                    Group {
                        if mode == .create {
                            TextField("Name, like Roommates", text: $name)
                                .textInputAutocapitalization(.words)
                                .submitLabel(.done)
                        } else {
                            TextField("6-character code", text: $code)
                                .font(.title3.monospaced())
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .multilineTextAlignment(.center)
                                .onChange(of: code) { _, new in
                                    let cleaned = InviteCode.clean(new)
                                    if cleaned != new { code = cleaned }
                                }
                        }
                    }
                    .focused($focused)
                    .padding(14)
                    .background(.fill.tertiary, in: .rect(cornerRadius: 14))
                    .onSubmit { Task { await submit() } }

                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.basedOnSize)
            .animation(.smooth, value: focused)

            VStack(spacing: 12) {
                Button {
                    Task { await submit() }
                } label: {
                    Group {
                        if isWorking { ProgressView() } else { Text(mode == .create ? "Create Circle" : "Join Circle") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(isWorking || !isValid)

                Button("Skip for Now", action: onDone)
                    .font(.subheadline)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
        .task {
            await model.startSession()
            if let pendingInviteCode {
                mode = .join
                code = pendingInviteCode
                self.pendingInviteCode = nil
            }
        }
    }

    private var isValid: Bool {
        mode == .create ? !name.trimmingCharacters(in: .whitespaces).isEmpty : InviteCode.clean(code).count == 6
    }

    private func submit() async {
        guard isValid, let circles = model.circles else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            if mode == .create {
                try await circles.createCircle(name: name.trimmingCharacters(in: .whitespaces))
            } else {
                try await circles.join(code: InviteCode.clean(code))
            }
            onDone()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Invite codes: 6 letters/digits, case-insensitive.
nonisolated enum InviteCode {
    static func clean(_ raw: String) -> String {
        String(raw.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(6))
    }
}
