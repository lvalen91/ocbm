import AudioToolbox
import Foundation

/// Emits one raw AAC-ELD access unit per 30 ms of mono PCM16LE.
// The capture tap accesses the converter only under MicCapture's transmit lock.
final class HostEldEncoder: @unchecked Sendable {
    static let pcmBytesPerFrame = Int(OCBM.hostEldFrameSamples) * MemoryLayout<Int16>.size
    // iOS derives this configuration from the SETUP audio format. It receives no cookie.
    private static let expectedASC: [UInt8] = [0xf8, 0xf0, 0x30, 0x00]

    private static let hardwareManufacturer: UInt32 = 0x6170_6877 // aphw
    private static let softwareManufacturer: UInt32 = 0x6170_706c // appl
    private static let components = encoderComponents()

    static let availableBackend: String? = HostEldEncoder()?.backend

    /// Settings ▸ Vehicle ▸ Audio "Encode mic on this Mac". Off: never request host encoding, so the
    /// adapter encodes the PCM uplink itself. Written by Settings Save; read at each SUBSCRIBE (Save re-subscribes).
    static let enabledDefaultsKey = "hostMicEldEnabled"
    static var userEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }
    private let converter: AudioConverterRef
    private let inputBuffer: UnsafeMutableRawPointer
    let backend: String

    init?() {
        let inputBuffer = UnsafeMutableRawPointer.allocate(byteCount: Self.pcmBytesPerFrame,
                                                          alignment: MemoryLayout<Int16>.alignment)
        for component in Self.components {
            if let converter = Self.makeConverter(for: component, inputBuffer: inputBuffer) {
                self.converter = converter
                self.inputBuffer = inputBuffer
                backend = component.mManufacturer == Self.hardwareManufacturer ? "hardware" : "software"
                return
            }
        }
        inputBuffer.deallocate()
        return nil
    }

    deinit {
        AudioConverterDispose(converter)
        inputBuffer.deallocate()
    }

    private static func encoderComponents() -> [AudioClassDescription] {
        let property = kAudioFormatProperty_Encoders
        var format = kAudioFormatMPEG4AAC_ELD
        let formatBytes = UInt32(MemoryLayout<AudioFormatID>.size)
        let stride = MemoryLayout<AudioClassDescription>.stride
        var count: UInt32 = 0
        guard AudioFormatGetPropertyInfo(property, formatBytes, &format, &count) == noErr,
              Int(count) >= stride, Int(count) % stride == 0 else { return [] }
        var descriptions = [AudioClassDescription](repeating: AudioClassDescription(), count: Int(count) / stride)
        guard descriptions.withUnsafeMutableBufferPointer({
            AudioFormatGetProperty(property, formatBytes, &format, &count, $0.baseAddress!)
        }) == noErr else { return [] }
        let available = descriptions.prefix(Int(count) / stride)
        return available.filter { $0.mManufacturer == hardwareManufacturer }
            + available.filter { $0.mManufacturer == softwareManufacturer }
    }

    private static func makeConverter(for component: AudioClassDescription,
                                      inputBuffer: UnsafeMutableRawPointer) -> AudioConverterRef? {
        let rate = Double(OCBM.hostEldRate)
        var pcm = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(OCBM.hostEldFrameSamples), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        var ref: AudioConverterRef?
        var description = component
        guard AudioConverterNewSpecific(&pcm, &output, 1, &description, &ref) == noErr,
              let ref else { return nil }

        var bitrate: UInt32 = 48_000
        var outputBytes = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioConverterSetProperty(ref, kAudioConverterEncodeBitRate,
                                        UInt32(MemoryLayout<UInt32>.size), &bitrate) == noErr,
              AudioConverterGetProperty(ref, kAudioConverterCurrentOutputStreamDescription,
                                        &outputBytes, &output) == noErr,
              output.mSampleRate == rate, output.mFormatID == kAudioFormatMPEG4AAC_ELD,
              output.mFramesPerPacket == UInt32(OCBM.hostEldFrameSamples), output.mChannelsPerFrame == 1,
              Self.hasExpectedCookie(ref),
              packet(from: Data(count: pcmBytesPerFrame), using: ref, inputBuffer: inputBuffer) != nil,
              AudioConverterReset(ref) == noErr else {
            AudioConverterDispose(ref)
            return nil
        }
        return ref
    }

    private static func hasExpectedCookie(_ ref: AudioConverterRef) -> Bool {
        let property = kAudioConverterCompressionMagicCookie
        var count: UInt32 = 0
        guard AudioConverterGetPropertyInfo(ref, property, &count, nil) == noErr,
              (1...1024).contains(count) else { return false }
        var cookie = [UInt8](repeating: 0, count: Int(count))
        guard cookie.withUnsafeMutableBytes({
            AudioConverterGetProperty(ref, property, &count, $0.baseAddress!)
        }) == noErr else { return false }
        return hasExpectedConfiguration(Array(cookie.prefix(Int(count))))
    }

    private static func hasExpectedConfiguration(_ cookie: [UInt8]) -> Bool {
        if cookie == expectedASC { return true }
        // AudioToolbox wraps the ASC in ES_Descriptor, DecoderConfigDescriptor, then
        // DecoderSpecificInfo. Each MPEG-4 descriptor has a base-128 length.
        guard let es = descriptor(cookie, at: 0, tag: 0x03), es.count >= 3,
              cookie[es.lowerBound + 2] == 0,
              let decoder = descriptor(cookie, at: es.lowerBound + 3, tag: 0x04),
              decoder.upperBound <= es.upperBound, decoder.count >= 13,
              let asc = descriptor(cookie, at: decoder.lowerBound + 13, tag: 0x05),
              asc.upperBound <= decoder.upperBound else { return false }
        return cookie[asc].elementsEqual(expectedASC)
    }

    private static func descriptor(_ bytes: [UInt8], at offset: Int, tag: UInt8) -> Range<Int>? {
        guard offset < bytes.count, bytes[offset] == tag else { return nil }
        var length = 0
        for index in (offset + 1)..<min(bytes.count, offset + 5) {
            let byte = bytes[index]
            length = (length << 7) | Int(byte & 0x7f)
            if byte & 0x80 == 0 {
                let start = index + 1
                guard length <= bytes.count - start else { return nil }
                return start..<(start + length)
            }
        }
        return nil
    }

    private struct Input {
        let bytes: UnsafeRawPointer
        let buffer: UnsafeMutableRawPointer
        var consumed = 0
    }

    func packet(from pcm: Data) -> Data? {
        Self.packet(from: pcm, using: converter, inputBuffer: inputBuffer)
    }

    private static func packet(from pcm: Data, using converter: AudioConverterRef,
                               inputBuffer: UnsafeMutableRawPointer) -> Data? {
        guard pcm.count == Self.pcmBytesPerFrame else { return nil }
        var packetCount: UInt32 = 1
        var description = AudioStreamPacketDescription()
        var output = Data(count: OCBM.hostEldMaxAu)
        let status = output.withUnsafeMutableBytes { dst in
            pcm.withUnsafeBytes { src in
                var input = Input(bytes: src.baseAddress!, buffer: inputBuffer)
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(dst.count), mData: dst.baseAddress))
                let result = withUnsafeMutablePointer(to: &input) {
                    AudioConverterFillComplexBuffer(converter, Self.providePCM, $0,
                                                    &packetCount, &buffers, &description)
                }
                return input.consumed == Int(OCBM.hostEldFrameSamples) ? result : kAudio_ParamError
            }
        }
        let size = Int(description.mDataByteSize)
        guard status == noErr, packetCount == 1, description.mStartOffset == 0,
              (1...output.count).contains(size) else { return nil }
        return Data(output.prefix(size))
    }

    private static let providePCM: AudioConverterComplexInputDataProc = {
        _, requested, buffers, _, context in
        guard let context else { return kAudio_ParamError }
        let input = context.assumingMemoryBound(to: Input.self)
        let count = min(Int(requested.pointee), Int(OCBM.hostEldFrameSamples) - input.pointee.consumed)
        // A full PCM frame was supplied. A subsequent pull may retry the next frame.
        guard count > 0 else {
            requested.pointee = 0
            return kAudioConverterErr_UnspecifiedError
        }
        // AudioToolbox may retain the supplied buffer until its next input callback.
        // Keep the storage for the converter's lifetime and refill it only on that callback.
        if input.pointee.consumed == 0 {
            input.pointee.buffer.copyMemory(from: input.pointee.bytes, byteCount: pcmBytesPerFrame)
        }
        buffers.pointee.mNumberBuffers = 1
        buffers.pointee.mBuffers = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(count * 2),
            mData: input.pointee.buffer.advanced(by: input.pointee.consumed * 2))
        requested.pointee = UInt32(count)
        input.pointee.consumed += count
        return noErr
    }
}

