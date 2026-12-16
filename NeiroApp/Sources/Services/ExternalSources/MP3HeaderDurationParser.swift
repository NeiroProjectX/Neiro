import Foundation

/// 从音频前部字节切片解析 ID3v2 偏移与 MPEG 音频帧时长（优先 Xing/Info/VBRI，回退 CBR 比特率估算），并支持读取内嵌 CHAP 章节。
enum MP3HeaderDurationParser {
    struct EmbeddedChapter: Equatable, Sendable {
        let title: String
        let startTime: Double
        let endTime: Double
    }
    /// 先检 ID3v2 头长：若前部切片尚未越过标签体，调用方可据此再取标签尾部之后的切片。
    static func id3v2TagEndOffset(in prefix: Data) -> Int? {
        guard prefix.count >= 10,
              prefix[prefix.startIndex] == 0x49,     // 'I'
              prefix[prefix.startIndex + 1] == 0x44, // 'D'
              prefix[prefix.startIndex + 2] == 0x33  // '3'
        else { return nil }
        let b0 = Int(prefix[prefix.startIndex + 6] & 0x7F)
        let b1 = Int(prefix[prefix.startIndex + 7] & 0x7F)
        let b2 = Int(prefix[prefix.startIndex + 8] & 0x7F)
        let b3 = Int(prefix[prefix.startIndex + 9] & 0x7F)
        let size = (b0 << 21) | (b1 << 14) | (b2 << 7) | b3
        let hasFooter = (prefix[prefix.startIndex + 5] & 0x10) != 0
        return 10 + size + (hasFooter ? 10 : 0)
    }

    /// 估算时长（秒）；`sliceOffset` 为传入字节切片在整轨文件中的起始偏移，`totalFileBytes` 用于 CBR 回退与扣除标签大小。
    static func estimateDuration(from slice: Data, sliceOffset: Int = 0, totalFileBytes: Int?) -> Double? {
        let bytes = Array(slice)
        var startInSlice = 0
        var audioStartOffset = sliceOffset
        if sliceOffset == 0, let id3End = id3v2TagEndOffset(in: slice) {
            audioStartOffset = id3End
            guard id3End < bytes.count else { return nil }
            startInSlice = id3End
        }

        // 在音频起点的合理搜索窗内寻找同步帧头（11 位全 1）。
        let searchLimit = min(bytes.count - 4, startInSlice + 16_384)
        guard startInSlice <= searchLimit else { return nil }

        for index in startInSlice...searchLimit {
            guard bytes[index] == 0xFF, (bytes[index + 1] & 0xE0) == 0xE0 else { continue }
            guard let frame = parseFrameHeader(bytes, at: index) else { continue }
            // 需确认下一帧同步字或有 VBR 头，降低随机字节误命中同步字的概率。
            let nextOffset = index + frame.frameLength
            let hasVBR = parseVBRDuration(bytes, frameStart: index, frame: frame)
            if let vbrDuration = hasVBR, vbrDuration.isFinite, vbrDuration > 0 {
                return vbrDuration
            }
            if nextOffset + 4 <= bytes.count,
               bytes[nextOffset] == 0xFF, (bytes[nextOffset + 1] & 0xE0) == 0xE0,
               parseFrameHeader(bytes, at: nextOffset) != nil {
                guard let totalFileBytes, totalFileBytes > audioStartOffset, frame.bitrateBps > 0 else { return nil }
                let audioBytes = totalFileBytes - audioStartOffset
                let seconds = Double(audioBytes) * 8.0 / Double(frame.bitrateBps)
                return (seconds.isFinite && seconds > 0) ? seconds : nil
            }
        }
        return nil
    }

    private struct FrameHeader {
        let versionBits: Int  // 0=2.5, 2=2, 3=1
        let channelMode: Int  // 3=mono
        let hasCRC: Bool
        let bitrateBps: Int
        let sampleRate: Int
        let samplesPerFrame: Int
        let frameLength: Int
    }

    private static let bitrateV1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
    private static let bitrateV2L3 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
    private static let sampleRatesV1 = [44100, 48000, 32000, 0]
    private static let sampleRatesV2 = [22050, 24000, 16000, 0]
    private static let sampleRatesV25 = [11025, 12000, 8000, 0]

