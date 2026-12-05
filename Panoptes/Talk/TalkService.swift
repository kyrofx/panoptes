@preconcurrency import AVFoundation
import CoreLocation
import Observation
import UIKit

/// Push to talk: hold to send your voice to a person or circle; incoming voice plays from
/// the direction of the speaker (spatial audio, best with headphones).
///
/// Audio streams over the realtime socket as `talk_*` messages. With Apple's Push to Talk
/// framework available (a real device with the entitlement, signed in to the server), the
/// selected circle is also a system channel, so talking works from the Lock Screen and
/// incoming audio arrives while the app is closed.
@Observable
final class TalkService {
    /// Who I'm talking to, while transmitting.
    private(set) var transmittingTo: String?
    /// Who is talking to me, while receiving.
    private(set) var speakerID: String?
    private(set) var microphoneDenied = false
    private(set) var isSystemChannelJoined = false

    var isBusy: Bool { transmittingTo != nil || speakerID != nil }

    @ObservationIgnored private let backend: PanoptesBackend
    @ObservationIgnored private let circles: CircleStore
    @ObservationIgnored private let location: LocationService
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private var capture: AVAudioEngine?
    @ObservationIgnored private var outgoing: (session: String, seq: Int)?
    @ObservationIgnored private var pendingTarget: (recipient: Recipient, name: String)?
    @ObservationIgnored private let playback = AVAudioEngine()
    @ObservationIgnored private let environment = AVAudioEnvironmentNode()
    @ObservationIgnored private let player = AVAudioPlayerNode()
    @ObservationIgnored private var playbackReady = false
    @ObservationIgnored private var incomingSession: String?
    @ObservationIgnored private let heading = HeadingTracker()
    @ObservationIgnored private var ptt: PTTChannel?

    init(backend: PanoptesBackend, circles: CircleStore, location: LocationService, isDemo: Bool) {
        self.backend = backend
        self.circles = circles
        self.location = location
        self.isDemo = isDemo
    }

    // MARK: System channel

