import Foundation

/// Extracts complete ADTS frames without decoding or changing their audio samples.
/// The supported transport is deliberately limited to one unencrypted AAC audio program.
enum MPEGTransportAudioExtractor {
    struct Format: Equatable, Sendable {
        let sampleRate: Int
        let channels: Int
    }

    struct Output: Sendable {
        let audio: Data
        let format: Format
        let sampleCount: Int
        let firstPresentationTimestamp: Int64
        var duration: TimeInterval { Double(sampleCount) / Double(format.sampleRate) }
    }

    enum Failure: LocalizedError, Equatable {
        case malformedTransport
        case unsupportedProgram
        case incompleteAudio
        case unsupportedAudio

        var errorDescription: String? {
            switch self {
            case .malformedTransport: return "音效缓存失败：音频分片损坏或不连续"
            case .unsupportedProgram: return "音效缓存仅支持单音轨、未加密的 AAC/TS 音源"
            case .incompleteAudio: return "音效缓存失败：音频分片不完整"
            case .unsupportedAudio: return "音效缓存仅支持单声道或双声道 ADTS AAC 音频"
            }
        }
    }

    static func extract(_ data: Data) throws -> Output {
        guard !data.isEmpty, data.count.isMultiple(of: 188) else { throw Failure.malformedTransport }
        var parser = Parser()
        let bytes = [UInt8](data)
        for offset in stride(from: 0, to: bytes.count, by: 188) {
            try Task.checkCancellation()
            try parser.consume(Array(bytes[offset..<(offset + 188)]))
        }
        try parser.finishPES()
        guard parser.audioPID != nil, let timestamp = parser.firstPTS else { throw Failure.incompleteAudio }
        let parsed = try validateADTS(parser.audio)
        return Output(audio: Data(parser.audio), format: parsed.format, sampleCount: parsed.samples,
                      firstPresentationTimestamp: timestamp)
    }

    private struct Parser {
        var program: Int?
        var pmtPID: Int?
        var audioPID: Int?
        var counters: [Int: Int] = [:]
        var pes: [UInt8] = []
        var audio: [UInt8] = []
        var firstPTS: Int64?

        mutating func consume(_ packet: [UInt8]) throws {
            guard packet[0] == 0x47, packet[1] & 0x80 == 0, packet[3] & 0xC0 == 0 else {
                throw Failure.malformedTransport
            }
            let pid = Int(packet[1] & 0x1F) << 8 | Int(packet[2])
            let control = (packet[3] >> 4) & 3
            guard control != 0 else { throw Failure.malformedTransport }
            var offset = 4
            if control & 2 != 0 {
                let length = Int(packet[4])
                offset += 1 + length
                guard offset <= 188 else { throw Failure.malformedTransport }
                if length > 0, packet[5] & 0x80 != 0, counters[pid] != nil {
                    throw Failure.malformedTransport
                }
            }
            guard control & 1 != 0 else { return }
            guard offset < 188 else { throw Failure.malformedTransport }
            guard pid == 0 || pid == pmtPID || pid == audioPID else { return }
            let counter = Int(packet[3] & 0x0F)
            if let previous = counters[pid], counter != (previous + 1) % 16 {
                throw Failure.malformedTransport
            }
            counters[pid] = counter
            let starts = packet[1] & 0x40 != 0
            let payload = Array(packet[offset...])
            if pid == 0 {
                try readPAT(section(payload, starts: starts, table: 0))
            } else if pid == pmtPID {
                try readPMT(section(payload, starts: starts, table: 2))
            } else {
                if starts { try finishPES() }
                guard starts || !pes.isEmpty else { throw Failure.incompleteAudio }
                pes.append(contentsOf: payload)
            }
        }

        /// A single audio program fits in one PSI packet; multipart program tables are unsupported.
        private func section(_ payload: [UInt8], starts: Bool, table: UInt8) throws -> [UInt8] {
            guard starts, let pointer = payload.first else { throw Failure.unsupportedProgram }
            let offset = Int(pointer) + 1
            guard offset + 3 <= payload.count, payload[offset] == table else { throw Failure.malformedTransport }
            let length = (Int(payload[offset + 1] & 0x0F) << 8) | Int(payload[offset + 2])
            guard length >= 9, offset + 3 + length <= payload.count else { throw Failure.unsupportedProgram }
            let value = Array(payload[offset..<(offset + 3 + length)])
            guard value[5] & 1 == 1, value[6] == 0, value[7] == 0,
                  MPEGTransportAudioExtractor.crc32(value) == 0 else {
                throw Failure.malformedTransport
            }
            return value
        }