    private static func parseFrameHeader(_ bytes: [UInt8], at index: Int) -> FrameHeader? {
        let b1 = bytes[index + 1]
        let b2 = bytes[index + 2]
        let b3 = bytes[index + 3]

        let versionBits = Int((b1 >> 3) & 0x03)
        let layerBits = Int((b1 >> 1) & 0x03)
        let hasCRC = (b1 & 0x01) == 0
        guard versionBits != 1, layerBits == 1 else { return nil } // 仅解 MPEG Audio Layer III

        let bitrateIndex = Int((b2 >> 4) & 0x0F)
        let sampleRateIndex = Int((b2 >> 2) & 0x03)
        let padding = Int((b2 >> 1) & 0x01)
        let channelMode = Int((b3 >> 6) & 0x03)

        let bitrateKbps = versionBits == 3 ? bitrateV1L3[bitrateIndex] : bitrateV2L3[bitrateIndex]
        let sampleRate: Int
        switch versionBits {
        case 3: sampleRate = sampleRatesV1[sampleRateIndex]
        case 2: sampleRate = sampleRatesV2[sampleRateIndex]
        case 0: sampleRate = sampleRatesV25[sampleRateIndex]
        default: sampleRate = 0
        }
        guard bitrateKbps > 0, sampleRate > 0 else { return nil }

        let bitrateBps = bitrateKbps * 1000
        let samplesPerFrame = versionBits == 3 ? 1152 : 576
        let coefficient = versionBits == 3 ? 144 : 72
        let frameLength = (coefficient * bitrateBps) / sampleRate + padding
        guard frameLength >= 4 else { return nil }

        return FrameHeader(
            versionBits: versionBits,
            channelMode: channelMode,
            hasCRC: hasCRC,
            bitrateBps: bitrateBps,
            sampleRate: sampleRate,
            samplesPerFrame: samplesPerFrame,
            frameLength: frameLength
        )
    }

    private static func parseVBRDuration(_ bytes: [UInt8], frameStart: Int, frame: FrameHeader) -> Double? {
        let sideInfoSize: Int
        if frame.versionBits == 3 {
            sideInfoSize = frame.channelMode == 3 ? 17 : 32
        } else {
            sideInfoSize = frame.channelMode == 3 ? 9 : 17
        }
        let crcSize = frame.hasCRC ? 2 : 0
        let xingOffset = frameStart + 4 + crcSize + sideInfoSize
        if xingOffset + 12 <= bytes.count,
           isTag(bytes, at: xingOffset, "Xing") || isTag(bytes, at: xingOffset, "Info") {
            let flags = readUInt32BE(bytes, at: xingOffset + 4)
            if (flags & 0x01) != 0 {
                let totalFrames = readUInt32BE(bytes, at: xingOffset + 8)
                guard totalFrames > 0 else { return nil }
                return Double(totalFrames) * Double(frame.samplesPerFrame) / Double(frame.sampleRate)
            }
        }
        let vbriOffset = frameStart + 4 + 32
        if vbriOffset + 18 <= bytes.count, isTag(bytes, at: vbriOffset, "VBRI") {
            let totalFrames = readUInt32BE(bytes, at: vbriOffset + 14)
            guard totalFrames > 0 else { return nil }
            return Double(totalFrames) * Double(frame.samplesPerFrame) / Double(frame.sampleRate)
        }
        return nil
    }

    private static func isTag(_ bytes: [UInt8], at offset: Int, _ tag: String) -> Bool {
        let utf8 = Array(tag.utf8)
        return bytes[offset] == utf8[0]
            && bytes[offset + 1] == utf8[1]
            && bytes[offset + 2] == utf8[2]
            && bytes[offset + 3] == utf8[3]
    }

    private static func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func readSyncsafeUInt32(_ bytes: [UInt8], at offset: Int) -> Int? {
        let b0 = bytes[offset]
        let b1 = bytes[offset + 1]
        let b2 = bytes[offset + 2]
        let b3 = bytes[offset + 3]
        guard (b0 & 0x80) == 0, (b1 & 0x80) == 0, (b2 & 0x80) == 0, (b3 & 0x80) == 0 else {
            return nil
        }
        return (Int(b0) << 21) | (Int(b1) << 14) | (Int(b2) << 7) | Int(b3)
    }

