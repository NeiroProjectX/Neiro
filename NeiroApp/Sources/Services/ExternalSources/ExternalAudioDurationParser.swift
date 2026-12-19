import Foundation

/// 通过轻量 HTTP Range / 清单请求解析外源音视频文件的总时长（秒）。
/// 支持 `.m3u8`、`.mp3`、`.m4a`/`.mp4`/`.m4v`/`.mov`、`.flac`、`.wav` 与 `.opus`/`.ogg`，解析失败时静默返回 nil。
enum ExternalAudioDurationParser {
    private static let maximumProbeBytes = 32_768
    private static let maximumMP4BoxSteps = 8
    private static let oggHeadProbeBytes = 4_096
    private static let oggTailProbeBytes = 16_384

    /// 判断扩展名是否支持轻量头/清单时长探测。
    static func supportsExtension(_ fileExtension: String) -> Bool {
        let ext = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["m3u8", "mp3", "m4a", "mp4", "m4v", "mov", "flac", "wav", "opus", "ogg"].contains(ext)
    }

    /// 按扩展名分派轻量网络请求探测媒体总时长，失败或超时返回 nil。
    static func probeDuration(
        for url: URL,
        fileExtension: String,
        fileSize: Int?,
        headers: [String: String] = [:],
        session: URLSession
    ) async -> Double? {
        guard url.scheme?.lowercased() == "https" else { return nil }
        let ext = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch ext {
        case "m3u8":
            return await probeHLSDuration(url: url, headers: headers, session: session)
        case "mp3":
            return await probeMP3Duration(url: url, fileSize: fileSize, headers: headers, session: session)
        case "m4a", "mp4", "m4v", "mov":
            return await probeISOBoxDuration(url: url, fileSize: fileSize, headers: headers, session: session)
        case "flac":
            return await probeFLACDuration(url: url, headers: headers, session: session)
        case "wav":
            return await probeWAVDuration(url: url, fileSize: fileSize, headers: headers, session: session)
        case "opus", "ogg":
            return await probeOggDuration(url: url, fileSize: fileSize, headers: headers, session: session)
        default:
            return nil
        }
    }

    // MARK: - HLS (.m3u8)

