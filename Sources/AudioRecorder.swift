import AVFoundation
import Combine

final class AudioRecorder: ObservableObject {
    @Published private(set) var isRecording = false

    private var audioEngine: AVAudioEngine?
    private var audioData = Data()
    private let lock = NSLock()
    private var chunkHandler: ((Data) -> Void)?

    /// Called from the audio tap thread with each converted 16kHz mono s16le chunk.
    var onAudioChunk: ((Data) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return chunkHandler
        }
        set {
            lock.lock()
            chunkHandler = newValue
            lock.unlock()
        }
    }

    /// Atomically hands everything recorded so far to `replay` and makes `handler` the chunk sink.
    /// Both happen under the lock the tap holds while appending a chunk and reading the sink, so each
    /// chunk is either in the replayed audio or delivered to `handler`, never both and never neither,
    /// and `handler` only sees chunks recorded after the replay. `replay` runs under the lock: it must
    /// only enqueue work (e.g. `SonioxStreamingSession.append`) and never touch this recorder.
    /// Returns the number of bytes replayed.
    @discardableResult
    func switchChunkSink(replayingRecordedAudioTo replay: (Data) -> Void, handler: ((Data) -> Void)?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        replay(audioData)
        chunkHandler = handler
        return audioData.count
    }

    /// Bytes recorded so far (16kHz mono s16le).
    var recordedByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return audioData.count
    }

    func startRecording() throws {
        guard !isRecording else { return }

        // Request microphone permission
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            let semaphore = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                semaphore.signal()
            }
            semaphore.wait()
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                throw RecorderError.microphonePermissionDenied
            }
        case .denied, .restricted:
            throw RecorderError.microphonePermissionDenied
        case .authorized:
            break
        @unknown default:
            break
        }

        lock.lock()
        audioData = Data()
        lock.unlock()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        // Target format: 16kHz, mono, Int16
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        ) else {
            throw RecorderError.formatError
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw RecorderError.formatError
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }

            let frameCount = AVAudioFrameCount(
                Double(buffer.frameLength) * 16000.0 / inputFormat.sampleRate
            )
            guard frameCount > 0 else { return }

            guard let convertedBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: frameCount
            ) else { return }

            var error: NSError?
            var inputConsumed = false
            let status = converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
                // Feed this tap buffer exactly once
                if inputConsumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                inputConsumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, error == nil else { return }

            if let channelData = convertedBuffer.int16ChannelData {
                let byteCount = Int(convertedBuffer.frameLength) * MemoryLayout<Int16>.size
                self.deliverConvertedChunk(Data(bytes: channelData[0], count: byteCount))
            }
        }

        engine.prepare()
        try engine.start()
        audioEngine = engine
        isRecording = true
    }

    /// Tap thread: records a converted chunk and hands it to the current sink. Appending and reading the
    /// sink share one lock section, which `switchChunkSink` relies on. Internal for the test harness.
    func deliverConvertedChunk(_ bytes: Data) {
        lock.lock()
        audioData.append(bytes)
        let handler = chunkHandler
        lock.unlock()
        handler?(bytes)
    }

    func stopRecording() -> Data {
        guard isRecording else { return Data() }
        isRecording = false

        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil

        lock.lock()
        let result = audioData
        audioData = Data()
        lock.unlock()
        return result
    }

    func cancelRecording() {
        guard isRecording else { return }
        isRecording = false

        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil

        lock.lock()
        audioData = Data()
        lock.unlock()
    }

    enum RecorderError: LocalizedError {
        case microphonePermissionDenied
        case formatError

        var errorDescription: String? {
            switch self {
            case .microphonePermissionDenied:
                return "마이크 접근 권한이 거부되었습니다. 시스템 설정에서 허용해주세요."
            case .formatError:
                return "오디오 포맷을 설정할 수 없습니다."
            }
        }
    }
}

struct WAVTooLargeError: LocalizedError {
    var errorDescription: String? { "녹음이 너무 길어 WAV 파일로 저장할 수 없습니다." }
}

/// A WAV file (RIFF, PCM) holding 16kHz mono s16le samples, as recorded by `AudioRecorder`.
/// Throws for audio beyond the format's 4 GiB size fields (~37 hours).
func wavFileData(pcm16kMono pcm: Data) throws -> Data {
    guard pcm.count <= Int(UInt32.max) - 36 else { throw WAVTooLargeError() }
    func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    func le16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    let sampleRate: UInt32 = 16000
    let channels: UInt16 = 1
    let bitsPerSample: UInt16 = 16
    let blockAlign = channels * bitsPerSample / 8
    var data = Data()
    data.append(contentsOf: Array("RIFF".utf8))
    data.append(le32(UInt32(36 + pcm.count)))
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    data.append(le32(16))
    data.append(le16(1)) // PCM
    data.append(le16(channels))
    data.append(le32(sampleRate))
    data.append(le32(sampleRate * UInt32(blockAlign)))
    data.append(le16(blockAlign))
    data.append(le16(bitsPerSample))
    data.append(contentsOf: Array("data".utf8))
    data.append(le32(UInt32(pcm.count)))
    data.append(pcm)
    return data
}