    /// 解析 ID3v2.3 / ID3v2.4 标签内嵌的 `CHAP` 章节帧；标签不完整或无有效章节时返回空数组。
    static func parseID3Chapters(from prefix: Data) -> [EmbeddedChapter] {
        guard let tagEnd = id3v2TagEndOffset(in: prefix), prefix.count >= tagEnd, tagEnd >= 10 else {
            return []
        }
        let bytes = Array(prefix[..<tagEnd])
        let majorVersion = bytes[3]
        guard majorVersion == 3 || majorVersion == 4 else { return [] }
        let flags = bytes[5]
        // 暂不解码整标签全局非同步化（v2.3 罕见位），避免错位误读。
        if majorVersion == 3, (flags & 0x80) != 0 { return [] }

        var offset = 10
        let contentEnd = (flags & 0x10) != 0 ? max(10, tagEnd - 10) : tagEnd
        if (flags & 0x40) != 0 {
            guard offset + 4 <= contentEnd else { return [] }
            if majorVersion == 4 {
                guard let extSize = readSyncsafeUInt32(bytes, at: offset), extSize >= 4,
                      offset + extSize <= contentEnd else { return [] }
                offset += extSize
            } else {
                let extSize = Int(readUInt32BE(bytes, at: offset))
                guard extSize >= 0, offset + 4 + extSize <= contentEnd else { return [] }
                offset += 4 + extSize
            }
        }

        var parsed: [EmbeddedChapter] = []
        while offset + 10 <= contentEnd {
            if bytes[offset] == 0 { break }
            let frameID = decodeASCII(bytes, range: offset..<(offset + 4))
            let rawSize: Int? = majorVersion == 4
                ? readSyncsafeUInt32(bytes, at: offset + 4)
                : Int(exactly: readUInt32BE(bytes, at: offset + 4))
            guard let frameSize = rawSize, frameSize > 0, offset + 10 + frameSize <= contentEnd else {
                break
            }
            let frameFlags = (UInt16(bytes[offset + 8]) << 8) | UInt16(bytes[offset + 9])
            let payloadStart = offset + 10
            let payloadEnd = payloadStart + frameSize
            offset = payloadEnd

            guard frameID == "CHAP" else { continue }
            // 跳过压缩/加密标志帧，避免解码乱码。
            let isCompressedOrEncrypted = majorVersion == 4
                ? (frameFlags & 0x000C) != 0
                : (frameFlags & 0x00C0) != 0
            guard !isCompressedOrEncrypted else { continue }

            if let chapter = parseCHAPFrame(bytes, range: payloadStart..<payloadEnd, majorVersion: majorVersion, fallbackIndex: parsed.count + 1) {
                parsed.append(chapter)
            }
        }

        let sorted = parsed.sorted { lhs, rhs in
            if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
            return lhs.endTime < rhs.endTime
        }
        var deduplicated: [EmbeddedChapter] = []
        for chapter in sorted {
            if let last = deduplicated.last, abs(last.startTime - chapter.startTime) < 0.01 {
                continue
            }
            deduplicated.append(chapter)
        }
        return deduplicated.count >= 2 ? deduplicated : []
    }

    private static func parseCHAPFrame(_ bytes: [UInt8], range: Range<Int>, majorVersion: UInt8, fallbackIndex: Int) -> EmbeddedChapter? {
        var cursor = range.lowerBound
        while cursor < range.upperBound, bytes[cursor] != 0 {
            cursor += 1
        }
        guard cursor < range.upperBound else { return nil }
        cursor += 1 // 跳过 elementID 结尾 \0
        guard cursor + 16 <= range.upperBound else { return nil }

        let startMs = readUInt32BE(bytes, at: cursor)
        let endMs = readUInt32BE(bytes, at: cursor + 4)
        cursor += 16 // startTime(4) + endTime(4) + startOffset(4) + endOffset(4)

        let startSeconds = Double(startMs) / 1000.0
        let endSeconds = endMs == UInt32.max ? startSeconds : max(startSeconds, Double(endMs) / 1000.0)
        guard startSeconds.isFinite, startSeconds >= 0 else { return nil }

        var title: String?
        while cursor + 10 <= range.upperBound {
            if bytes[cursor] == 0 { break }
            let subID = decodeASCII(bytes, range: cursor..<(cursor + 4))
            let rawSubSize: Int? = majorVersion == 4
                ? readSyncsafeUInt32(bytes, at: cursor + 4)
                : Int(exactly: readUInt32BE(bytes, at: cursor + 4))
            guard let subSize = rawSubSize, subSize > 0, cursor + 10 + subSize <= range.upperBound else {
                break
            }
            let subPayload = (cursor + 10)..<(cursor + 10 + subSize)
            cursor += 10 + subSize
            if subID == "TIT2", let decoded = decodeTextFrame(bytes, range: subPayload), !decoded.isEmpty {
                title = decoded
                break
            }
        }
        return EmbeddedChapter(
            title: title ?? "Track \(fallbackIndex)",
            startTime: startSeconds,
            endTime: endSeconds
        )
    }

    private static func decodeTextFrame(_ bytes: [UInt8], range: Range<Int>) -> String? {
        guard range.count >= 2 else { return nil }
        let encodingByte = bytes[range.lowerBound]
        let payload = Data(bytes[(range.lowerBound + 1)..<range.upperBound])
        let encoding: String.Encoding
        switch encodingByte {
        case 0x00: encoding = .isoLatin1
        case 0x01: encoding = .utf16
        case 0x02: encoding = .utf16BigEndian
        case 0x03: encoding = .utf8
        default: encoding = .utf8
        }
        guard let decoded = String(data: payload, encoding: encoding) else { return nil }
        let trimmed = decoded
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func decodeASCII(_ bytes: [UInt8], range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }
}
