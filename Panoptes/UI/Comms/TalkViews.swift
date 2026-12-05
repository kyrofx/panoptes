import SwiftUI

/// Press and hold to talk; release to send.
struct HoldToTalkButton: View {
    let recipient: Recipient
    let name: String
    var compact = false

    @Environment(AppModel.self) private var model
    @State private var isPressed = false

    var body: some View {
        let talking = model.talk?.transmittingTo != nil && isPressed
        Label(talking ? "Talking…" : (compact ? "Talk" : "Hold to Talk"), systemImage: talking ? "waveform" : "mic.fill")
            .symbolEffect(.variableColor.iterative, isActive: talking)
            .font(compact ? .caption.weight(.medium) : .body.weight(.medium))
            .labelStyle(TalkLabelStyle(compact: compact))
            .frame(maxWidth: .infinity)
            .padding(.vertical, compact ? 10 : 12)
            .foregroundStyle(talking ? Color.white : Color.primary)
            .glassEffect(talking ? .regular.tint(.orange).interactive() : .regular.interactive(), in: .capsule)
            .contentShape(.capsule)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        Task { await model.talk?.startTalking(to: recipient, name: name) }
                    }
                    .onEnded { _ in
                        isPressed = false
                        model.talk?.stopTalking()
                    }
            )
            .sensoryFeedback(.impact, trigger: isPressed)
            .accessibilityLabel("Talk to \(name)")
            .accessibilityHint("Press and hold to talk, release to send.")
            .disabled(model.talk?.speakerID != nil)
    }
}

private struct TalkLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact {
            VStack(spacing: 4) {
                configuration.icon.font(.title2).frame(height: 28)
                configuration.title
            }
        } else {
            HStack(spacing: 8) {
                configuration.icon
                configuration.title
            }
        }
    }
}

/// Shown over the map while someone is talking to me, or I'm talking.
struct TalkBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let talk = model.talk {
            if let speaker = talk.speakerID {
                banner(symbol: "speaker.wave.2.fill", text: "\(model.circles?.name(of: speaker) ?? "Someone") is talking")
            } else if let target = talk.transmittingTo {
                banner(symbol: "mic.fill", text: "Talking to \(target)")
            } else if talk.microphoneDenied {
                banner(symbol: "mic.slash.fill", text: "Allow the microphone in Settings to talk")
            }
        }
    }

    private func banner(symbol: String, text: String) -> some View {
        Label(text, systemImage: symbol)
            .symbolEffect(.variableColor.iterative)
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular.tint(.orange.opacity(0.4)), in: .capsule)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}