#if DEBUG
/// Explicit bench input. Accept only bounded, native-format PCM WAV; no macOS audio input is involved.
struct DebugMicFixture: Sendable {
    let pcm: Data
    let output: URL?

    enum Failure: Error {
        case invalidPath, malformedWav, wrongFormat, invalidDuration
    }

    static func load(path: String, outputPath: String?) throws -> DebugMicFixture {
        guard path.hasPrefix("/"), outputPath?.hasPrefix("/") != false else { throw Failure.invalidPath }
        let source = URL(fileURLWithPath: path)
        let output = outputPath.map { URL(fileURLWithPath: $0) }
        let file = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let limit = 20 * Int(OCBM.hostEldRate) * 2 + 65_536
        guard file.isRegularFile == true, let size = file.fileSize, (44...limit).contains(size) else {
            throw Failure.invalidDuration
        }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        guard let contents = try handle.read(upToCount: limit + 1), contents.count <= limit else {
            throw Failure.invalidDuration
        }
        return try DebugMicFixture(pcm: pcmWav([UInt8](contents)), output: output)
    }

    static func pcmWav(_ bytes: [UInt8]) throws -> Data {
        guard bytes.count >= 44, bytes[0..<4].elementsEqual("RIFF".utf8),
              bytes[8..<12].elementsEqual("WAVE".utf8) else { throw Failure.malformedWav }
        let end = Int(OCBM.readLE32(bytes, 4)) + 8
        guard end == bytes.count else { throw Failure.malformedWav }
        var cursor = 12
        var formatOK = false
        var audio: Range<Int>?
        while cursor + 8 <= end {
            let id = bytes[cursor..<(cursor + 4)]
            let size = Int(OCBM.readLE32(bytes, cursor + 4))
            let start = cursor + 8
            let afterChunk = start + size
            guard afterChunk + size % 2 <= end else { throw Failure.malformedWav }
            if id.elementsEqual("fmt ".utf8) {
                guard !formatOK, size >= 16, OCBM.readLE16(bytes, start) == 1,
                      OCBM.readLE16(bytes, start + 2) == 1,
                      OCBM.readLE32(bytes, start + 4) == OCBM.hostEldRate,
                      OCBM.readLE32(bytes, start + 8) == OCBM.hostEldRate * 2,
                      OCBM.readLE16(bytes, start + 12) == 2,
                      OCBM.readLE16(bytes, start + 14) == 16 else { throw Failure.wrongFormat }
                formatOK = true
            } else if id.elementsEqual("data".utf8) {
                guard audio == nil else { throw Failure.malformedWav }
                audio = start..<afterChunk
            }
            cursor = afterChunk + size % 2
        }
        guard cursor == end, formatOK, let audio, audio.count.isMultiple(of: 2) else {
            throw Failure.malformedWav
        }
        let bytesPerSecond = Int(OCBM.hostEldRate) * 2
        guard (bytesPerSecond...(20 * bytesPerSecond)).contains(audio.count) else {
            throw Failure.invalidDuration
        }
        return Data(bytes[audio])
    }
}
#endif
