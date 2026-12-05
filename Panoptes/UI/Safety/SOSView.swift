import SwiftUI

/// Emergency SOS: hold to alert contacts with live location, call 911, text phone contacts.
struct SOSView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var holdProgress: CGFloat = 0
    @State private var isHolding = false
    @State private var showComposer = false
    @State private var confirmEnd = false
    @State private var noMessages = false

    var body: some View {
        NavigationStack {
            if let safety = model.safety {
                content(safety)
                    .navigationTitle("Emergency SOS")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { dismiss() }
                        }
                    }
                    .sheet(isPresented: $showComposer) {
                        MessageComposer(recipients: safety.phoneContacts.map(\.number), body: safety.sosMessage())
                            .ignoresSafeArea()
                    }
                    .alert("Messages isn't available", isPresented: $noMessages) {
                        Button("OK", role: .cancel) {}
                    } message: {
                        Text("This device can't send text messages. Call 911 if you need help now.")
                    }
            }
        }
    }

    @ViewBuilder
    private func content(_ safety: SafetyStore) -> some View {
        VStack(spacing: 28) {
            Spacer()
            if safety.isSOSActive {
                activeBadge(safety)
            } else {
                holdButton(safety)
            }
            Text(summary(safety))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if safety.isSOSActive, let warning = undeliverableWarning {
                Label(warning, systemImage: "lock.trianglebadge.exclamationmark.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            if let error = safety.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Spacer()
            VStack(spacing: 12) {
                Button {
                    if let url = URL(string: "tel://911") { openURL(url) }
                } label: {
                    Label("Call 911", systemImage: "phone.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .tint(.red)

                if !safety.phoneContacts.isEmpty {
                    Button {
                        textContacts()
                    } label: {
                        Label(
                            "Text \(safety.phoneContacts.count == 1 ? safety.phoneContacts[0].name : "Phone Contacts")",
                            systemImage: "message.fill"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.glass)
                }

                if safety.isSOSActive {
                    Button {
                        confirmEnd = true
                    } label: {
                        Text("I'm Safe")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.glass)
                    .confirmationDialog("End SOS?", isPresented: $confirmEnd, titleVisibility: .visible) {
                        Button("End SOS") { Task { await safety.endSOS() } }
                    } message: {
                        Text("Your contacts are told you're safe and stop seeing your SOS location.")
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
        .sensoryFeedback(.success, trigger: safety.isSOSActive) { _, active in active }
    }

    /// Contacts whose phones have no encryption keys get the alert but not the location.
    private var undeliverableWarning: String? {
        guard let crypto = model.crypto, !crypto.undeliverable.isEmpty else { return nil }
        let names = crypto.undeliverable.keys.map { model.circles?.name(of: $0) ?? "Someone" }.sorted()
        let list = names.formatted(.list(type: .and))
        return names.count == 1
            ? "\(list) was alerted but can't see your location until they update Panoptes."
            : "\(list) were alerted but can't see your location until they update Panoptes."
    }

    private func holdButton(_ safety: SafetyStore) -> some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(.red.opacity(0.2), lineWidth: 10)
                Circle()
                    .trim(from: 0, to: holdProgress)
                    .stroke(.red, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Circle()
                    .fill(.red.gradient)
                    .padding(18)
                    .scaleEffect(isHolding ? 0.94 : 1)
                if safety.isStartingSOS {
                    ProgressView().tint(.white).controlSize(.large)
                } else {
                    Text("SOS")
                        .font(.system(size: 48, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 210, height: 210)
            .contentShape(.circle)
            .onLongPressGesture(minimumDuration: 3, maximumDistance: 40) {
                Task { await activate(safety) }
            } onPressingChanged: { pressing in
                isHolding = pressing
                withAnimation(pressing ? .linear(duration: 3) : .smooth(duration: 0.25)) {
                    holdProgress = pressing ? 1 : 0
                }
            }
            .sensoryFeedback(.impact(weight: .heavy), trigger: isHolding) { _, holding in holding }
            .accessibilityLabel("Emergency SOS")
            .accessibilityHint("Alerts your safety contacts with your location.")
            .accessibilityAction { Task { await activate(safety) } }

            Text("Hold for 3 seconds")
                .font(.headline)
        }
    }

    private func activeBadge(_ safety: SafetyStore) -> some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(.red.opacity(0.15))
                Circle().fill(.red.gradient).padding(28)
                VStack(spacing: 2) {
                    Image(systemName: "sos").font(.system(size: 40, weight: .bold))
                    if let start = safety.sosStartedAt {
                        Text(start, style: .timer).font(.headline.monospacedDigit())
                    }
                }
                .foregroundStyle(.white)
            }
            .frame(width: 210, height: 210)
            .phaseAnimator([false, true]) { view, phase in
                view.scaleEffect(phase ? 1.03 : 0.97)
            } animation: { _ in
                .easeInOut(duration: 1)
            }
            Text("SOS Active").font(.title2.bold())
        }
    }

    private func summary(_ safety: SafetyStore) -> String {
        let people = safety.recipients.count
        let who = people == 1 ? "1 person in your circles" : "\(people) people in your circles"
        if safety.isSOSActive {
            return "Sharing your live location with \(who) until you end the SOS."
        }
        var text = "Alerts \(who) with your live location"
        if safety.shareEmergencyInfo && !safety.emergencyInfo.isEmpty { text += " and emergency info" }
        text += "."
        if !safety.phoneContacts.isEmpty { text += " Then opens Messages to text your phone contacts." }
        return text
    }

    private func activate(_ safety: SafetyStore) async {
        await safety.startSOS()
        holdProgress = 0
        if !safety.phoneContacts.isEmpty { textContacts() }
    }

    private func textContacts() {
        if MessageComposer.canSend { showComposer = true } else { noMessages = true }
    }
}

/// Full-screen prompt while the crash countdown runs.
struct CrashCheckView: View {
    let deadline: Date
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "car.side.rear.and.collision.and.car.side.front")
                .font(.system(size: 56))
                .foregroundStyle(.red)
            Text("Were you in a crash?").font(.title.bold())
            Text("Your contacts will be alerted with your location unless you respond.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 32)
            Text(timerInterval: Date.now...deadline, countsDown: true)
                .font(.system(size: 56, weight: .bold, design: .rounded).monospacedDigit())
            Spacer()
            VStack(spacing: 12) {
                Button {
                    model.safety?.cancelCrashCountdown()
                } label: {
                    Text("I'm OK").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                Button {
                    if let url = URL(string: "tel://911") { openURL(url) }
                } label: {
                    Label("Call 911", systemImage: "phone.fill").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.glass)
                .tint(.red)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
    }
}
