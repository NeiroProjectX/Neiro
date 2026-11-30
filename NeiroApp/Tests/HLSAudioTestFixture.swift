import AVFoundation
import AudioToolbox
import Foundation
import XCTest
@testable import Neiro

enum HLSAudioTestFixture {
    static func adts(_ payload: Data, rateIndex: Int = 3, channels: Int = 2) -> Data {
        let length = payload.count + 7
        precondition(length < 8192)
        return Data([0xFF, 0xF1, UInt8(0x40 | (rateIndex << 2) | (channels >> 2)),
                     UInt8(((channels & 3) << 6) | (length >> 11)), UInt8((length >> 3) & 0xFF),
                     UInt8(((length & 7) << 5) | 0x1F), 0xFC]) + payload
    }

    static func transport(_ frames: [Data], pts: Int64 = 126_000, streamType: UInt8 = 0x0F) -> Data {
        var result = Data()
        var tableCounter = 0
        let pat: [UInt8] = [0, 0xB0, 0x0D, 0, 1, 0xC1, 0, 0, 0, 1, 0xF0, 0]
        result += packets(Data([0]) + section(pat), pid: 0, counter: &tableCounter)
        tableCounter = 0
        let pmt: [UInt8] = [2, 0xB0, 0x12, 0, 1, 0xC1, 0, 0, 0xE1, 0, 0xF0, 0,
                            streamType, 0xE1, 0, 0xF0, 0]
        result += packets(Data([0]) + section(pmt), pid: 4096, counter: &tableCounter)
        var counter = 0
        for index in stride(from: 0, to: frames.count, by: 16) {
            let content = frames[index..<min(index + 16, frames.count)].reduce(into: Data()) { $0 += $1 }
            let length = content.count + 8
            precondition(length <= 65535)
            let time = (pts + Int64(index) * 1920) & ((1 << 33) - 1)
            let timestamp: [UInt8] = [UInt8(0x21 | ((time >> 29) & 0x0E)), UInt8((time >> 22) & 0xFF),
                                      UInt8(((time >> 14) & 0xFE) | 1), UInt8((time >> 7) & 0xFF),
                                      UInt8(((time << 1) & 0xFE) | 1)]
            let header = Data([0, 0, 1, 0xC0, UInt8(length >> 8), UInt8(length & 0xFF), 0x80, 0x80, 5])
            result += packets(header + Data(timestamp) + content, pid: 256, counter: &counter)
        }
        return result
    }

