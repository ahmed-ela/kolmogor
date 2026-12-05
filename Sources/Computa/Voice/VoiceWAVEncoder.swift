import Foundation

enum VoiceWAVEncoder {
    static let targetSampleRate = 16_000
    static let targetChannels = 1
    static let bitsPerSample = 16

    /// Encodes little-endian signed 16-bit PCM samples into a canonical 44-byte RIFF/WAVE container.
    static func encode(
        pcm16Data: Data,
        sampleRate: Int = targetSampleRate,
        channels: Int = targetChannels
    ) -> Data {
        let clampedRate = UInt32(max(8_000, min(96_000, sampleRate)))
        let clampedChannels = UInt16(max(1, min(2, channels)))
        let blockAlign = clampedChannels * UInt16(bitsPerSample / 8)
        let byteRate = clampedRate * UInt32(blockAlign)
        let alignedLength = (pcm16Data.count / Int(blockAlign)) * Int(blockAlign)
        let dataSize = UInt32(min(alignedLength, Int(UInt32.max) - 36))
        let riffSize = UInt32(36) + dataSize

        var output = Data(capacity: 44 + Int(dataSize))
        output.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffSize, to: &output)
        output.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        output.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &output)         // PCM fmt chunk size
        appendLittleEndian(UInt16(1), to: &output)          // AudioFormat = 1 (PCM)
        appendLittleEndian(clampedChannels, to: &output)
        appendLittleEndian(clampedRate, to: &output)
        appendLittleEndian(byteRate, to: &output)
        appendLittleEndian(blockAlign, to: &output)
        appendLittleEndian(UInt16(bitsPerSample), to: &output)
        output.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataSize, to: &output)
        if dataSize > 0 {
            output.append(pcm16Data.prefix(Int(dataSize)))
        }
        return output
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}

/// Thread-safe, bounded PCM16 audio accumulator shared between AVAudioEngine's render callback and the main actor.
final class VoiceAudioBuffer: @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let pcm16: Data
        let durationSeconds: Double
        let peakLevel: Float
        let latestLevel: Float
    }

    private let lock = NSLock()
    private let sampleRate: Int
    private let maxBytes: Int
    private var storage = Data()
    private var peakLevel: Float = 0
    private var latestLevel: Float = 0

    init(sampleRate: Int = VoiceWAVEncoder.targetSampleRate, maxDurationSeconds: Double = 300) {
        self.sampleRate = max(8_000, sampleRate)
        let bytesPerSecond = self.sampleRate * 2
        self.maxBytes = max(bytesPerSecond, Int(maxDurationSeconds * Double(bytesPerSecond)))
    }

    /// Appends PCM16 bytes. Returns `false` once the bounded duration cap has been reached.
    @discardableResult
    func append(pcm16: Data, rmsLevel: Float) -> Bool {
        lock.withLock {
            let clamped = min(1, max(0, rmsLevel))
            latestLevel = clamped
            if clamped > peakLevel { peakLevel = clamped }
            guard storage.count < maxBytes else { return false }
            let remaining = maxBytes - storage.count
            if pcm16.count <= remaining {
                storage.append(pcm16)
                return storage.count < maxBytes
            } else {
                let evenRemaining = remaining - (remaining % 2)
                if evenRemaining > 0 {
                    storage.append(pcm16.prefix(evenRemaining))
                }
                return false
            }
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            let frames = storage.count / 2
            let duration = Double(frames) / Double(sampleRate)
            return Snapshot(
                pcm16: storage,
                durationSeconds: duration,
                peakLevel: peakLevel,
                latestLevel: latestLevel
            )
        }
    }

    func reset() {
        lock.withLock {
            storage.removeAll(keepingCapacity: false)
            peakLevel = 0
            latestLevel = 0
        }
    }
}
