@preconcurrency import AVFoundation

/// Audio helpers that run on audio threads, so nothing here is main-actor isolated.
nonisolated enum TalkAudioCodec {
    /// Wire format: 16 kHz mono 16-bit little-endian PCM.
    static let wireFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    /// Playback format: the same rate as float, which spatial mixing needs.
    static let playFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

    /// A microphone tap that converts each buffer to wire PCM and hands it to `deliver`.
    static func makeTap(from input: AVAudioFormat, deliver: @escaping @Sendable (Data) -> Void) -> AVAudioNodeTapBlock? {
        guard let encoder = PCMEncoder(from: input) else { return nil }
        return { buffer, _ in
            if let data = encoder.encode(buffer) { deliver(data) }
        }
    }

    static func decode(_ data: Data) -> AVAudioPCMBuffer? {
        let frames = data.count / 2
        guard frames > 0,
            let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(frames)),
            let channel = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for index in 0..<frames { channel[index] = Float(Int16(littleEndian: samples[index])) / 32_768 }
        }
        return buffer
    }

    static func completion(_ action: @escaping @Sendable () -> Void) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { _ in action() }
    }

    /// Renders text to audio buffers with the system voice (demo replies).
    static func speak(_ text: String) async -> [AVAudioPCMBuffer] {
        let box = SpeechBox()
        return await withCheckedContinuation { (continuation: CheckedContinuation<BufferList, Never>) in
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
            box.synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    box.finish { continuation.resume(returning: $0) }
                } else {
                    box.append(pcm)
                }
            }
            // Never hang if the synthesizer produces nothing.
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                box.finish { continuation.resume(returning: $0) }
            }
        }.buffers
    }

    struct BufferList: @unchecked Sendable { let buffers: [AVAudioPCMBuffer] }

    final class SpeechBox: @unchecked Sendable {
        let synthesizer = AVSpeechSynthesizer()
        private var buffers: [AVAudioPCMBuffer] = []
        private var done = false
        private let lock = NSLock()

        func append(_ buffer: AVAudioPCMBuffer) {
            lock.withLock { buffers.append(buffer) }
        }

        func finish(_ resume: (BufferList) -> Void) {
            let result: BufferList? = lock.withLock {
                guard !done else { return nil }
                done = true
                return BufferList(buffers: buffers)
            }
            if let result { resume(result) }
        }
    }
}

/// Converts microphone buffers to wire PCM.
nonisolated final class PCMEncoder: @unchecked Sendable {
    private let converter: AVAudioConverter

    init?(from input: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: input, to: TalkAudioCodec.wireFormat) else { return nil }
        self.converter = converter
    }

    func encode(_ buffer: AVAudioPCMBuffer) -> Data? {
        let ratio = TalkAudioCodec.wireFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: TalkAudioCodec.wireFormat, frameCapacity: capacity) else { return nil }
        let supplied = Flag()
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied.value {
                status.pointee = .noDataNow
                return nil
            }
            supplied.value = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, output.frameLength > 0, let samples = output.int16ChannelData?[0] else { return nil }
        return Data(bytes: samples, count: Int(output.frameLength) * 2)
    }

    private final class Flag: @unchecked Sendable { var value = false }
}