    /// Sets up Apple's Push to Talk channel for `circleName`. Silently does nothing where
    /// the framework isn't available (simulator, demo, missing entitlement).
    func setUpSystemChannel(circleName: String) async {
        #if targetEnvironment(simulator)
        return
        #else
        guard !isDemo, ptt == nil else {
            ptt?.join(name: circleName)
            return
        }
        let channel = PTTChannel { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        do {
            try await channel.setUp()
            ptt = channel
            channel.join(name: circleName)
        } catch {
            ptt = nil
        }
        #endif
    }

    private func handle(_ event: PTTChannel.Event) {
        switch event {
        case .joined: isSystemChannelJoined = true
        case .left: isSystemChannelJoined = false
        case .beginTransmitting:
            // From the system UI or our own request: talk to the selected circle unless a target is pending.
            if transmittingTo == nil {
                let target = pendingTarget ?? circles.selectedCircle.map { (.circle($0.id), $0.name) }
                if let target { beginSession(to: target.recipient, name: target.name) }
            }
        case .endTransmitting:
            finishTransmitting()
        case .audioActivated:
            if outgoing != nil { startCapture() }
            if let session = incomingSession { Task { await fetchBufferedAudio(session) } }
        case .audioDeactivated:
            stopCapture()
        case .pushToken(let token):
            PushRegistrar.pttToken = token
        case .incoming(let session, let from):
            incomingSession = session
            speakerID = from
        }
    }

    // MARK: Transmitting

    func startTalking(to recipient: Recipient, name: String) async {
        guard !isBusy else { return }
        guard await AVAudioApplication.requestRecordPermission() else {
            microphoneDenied = true
            return
        }
        microphoneDenied = false
        if let ptt, isSystemChannelJoined, recipient.circleId == circles.selectedCircle?.id {
            // The system activates the audio session, then calls back to start capture.
            pendingTarget = (recipient, name)
            ptt.beginTransmitting()
        } else {
            configureSession()
            beginSession(to: recipient, name: name)
            startCapture()
        }
    }

    func stopTalking() {
        if let ptt, isSystemChannelJoined, pendingTarget != nil {
            ptt.stopTransmitting()
        } else {
            finishTransmitting()
        }
    }

    private func beginSession(to recipient: Recipient, name: String) {
        let id = UUID().uuidString
        backend.sendTalk(
            start: TalkStart(
                sessionId: id, fromUserId: circles.meID, circleId: recipient.circleId,
                toUserIds: recipient.userId.map { [$0] }, sampleRate: 16_000))
        outgoing = (id, 0)
        transmittingTo = name
    }

    private func finishTransmitting() {
        stopCapture()
        if let outgoing { backend.sendTalk(end: TalkEnd(sessionId: outgoing.session)) }
        outgoing = nil
        pendingTarget = nil
        transmittingTo = nil
    }

    private func startCapture() {
        guard capture == nil else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0,
            let tap = TalkAudioCodec.makeTap(
                from: format,
                deliver: { [weak self] data in
                    Task { @MainActor in self?.sendChunk(data) }
                })
        else { return }
        input.installTap(onBus: 0, bufferSize: 3200, format: format, block: tap)
        do {
            try engine.start()
            capture = engine
        } catch {
            input.removeTap(onBus: 0)
        }
    }

    private func stopCapture() {
        capture?.inputNode.removeTap(onBus: 0)
        capture?.stop()
        capture = nil
    }

    private func sendChunk(_ data: Data) {
        guard let current = outgoing else { return }
        backend.sendTalk(audio: TalkAudio(sessionId: current.session, seq: current.seq, pcm: data))
        outgoing?.seq += 1
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        try? session.setActive(true)
    }

    // MARK: Receiving

    func handle(_ event: ServerEvent) {
        switch event {
        case .talkStart(let start):
            guard start.fromUserId != circles.meID else { return }
            incomingSession = start.sessionId
            speakerID = start.fromUserId
            ptt?.setActiveSpeaker(circles.name(of: start.fromUserId))
            if ptt == nil || !isSystemChannelJoined { configureSession() }
            preparePlayback(from: start.fromUserId)
            if isDemo { Task { await playDemoReply(session: start.sessionId) } }
        case .talkAudio(let audio):
            guard audio.sessionId == incomingSession, let buffer = TalkAudioCodec.decode(audio.pcm) else { return }
            player.scheduleBuffer(buffer, completionHandler: nil)
        case .talkEnd(let end):
            guard end.sessionId == incomingSession, !isDemo else { return }
            finishReceiving(end.sessionId)
        default:
            break
        }
    }

    /// Audio the server buffered while the app was asleep (after a Push to Talk push).
    private func fetchBufferedAudio(_ session: String) async {
        guard let chunks = try? await backend.talkAudio(sessionID: session) else { return }
        if let speakerID { preparePlayback(from: speakerID) }
        for chunk in chunks.sorted(by: { $0.seq < $1.seq }) {
            if let buffer = TalkAudioCodec.decode(chunk.pcm) { player.scheduleBuffer(buffer, completionHandler: nil) }
        }
        finishReceiving(session)
    }

    /// Plays everything queued, then clears the speaker.
    private func finishReceiving(_ session: String) {
        guard playbackReady else {
            endReceiving(session)
            return
        }
        let silence = AVAudioPCMBuffer(pcmFormat: TalkAudioCodec.playFormat, frameCapacity: 800)!
        silence.frameLength = 800
        player.scheduleBuffer(
            silence, completionCallbackType: .dataPlayedBack,
            completionHandler: TalkAudioCodec.completion { [weak self] in
                Task { @MainActor in self?.endReceiving(session) }
            })
    }

    private func endReceiving(_ session: String) {
        guard incomingSession == session else { return }
        incomingSession = nil
        speakerID = nil
        heading.stop()
        ptt?.setActiveSpeaker(nil)
    }

    private func preparePlayback(from userID: String) {
        if !playbackReady {
            playback.attach(environment)
            playback.attach(player)
            playback.connect(player, to: environment, format: TalkAudioCodec.playFormat)
            playback.connect(environment, to: playback.mainMixerNode, format: nil)
            player.renderingAlgorithm = .HRTFHQ
            // Distance is mapped to 1–16 virtual meters (see position(speaker:)): about −3 dB at
            // 500 m and −14 dB at 3 km or more, so far friends stay audible.
            environment.distanceAttenuationParameters.distanceAttenuationModel = .inverse
            environment.distanceAttenuationParameters.referenceDistance = 2
            environment.distanceAttenuationParameters.maximumDistance = 16
            environment.distanceAttenuationParameters.rolloffFactor = 0.6
            playbackReady = true
        }
        if !playback.isRunning { try? playback.start() }
        heading.start()
        position(speaker: userID)
        if !player.isPlaying { player.play() }
    }

    /// Places the voice in the speaker's direction relative to where I'm facing, farther
    /// away (quieter) the farther they really are.
    private func position(speaker userID: String) {
        guard let me = location.location, let them = circles.locations[userID]?.clLocation else {
            player.position = AVAudio3DPoint(x: 0, y: 0, z: -1)
            return
        }
        let relative = (me.coordinate.bearing(to: them.coordinate) - (heading.degrees ?? 0)) * .pi / 180
        let radius = 1 + min(me.distance(from: them), 3000) / 3000 * 15
        player.position = AVAudio3DPoint(x: Float(sin(relative) * radius), y: 0, z: Float(-cos(relative) * radius))
    }

    private func playDemoReply(session: String) async {
        let replies = ["Got it, see you in a few.", "On my way now.", "Sounds good. I'm by the library."]
        let buffers = await TalkAudioCodec.speak(replies.randomElement()!)
        guard incomingSession == session, let first = buffers.first else {
            endReceiving(session)
            return
        }
        // Speech comes in its own format; play it through a second spatial node.
        let voice = AVAudioPlayerNode()
        playback.attach(voice)
        playback.connect(voice, to: environment, format: first.format)
        voice.renderingAlgorithm = .HRTFHQ
        voice.position = player.position
        if !playback.isRunning { try? playback.start() }
        for (index, buffer) in buffers.enumerated() {
            if index == buffers.count - 1 {
                voice.scheduleBuffer(
                    buffer, completionCallbackType: .dataPlayedBack,
                    completionHandler: TalkAudioCodec.completion { [weak self] in
                        Task { @MainActor in
                            self?.playback.detach(voice)
                            self?.endReceiving(session)
                        }
                    })
            } else {
                voice.scheduleBuffer(buffer, completionHandler: nil)
            }
        }
        voice.play()
    }

    func shutDown() {
        finishTransmitting()
        ptt?.leave()
        player.stop()
        playback.stop()
        heading.stop()
    }
}

/// Compass heading while receiving, for spatial audio direction.
final class HeadingTracker: NSObject, CLLocationManagerDelegate {
    private(set) var degrees: Double?
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
    }

    func start() {
        guard CLLocationManager.headingAvailable() else { return }
        manager.startUpdatingHeading()
    }

    func stop() {
        manager.stopUpdatingHeading()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let value = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        MainActor.assumeIsolated { degrees = value }
    }
}