    private static func probeHLSDuration(
        url: URL,
        headers: [String: String],
        session: URLSession
    ) async -> Double? {
        guard !Task.isCancelled,
              var request = try? ExternalSourceRequestFactory.makeGET(
            url,
            accept: "application/vnd.apple.mpegurl, application/x-mpegurl, */*"
        ) else { return nil }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.timeoutInterval = 8
        guard !Task.isCancelled,
              let (data, response) = try? await session.data(for: request),
              let status = ExternalHTTPValidator.statusCode(response),
              (200..<300).contains(status),
              response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes),
              data.count <= ExternalHTTPValidator.maximumBodyBytes else {
            return nil
        }
        return JapaneseAsmrPageParser.parseHLSDuration(from: data)
    }

    // MARK: - MP3 (Xing / VBRI / CBR)

    private static func probeMP3Duration(
        url: URL,
        fileSize: Int?,
        headers: [String: String],
        session: URLSession
    ) async -> Double? {
        guard let first = await fetchRange(url: url, start: 0, length: maximumProbeBytes, headers: headers, session: session),
              !first.data.isEmpty else {
            return nil
        }
        let knownSize = fileSize ?? first.totalBytes
        if let direct = MP3HeaderDurationParser.estimateDuration(
            from: first.data,
            sliceOffset: 0,
            totalFileBytes: knownSize
        ) {
            return direct
        }
        // ID3v2 落在首个探测切片尾端附近时，剩余字节可能不足以连续匹配多帧头，须补拉后续区间。
        guard let id3End = MP3HeaderDurationParser.id3v2TagEndOffset(in: first.data),
              id3End + 2_048 >= first.data.count,
              id3End < 2_000_000,
              knownSize.map({ id3End < $0 }) ?? true,
              let afterID3 = await fetchRange(url: url, start: Int64(id3End), length: maximumProbeBytes, headers: headers, session: session) else {
            return nil
        }
        return MP3HeaderDurationParser.estimateDuration(
            from: afterID3.data,
            sliceOffset: id3End,
            totalFileBytes: knownSize ?? afterID3.totalBytes
        )
    }

    // MARK: - M4A / MP4 (moov -> mvhd)

    private static func probeISOBoxDuration(
        url: URL,
        fileSize: Int?,
        headers: [String: String],
        session: URLSession
    ) async -> Double? {
        var offset: Int64 = 0
        let knownLimit = fileSize.map(Int64.init)
        for _ in 0..<maximumMP4BoxSteps {
            if let knownLimit, offset >= knownLimit { break }
            guard let header = await fetchRange(url: url, start: offset, length: 16, headers: headers, session: session),
                  header.data.count >= 8 else {
                break
            }
            let bytes = Array(header.data)
            var boxSize = Int64(readUInt32BE(bytes, at: 0))
            let boxType = asciiString(bytes, range: 4..<8)
            var headerBytes: Int64 = 8
            if boxSize == 1 {
                guard bytes.count >= 16 else { break }
                let hi = UInt64(readUInt32BE(bytes, at: 8))
                let lo = UInt64(readUInt32BE(bytes, at: 12))
                let extended = (hi << 32) | lo
                guard extended <= UInt64(Int64.max) else { break }
                boxSize = Int64(extended)
                headerBytes = 16
            } else if boxSize == 0 {
                if let total = knownLimit ?? header.totalBytes.map(Int64.init) {
                    boxSize = max(0, total - offset)
                }
            }
            guard boxSize >= headerBytes else { break }

            if boxType == "moov" {
                let payloadLength = Int(min(boxSize - headerBytes, Int64(maximumProbeBytes)))
                // 最小 v0 mvhd 原子需含盒头与时间字段前缀，低于下限时可直接跳过解析。
                guard payloadLength >= 28,
                      let moovBody = await fetchRange(
                        url: url,
                        start: offset + headerBytes,
                        length: payloadLength,
                        headers: headers,
                        session: session
                      ) else {
                    return nil
                }
                return parseMVHDDuration(fromMoovPayload: moovBody.data)
            }
            let (next, overflow) = offset.addingReportingOverflow(boxSize)
            guard !overflow, next > offset else { break }
            offset = next
        }
        return nil
    }

    /// 从 `moov` 盒子负载中解析 `mvhd` 原子里的时长（秒）。
    static func parseMVHDDuration(fromMoovPayload data: Data) -> Double? {
        let bytes = Array(data)
        var cursor = 0
        while cursor + 8 <= bytes.count {
            var size = Int(readUInt32BE(bytes, at: cursor))
            let type = asciiString(bytes, range: (cursor + 4)..<(cursor + 8))
            var headerLength = 8
            if size == 1 {
                guard cursor + 16 <= bytes.count else { break }
                let hi = UInt64(readUInt32BE(bytes, at: cursor + 8))
                let lo = UInt64(readUInt32BE(bytes, at: cursor + 12))
                guard hi == 0, lo <= UInt64(Int.max) else { break }
                size = Int(lo)
                headerLength = 16
            }
            if type == "mvhd" {
                let versionOffset = cursor + headerLength
                guard versionOffset + 4 <= bytes.count else { return nil }
                let version = bytes[versionOffset]
                if version == 0 {
                    guard versionOffset + 20 <= bytes.count else { return nil }
                    let timescale = readUInt32BE(bytes, at: versionOffset + 12)
                    let duration = readUInt32BE(bytes, at: versionOffset + 16)
                    guard timescale > 0, duration > 0 else { return nil }
                    let seconds = Double(duration) / Double(timescale)
                    return (seconds.isFinite && seconds > 0) ? seconds : nil
                } else if version == 1 {
                    guard versionOffset + 32 <= bytes.count else { return nil }
                    let timescale = readUInt32BE(bytes, at: versionOffset + 20)
                    let hi = UInt64(readUInt32BE(bytes, at: versionOffset + 24))
                    let lo = UInt64(readUInt32BE(bytes, at: versionOffset + 28))
                    let duration = (hi << 32) | lo
                    guard timescale > 0, duration > 0, duration != UInt64.max else { return nil }
                    let seconds = Double(duration) / Double(timescale)
                    return (seconds.isFinite && seconds > 0) ? seconds : nil
                }
                return nil
            }
            guard size >= headerLength else { break }
            let (next, overflow) = cursor.addingReportingOverflow(size)
            guard !overflow, next > cursor else { break }
            cursor = next
        }
        return nil
    }

    // MARK: - FLAC (STREAMINFO)

    private static func probeFLACDuration(
        url: URL,
        headers: [String: String],
        session: URLSession
    ) async -> Double? {
        guard let header = await fetchRange(url: url, start: 0, length: 64, headers: headers, session: session) else {
            return nil
        }
        return parseFLACDuration(from: header.data)
    }

    /// 从 FLAC `STREAMINFO` 块读取采样率与总采样数计算时长。
    static func parseFLACDuration(from data: Data) -> Double? {
        let bytes = Array(data)
        guard bytes.count >= 26,
              asciiString(bytes, range: 0..<4) == "fLaC",
              (bytes[4] & 0x7F) == 0 else {
            return nil
        }
        let sampleRate = (UInt32(bytes[18]) << 12) | (UInt32(bytes[19]) << 4) | (UInt32(bytes[20]) >> 4)
        let totalSamples = (UInt64(bytes[21] & 0x0F) << 32) | UInt64(readUInt32BE(bytes, at: 22))
        guard sampleRate > 0, totalSamples > 0 else { return nil }
        let seconds = Double(totalSamples) / Double(sampleRate)
        return (seconds.isFinite && seconds > 0) ? seconds : nil
    }

    // MARK: - WAV (RIFF fmt + data)

    private static func probeWAVDuration(
        url: URL,
        fileSize: Int?,
        headers: [String: String],
        session: URLSession
    ) async -> Double? {
        guard let header = await fetchRange(url: url, start: 0, length: 4096, headers: headers, session: session) else {
            return nil
        }
        return parseWAVDuration(from: header.data, totalFileBytes: fileSize ?? header.totalBytes)
    }

    /// 从 WAV RIFF `fmt ` 与 `data` 块推算音频总时长。
    static func parseWAVDuration(from data: Data, totalFileBytes: Int?) -> Double? {
        let bytes = Array(data)
        guard bytes.count >= 12,
              asciiString(bytes, range: 0..<4) == "RIFF",
              asciiString(bytes, range: 8..<12) == "WAVE" else {
            return nil
        }
        var byteRate: UInt32 = 0
        var offset = 12
        while offset + 8 <= bytes.count {
            let chunkID = asciiString(bytes, range: offset..<(offset + 4))
            let chunkSize = readUInt32LE(bytes, at: offset + 4)
            if chunkID == "fmt ", chunkSize >= 16, offset + 20 <= bytes.count {
                byteRate = readUInt32LE(bytes, at: offset + 16)
            } else if chunkID == "data" {
                guard byteRate > 0 else { return nil }
                let dataStart = Int64(offset + 8)
                let reported = Int64(chunkSize)
                let effectiveBytes: Int64
                if let totalFileBytes, Int64(totalFileBytes) > dataStart {
                    effectiveBytes = min(reported, Int64(totalFileBytes) - dataStart)
                } else {
                    effectiveBytes = reported
                }
                guard effectiveBytes > 0 else { return nil }
                let seconds = Double(effectiveBytes) / Double(byteRate)
                return (seconds.isFinite && seconds > 0) ? seconds : nil
            }
            let padded = Int64(chunkSize) + Int64(chunkSize & 1)
            let next = Int64(offset) + 8 + padded
            guard next > Int64(offset), next <= Int64(Int.max) else { break }
            offset = Int(next)
        }
        return nil
    }

    // MARK: - Ogg (.opus / .ogg)

    private struct OggCodecHeader {
        let sampleRate: Int
        let preSkip: Int
        let serialNumber: UInt32
    }

    /// 本地读取头尾 20 KB 解析 `.opus`/`.ogg` 精确总时长，避免 AVFoundation 扫描整轨帧表。
    static func probeLocalFileDuration(at url: URL) -> Double? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ext == "opus" || ext == "ogg",
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let sizeValue = try? handle.seekToEnd(),
              sizeValue > 28 else {
            return nil
        }
        try? handle.seek(toOffset: 0)
        guard let head = try? handle.read(upToCount: oggHeadProbeBytes), !head.isEmpty else {
            return nil
        }
        guard parseOggCodecHeader(from: head) != nil else { return nil }
        if sizeValue <= UInt64(oggHeadProbeBytes + oggTailProbeBytes) {
            if sizeValue <= UInt64(oggHeadProbeBytes) {
                return parseOggDuration(head: head, tail: head)
            }
            try? handle.seek(toOffset: 0)
            let full = (try? handle.read(upToCount: Int(sizeValue))) ?? head
            return parseOggDuration(head: head, tail: full)
        }
        let tailOffset = sizeValue - UInt64(oggTailProbeBytes)
        try? handle.seek(toOffset: tailOffset)
        guard let tail = try? handle.read(upToCount: oggTailProbeBytes), !tail.isEmpty else {
            return nil
        }
        return parseOggDuration(head: head, tail: tail)
    }

    private static func probeOggDuration(
        url: URL,
        fileSize: Int?,
        headers: [String: String],
        session: URLSession
    ) async -> Double? {
        // 已知总大小时并发拉取文件头与尾页，1 个 RTT 内完成 granule 精确时长定位。
        if let fileSize, fileSize > 0 {
            if fileSize <= oggHeadProbeBytes + oggTailProbeBytes {
                guard let whole = await fetchRange(url: url, start: 0, length: fileSize, headers: headers, session: session) else {
                    return nil
                }
                return parseOggDuration(head: whole.data, tail: whole.data)
            }
            let tailLength = min(fileSize, oggTailProbeBytes)
            let tailStart = Int64(max(0, fileSize - tailLength))
            async let headTask = fetchRange(url: url, start: 0, length: oggHeadProbeBytes, headers: headers, session: session)
            async let tailTask = fetchRange(url: url, start: tailStart, length: tailLength, headers: headers, session: session)
            guard let head = await headTask, let tail = await tailTask else {
                return nil
            }
            return parseOggDuration(head: head.data, tail: tail.data)
        }

        guard let first = await fetchRange(url: url, start: 0, length: oggHeadProbeBytes, headers: headers, session: session) else {
            return nil
        }
        guard parseOggCodecHeader(from: first.data) != nil else { return nil }
        guard let totalBytes = first.totalBytes, totalBytes > 0, totalBytes > first.data.count else {
            return parseOggDuration(head: first.data, tail: first.data)
        }
        let tailLength = min(totalBytes, oggTailProbeBytes)
        let tailStart = Int64(max(0, totalBytes - tailLength))
        guard let tail = await fetchRange(url: url, start: tailStart, length: tailLength, headers: headers, session: session) else {
            return nil
        }
        return parseOggDuration(head: first.data, tail: tail.data)
    }

    /// 按 Ogg 页首识别 Opus/Vorbis 编码参数并与末尾有效页的 `granule_position` 计算精确时长。
    static func parseOggDuration(head: Data, tail: Data) -> Double? {
        guard let header = parseOggCodecHeader(from: head) else { return nil }
        let bytes = [UInt8](tail)
        guard bytes.count >= 27 else { return nil }

        for index in stride(from: bytes.count - 27, through: 0, by: -1) {
            guard bytes[index] == 0x4f,
                  bytes[index + 1] == 0x67,
                  bytes[index + 2] == 0x67,
                  bytes[index + 3] == 0x53,
                  bytes[index + 4] == 0x00,
                  (bytes[index + 5] & 0xF8) == 0 else {
                continue
            }
            guard readUInt32LE(bytes, at: index + 14) == header.serialNumber else {
                continue
            }
            let segmentCount = Int(bytes[index + 26])
            let headerEnd = index + 27 + segmentCount
            guard headerEnd <= bytes.count else { continue }
            var bodyBytes = 0
            for segIdx in (index + 27)..<headerEnd {
                bodyBytes += Int(bytes[segIdx])
            }
            guard headerEnd + bodyBytes <= bytes.count else { continue }

            let granuleRaw = readUInt64LE(bytes, at: index + 6)
            guard granuleRaw != UInt64.max else { continue }
            let granule = Int64(bitPattern: granuleRaw)
            guard granule > Int64(header.preSkip) else { continue }

            let seconds = Double(granule - Int64(header.preSkip)) / Double(header.sampleRate)
            if seconds.isFinite && seconds > 0 && seconds < 86_400 * 7 {
                return seconds
            }
        }
        return nil
    }

    private static func parseOggCodecHeader(from head: Data) -> OggCodecHeader? {
        let bytes = [UInt8](head)
        guard bytes.count >= 28 else { return nil }

        var bosOffset: Int?
        let scanLimit = min(bytes.count - 27, 512)
        for index in 0...scanLimit {
            if bytes[index] == 0x4f,
               bytes[index + 1] == 0x67,
               bytes[index + 2] == 0x67,
               bytes[index + 3] == 0x53,
               bytes[index + 4] == 0x00 {
                bosOffset = index
                break
            }
        }
        guard let bos = bosOffset else { return nil }
        let serial = readUInt32LE(bytes, at: bos + 14)
        let searchStart = bos + 27

        // RFC 7845：Opus granule_position 固定以 48 kHz 计数，需扣除 OpusHead 中的 pre_skip。
        let opusMagic: [UInt8] = [0x4f, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64]
        if bytes.count - searchStart >= 16 {
            for index in searchStart...(bytes.count - 16) where bytes[index..<(index + 8)].elementsEqual(opusMagic) {
                let version = bytes[index + 8]
                let channels = bytes[index + 9]
                if (version & 0xF0) == 0 && channels > 0 {
                    let preSkip = Int(readUInt16LE(bytes, at: index + 10))
                    return OggCodecHeader(sampleRate: 48_000, preSkip: preSkip, serialNumber: serial)
                }
            }
        }

        let vorbisMagic: [UInt8] = [0x01, 0x76, 0x6f, 0x72, 0x62, 0x69, 0x73]
        if bytes.count - searchStart >= 16 {
            for index in searchStart...(bytes.count - 16) where bytes[index..<(index + 7)].elementsEqual(vorbisMagic) {
                let version = readUInt32LE(bytes, at: index + 7)
                let channels = bytes[index + 11]
                let rate = Int(readUInt32LE(bytes, at: index + 12))
                if version == 0 && channels > 0 && rate > 0 && rate <= 384_000 {
                    return OggCodecHeader(sampleRate: rate, preSkip: 0, serialNumber: serial)
                }
            }
        }

        return nil
    }

    // MARK: - 网络 Range 与字节辅助

    private struct RangeSlice {
        let data: Data
        let totalBytes: Int?
    }

    private static func fetchRange(
        url: URL,
        start: Int64,
        length: Int,
        headers: [String: String],
        session: URLSession
    ) async -> RangeSlice? {
        guard start >= 0, length > 0, var request = try? ExternalSourceRequestFactory.makeGET(url) else {
            return nil
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.timeoutInterval = 8
        let end = start + Int64(length) - 1
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        guard !Task.isCancelled,
              let (bytes, response) = try? await session.bytes(for: request),
              let status = ExternalHTTPValidator.statusCode(response),
              status == 206 || (status == 200 && start == 0) else {
            return nil
        }
        let rangeInfo = parseContentRange(response)
        if status == 206, let rangeStart = rangeInfo.start, rangeStart != start {
            return nil
        }
        var data = Data()
        data.reserveCapacity(length)
        do {
            for try await byte in bytes {
                guard !Task.isCancelled, data.count < length else { break }
                data.append(byte)
            }
        } catch {
            if data.isEmpty { return nil }
        }
        guard !Task.isCancelled, !data.isEmpty else { return nil }
        let totalBytes = rangeInfo.total ?? parseExpectedLength(response, status: status)
        return RangeSlice(data: data, totalBytes: totalBytes)
    }

    private static func parseContentRange(_ response: URLResponse) -> (start: Int64?, total: Int?) {
        guard let raw = ExternalHTTPValidator.header(response, name: "Content-Range"),
              let slash = raw.lastIndex(of: "/") else {
            return (nil, nil)
        }
        let total = Int(raw[raw.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines))
        let resolvedTotal = (total ?? 0) > 0 ? total : nil
        let rangePart = String(raw[..<slash])
            .replacingOccurrences(of: "bytes", with: "", options: [.caseInsensitive, .anchored])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let startToken = rangePart.split(separator: "-", maxSplits: 1).first
        let rangeStart = startToken.flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return (rangeStart, resolvedTotal)
    }

    private static func parseExpectedLength(_ response: URLResponse, status: Int) -> Int? {
        guard status == 200,
              response.expectedContentLength > 0,
              response.expectedContentLength <= Int64(Int.max) else {
            return nil
        }
        return Int(response.expectedContentLength)
    }

    private static func asciiString(_ bytes: [UInt8], range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }

    private static func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for shift in 0..<8 {
            value |= UInt64(bytes[offset + shift]) << (shift * 8)
        }
        return value
    }
}