        private mutating func readPAT(_ section: [UInt8]) throws {
            let end = section.count - 4
            guard (end - 8).isMultiple(of: 4) else { throw Failure.malformedTransport }
            var programs: [(Int, Int)] = []
            for offset in stride(from: 8, to: end, by: 4) {
                let number = Int(section[offset]) << 8 | Int(section[offset + 1])
                if number != 0 {
                    programs.append((number, Int(section[offset + 2] & 0x1F) << 8 | Int(section[offset + 3])))
                }
            }
            guard programs.count == 1 else { throw Failure.unsupportedProgram }
            let (number, pid) = programs[0]
            guard program == nil || (program == number && pmtPID == pid) else { throw Failure.unsupportedProgram }
            program = number
            pmtPID = pid
        }

        private mutating func readPMT(_ section: [UInt8]) throws {
            guard section.count >= 16, Int(section[3]) << 8 | Int(section[4]) == program else {
                throw Failure.malformedTransport
            }
            var offset = 12 + (Int(section[10] & 0x0F) << 8 | Int(section[11]))
            let end = section.count - 4
            var streams: [(UInt8, Int)] = []
            while offset < end {
                guard offset + 5 <= end else { throw Failure.malformedTransport }
                streams.append((section[offset], Int(section[offset + 1] & 0x1F) << 8 | Int(section[offset + 2])))
                offset += 5 + (Int(section[offset + 3] & 0x0F) << 8 | Int(section[offset + 4]))
            }
            guard offset == end, streams.count == 1, streams[0].0 == 0x0F else {
                throw Failure.unsupportedProgram
            }
            let pid = streams[0].1
            guard audioPID == nil || audioPID == pid else { throw Failure.unsupportedProgram }
            audioPID = pid
        }

        mutating func finishPES() throws {
            guard !pes.isEmpty else { return }
            guard pes.count >= 14, pes.starts(with: [0, 0, 1]), (0xC0...0xDF).contains(pes[3]),
                  pes[6] & 0xC0 == 0x80, pes[6] & 0x30 == 0 else { throw Failure.malformedTransport }
            let length = Int(pes[4]) << 8 | Int(pes[5])
            let headerLength = Int(pes[8])
            guard length > 0, pes.count == length + 6, headerLength >= 5,
                  9 + headerLength < pes.count, pes[7] & 0x80 != 0,
                  pes[9] & 1 == 1, pes[11] & 1 == 1, pes[13] & 1 == 1 else {
                throw Failure.incompleteAudio
            }
            if firstPTS == nil {
                firstPTS = Int64(pes[9] & 0x0E) << 29 | Int64(pes[10]) << 22
                    | Int64(pes[11] & 0xFE) << 14 | Int64(pes[12]) << 7 | Int64(pes[13] >> 1)
            }
            audio.append(contentsOf: pes[(9 + headerLength)...])
            pes.removeAll(keepingCapacity: true)
        }
    }

    private static func validateADTS(_ bytes: [UInt8]) throws -> (format: Format, samples: Int) {
        let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
        var offset = 0
        var format: Format?
        var frames = 0
        while offset < bytes.count {
            guard offset + 7 <= bytes.count, bytes[offset] == 0xFF, bytes[offset + 1] & 0xF6 == 0xF0 else {
                throw Failure.incompleteAudio
            }
            let rateIndex = Int((bytes[offset + 2] >> 2) & 0x0F)
            let channels = Int(bytes[offset + 2] & 1) << 2 | Int(bytes[offset + 3] >> 6)
            guard bytes[offset + 2] >> 6 == 1, rateIndex < rates.count, (1...2).contains(channels),
                  bytes[offset + 6] & 3 == 0 else { throw Failure.unsupportedAudio }
            let candidate = Format(sampleRate: rates[rateIndex], channels: channels)
            guard format == nil || format == candidate else { throw Failure.unsupportedAudio }
            format = candidate
            let length = Int(bytes[offset + 3] & 3) << 11 | Int(bytes[offset + 4]) << 3 | Int(bytes[offset + 5] >> 5)
            let header = bytes[offset + 1] & 1 == 1 ? 7 : 9
            guard length > header, offset + length <= bytes.count else { throw Failure.incompleteAudio }
            offset += length
            frames += 1
        }
        guard let format, frames > 0 else { throw Failure.incompleteAudio }
        return (format, frames * 1024)
    }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var value = UInt32.max
        for byte in bytes {
            value ^= UInt32(byte) << 24
            for _ in 0..<8 { value = value & 0x8000_0000 == 0 ? value << 1 : (value << 1) ^ 0x04C1_1DB7 }
        }
        return value
    }
}