    static func playlist(frameCounts: [Int]) -> Data {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:30", "#EXT-X-PLAYLIST-TYPE:VOD"]
        for (index, count) in frameCounts.enumerated() {
            lines += ["#EXTINF:\(Double(count * 1024) / 48_000),", "segment-\(index).ts"]
        }
        lines.append("#EXT-X-ENDLIST")
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// Generate real compressed AAC locally; no downloaded source material enters the test bundle.
    static func encodedTone(directory: URL) async throws -> [Data] {
        let url = directory.appendingPathComponent("generated-tone.m4a")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for index in 0..<48_000 {
            let value = Float(0.08 * sin(2 * Double.pi * 1_000 * Double(index) / 48_000))
            channels[0][index] = value
            channels[1][index] = value
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000
            ])
            for _ in 0..<16 { try file.write(from: buffer) }
        }
        return try readAACPackets(url)
    }

    /// Read stored AAC packets directly; AVAssetReader can also emit samples without a data buffer.
    private static func readAACPackets(_ url: URL) throws -> [Data] {
        var opened: AudioFileID?
        try checkStatus(AudioFileOpenURL(url as CFURL, .readPermission, 0, &opened), "AudioFileOpenURL")
        let file = try XCTUnwrap(opened)
        defer { XCTAssertEqual(AudioFileClose(file), noErr, "关闭合成 AAC 文件失败") }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkStatus(AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &format), "AAC format")
        guard format.mFormatID == kAudioFormatMPEG4AAC, format.mSampleRate == 48_000,
              format.mChannelsPerFrame == 2, format.mFramesPerPacket == 1024 else {
            throw URLError(.cannotDecodeContentData)
        }
        var count: UInt64 = 0
        size = UInt32(MemoryLayout<UInt64>.size)
        try checkStatus(AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &size, &count), "AAC packet count")
        var capacity: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        try checkStatus(AudioFileGetProperty(file, kAudioFilePropertyPacketSizeUpperBound, &size, &capacity), "AAC packet size")
        guard count > 100, count < 1_000, capacity > 0, capacity <= 64 * 1024 else {
            throw URLError(.cannotDecodeContentData)
        }
        var buffer = [UInt8](repeating: 0, count: Int(capacity))
        var frames: [Data] = []
        frames.reserveCapacity(Int(count))
        for index in 0..<count {
            var bytes = capacity
            var packets: UInt32 = 1
            var description = AudioStreamPacketDescription()
            let status = buffer.withUnsafeMutableBytes { storage in
                AudioFileReadPacketData(file, false, &bytes, &description, Int64(index), &packets, storage.baseAddress)
            }
            try checkStatus(status, "AudioFileReadPacketData[\(index)]")
            guard packets == 1, bytes > 0, bytes <= capacity, bytes < 8192 - 7 else {
                throw URLError(.cannotDecodeContentData)
            }
            if format.mBytesPerPacket == 0 {
                guard description.mStartOffset == 0, description.mDataByteSize == bytes else {
                    throw URLError(.cannotDecodeContentData)
                }
            } else if bytes != format.mBytesPerPacket {
                throw URLError(.cannotDecodeContentData)
            }
            frames.append(adts(Data(buffer.prefix(Int(bytes)))))
        }
        XCTAssertEqual(frames.count, Int(count), "文件中的 AAC 包必须全部进入 TS 夹具")
        return frames
    }

    private static func checkStatus(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "\(operation) failed (\(status))"])
        }
    }

    private static func section(_ content: [UInt8]) -> Data {
        var crc = UInt32.max
        for byte in content {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 == 0 ? crc << 1 : (crc << 1) ^ 0x04C1_1DB7 }
        }
        return Data(content + [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)])
    }

    private static func packets(_ payload: Data, pid: Int, counter: inout Int) -> Data {
        var result = Data()
        for offset in stride(from: 0, to: payload.count, by: 184) {
            let count = min(184, payload.count - offset)
            var packet = Data([0x47, UInt8((pid >> 8) | (offset == 0 ? 0x40 : 0)), UInt8(pid & 0xFF),
                               UInt8((count == 184 ? 0x10 : 0x30) | counter)])
            counter = (counter + 1) % 16
            if count < 184 {
                let adaptationLength = 183 - count
                packet.append(UInt8(adaptationLength))
                if adaptationLength > 0 {
                    packet.append(0)
                    packet.append(Data(repeating: 0xFF, count: adaptationLength - 1))
                }
            }
            packet.append(payload[offset..<(offset + count)])
            precondition(packet.count == 188)
            result.append(packet)
        }
        return result
    }
}

final class HLSAudioHTTPFixture: @unchecked Sendable {
    let id = UUID().uuidString
    private let lock = NSLock()
    private var bodies: [String: Data] = [:]
    private var received: [URLRequest] = []

    func set(_ path: String, body: Data) { lock.lock(); defer { lock.unlock() }; bodies[path] = body }
    func response(_ request: URLRequest) -> Data? {
        lock.lock(); defer { lock.unlock() }
        received.append(request)
        return request.url.flatMap { bodies[$0.path] }
    }
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return received }
}

final class HLSAudioFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var fixtures: [String: HLSAudioHTTPFixture] = [:]

    static func session(for fixture: HLSAudioHTTPFixture) -> URLSession {
        lock.lock(); fixtures[fixture.id] = fixture; lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HLSAudioFixtureURLProtocol.self]
        config.httpAdditionalHeaders = ["X-HLS-Test-Fixture": fixture.id]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }
    static func remove(_ fixture: HLSAudioHTTPFixture) {
        lock.lock(); defer { lock.unlock() }; fixtures.removeValue(forKey: fixture.id)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let fixture = request.value(forHTTPHeaderField: "X-HLS-Test-Fixture").flatMap { Self.fixtures[$0] }
        Self.lock.unlock()
        guard let url = request.url, let body = fixture?.response(request),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Length": String(body.count), "Content-Type": "application/octet-stream"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
