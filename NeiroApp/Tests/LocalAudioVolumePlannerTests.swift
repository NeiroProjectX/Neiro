import Foundation
import XCTest
@testable import Neiro

final class LocalAudioVolumePlannerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroVolumePlannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testAntiCensorshipSuffixSanitization() {
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.z删除01"),
            "RJ01410749.z01"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.z删除ip"),
            "RJ01410749.zip"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.7删除z.001"),
            "RJ01410749.7z.001"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.part1.r删除ar"),
            "RJ01410749.part1.rar"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("【繁体中文版】RJ01410749.zip.删除"),
            "【繁体中文版】RJ01410749.zip"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.zip删除"),
            "RJ01410749.zip"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.zip.del"),
            "RJ01410749.zip"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.7z_删"),
            "RJ01410749.7z"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.zip(删除)"),
            "RJ01410749.zip"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.7z.删除.001"),
            "RJ01410749.7z.001"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.7z.001.mp4"),
            "RJ01410749.7z.001"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("RJ01410749.z01.txt"),
            "RJ01410749.z01"
        )
        // 常规含中文点号的音频文件名与带版本号/中文标题的普通压缩包不得被误改。
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("01. おやすみ音声.mp3"),
            "01. おやすみ音声.mp3"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("Ver1.2 【中文】RJ01410749.zip"),
            "Ver1.2 【中文】RJ01410749.zip"
        )
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName("Vol.1 秘密の部屋.rar"),
            "Vol.1 秘密の部屋.rar"
        )
    }

    func testTwoDigitArchiveByteSplitAndMixedCaseRarNormalization() {
        let p1 = URL(fileURLWithPath: "/tmp/Bonus.7z.01")
        let p2 = URL(fileURLWithPath: "/tmp/Bonus.7z.02")
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.plan(urls: [p2, p1]) { _ in false },
            [.byteSplitArchive(urls: [p1, p2], displayName: "Bonus.7z", innerExtension: "7z")]
        )

        // 不同大小写的 RAR 多卷应规范为同一基名与小写后缀以适配大小写敏感 APFS。
        let r1 = URL(fileURLWithPath: "/tmp/Work.part1.rar")
        let r2 = URL(fileURLWithPath: "/tmp/work.part2.RAR")
        XCTAssertEqual(
            LocalAudioArchiveVolumePlanner.plan(urls: [r2, r1]) { _ in false },
            [
                .rarMultiVolume(
                    entries: [
                        .init(sourceURL: r1, canonicalFileName: "Work.part1.rar"),
                        .init(sourceURL: r2, canonicalFileName: "Work.part2.rar")
                    ],
                    firstVolumeFileName: "Work.part1.rar",
                    displayName: "Work.rar"
                )
            ]
        )
    }

    func testMixedFullArchiveSplitVolumesAndLooseMediaBundlePlanning() {
        let fullZip = URL(fileURLWithPath: "/tmp/RJ01000001.zip")
        let split1 = URL(fileURLWithPath: "/tmp/RJ01000002.7z.删除.001.mp4")
        let split2 = URL(fileURLWithPath: "/tmp/RJ01000002.7z.002删除")
        let track1 = URL(fileURLWithPath: "/tmp/01_track.mp3")
        let track2 = URL(fileURLWithPath: "/tmp/02_track.mp3")
        let lrc = URL(fileURLWithPath: "/tmp/01_track.lrc")
        let cover = URL(fileURLWithPath: "/tmp/cover.jpg")

        let planned = LocalAudioArchiveVolumePlanner.plan(
            urls: [fullZip, split2, track1, split1, lrc, track2, cover]
        ) { _ in false }

        XCTAssertEqual(planned, [
            .singleFile(url: fullZip, displayName: "RJ01000001.zip"),
            .byteSplitArchive(urls: [split1, split2], displayName: "RJ01000002.7z", innerExtension: "7z"),
            .looseMediaBundle(urls: [track1, lrc, track2, cover], displayName: "01_track")
        ])
    }

    func testSplitZipUpsertUpdatesExistingZip64BlockWithoutDuplicatingHeader() throws {
        // 构造已含 uncompSize(8B) + diskNumber(4B) 的 0x0001 扩展块，再插入 8B localOffset。
        var extra = Data(count: 16)
        writeU16(&extra, at: 0, value: 0x0001)
        writeU16(&extra, at: 2, value: 12) // 8B uncompSize + 4B diskNumber
        writeU32(&extra, at: 4, value: 0x11223344)
        writeU32(&extra, at: 8, value: 0x00000001)
        writeU32(&extra, at: 12, value: 0) // diskNumber = 0

        let updated = try SplitZipMerger.upsertZip64LocalOffset(
            in: extra,
            rawUncompSize: UInt32.max,
            rawCompSize: 100,
            localOffset: 0x0000_0001_2345_6789
        )
        XCTAssertEqual(updated.count, 24)
        XCTAssertEqual(readU16(updated, at: 0), 0x0001)
        XCTAssertEqual(readU16(updated, at: 2), 20)
        // 确认未追加第二个 0x0001 块，且 localOffset 落在 uncompSize 之后、diskNumber 之前。
        XCTAssertEqual(readU32(updated, at: 12), 0x2345_6789)
        XCTAssertEqual(readU32(updated, at: 16), 0x0000_0001)
        XCTAssertEqual(readU32(updated, at: 20), 0)
    }

    func testSplitZipMergerRejectsMissingMiddleVolumeViaCurrentDiskCheck() throws {
        let name1 = Data("01.txt".utf8)
        let payload1 = Data("AAA".utf8)
        var disk0 = Data([0x50, 0x4B, 0x07, 0x08])
        disk0.append(makeStoreLFH(name: name1, payload: payload1))
        disk0.append(payload1)

        // 假装共有 3 卷（currentDisk = 2），但用户只传入了 2 卷（缺 .z02）。
        var disk2 = Data()
        let cd = makeCDEntry(name: name1, payloadSize: UInt32(payload1.count), disk: 0, localOffset: 4)
        disk2.append(cd)
        var eocd = Data(count: 22)
        writeU32(&eocd, at: 0, value: 0x06054B50)
        writeU16(&eocd, at: 4, value: 2) // currentDisk = 2 != allVolumes.count - 1 (1)
        writeU16(&eocd, at: 6, value: 2)
        writeU16(&eocd, at: 8, value: 1)
        writeU16(&eocd, at: 10, value: 1)
        writeU32(&eocd, at: 12, value: UInt32(cd.count))
        writeU32(&eocd, at: 16, value: 0)
        disk2.append(eocd)

        let z01URL = tempRoot.appendingPathComponent("MissingMid.z01")
        let zipURL = tempRoot.appendingPathComponent("MissingMid.zip")
        let outURL = tempRoot.appendingPathComponent("MissingMidOut.zip")
        try disk0.write(to: z01URL)
        try disk2.write(to: zipURL)

        XCTAssertThrowsError(
            try SplitZipMerger.merge(orderedParts: [z01URL], finalZipURL: zipURL, destinationURL: outURL)
        ) { error in
            XCTAssertEqual(error as? SplitZipMerger.MergeError, .unsupportedDiskReference)
        }
    }

    func testPlansAntiCensorshipSplitZipAndDetectsMissingFinalVolume() {
        let z01 = URL(fileURLWithPath: "/tmp/RJ01410749.z删除01")
        let zip = URL(fileURLWithPath: "/tmp/RJ01410749.z删除ip")
        let units = LocalAudioArchiveVolumePlanner.plan(urls: [zip, z01]) { _ in false }
        XCTAssertEqual(units, [
            .splitZipArchive(volumeURLs: [z01], finalZipURL: zip, displayName: "RJ01410749.zip")
        ])

        let missingFinal = LocalAudioArchiveVolumePlanner.plan(urls: [z01]) { _ in false }
        XCTAssertEqual(missingFinal, [
            .missingVolume(displayName: "RJ01410749.zip", missingVolumeName: "RJ01410749.zip")
        ])
    }

    func testPlansByteSplitAndDetectsGap() {
        let p1 = URL(fileURLWithPath: "/tmp/RJ01758486.7z.001")
        let p2 = URL(fileURLWithPath: "/tmp/RJ01758486.7z.002")
        let p3 = URL(fileURLWithPath: "/tmp/RJ01758486.7z.003")

        let ok = LocalAudioArchiveVolumePlanner.plan(urls: [p3, p1, p2]) { _ in false }
        XCTAssertEqual(ok, [
            .byteSplitArchive(urls: [p1, p2, p3], displayName: "RJ01758486.7z", innerExtension: "7z")
        ])

        let gap = LocalAudioArchiveVolumePlanner.plan(urls: [p1, p3]) { _ in false }
        XCTAssertEqual(gap, [
            .missingVolume(displayName: "RJ01758486.7z", missingVolumeName: "RJ01758486.7z.002")
        ])
    }

    func testPlansRarModernAndOldStyleVolumesWithAntiCensorshipNames() {
        let r1 = URL(fileURLWithPath: "/tmp/Work.part1.r删除ar")
        let r2 = URL(fileURLWithPath: "/tmp/Work.part2.r删除ar")
        let modern = LocalAudioArchiveVolumePlanner.plan(urls: [r2, r1]) { _ in false }
        XCTAssertEqual(modern, [
            .rarMultiVolume(
                entries: [
                    .init(sourceURL: r1, canonicalFileName: "Work.part1.rar"),
                    .init(sourceURL: r2, canonicalFileName: "Work.part2.rar")
                ],
                firstVolumeFileName: "Work.part1.rar",
                displayName: "Work.rar"
            )
        ])

        let mainRar = URL(fileURLWithPath: "/tmp/Old.rar")
        let r00 = URL(fileURLWithPath: "/tmp/Old.r00")
        let r01 = URL(fileURLWithPath: "/tmp/Old.r01")
        let old = LocalAudioArchiveVolumePlanner.plan(urls: [r01, mainRar, r00]) { _ in false }
        XCTAssertEqual(old, [
            .rarMultiVolume(
                entries: [
                    .init(sourceURL: mainRar, canonicalFileName: "Old.rar"),
                    .init(sourceURL: r00, canonicalFileName: "Old.r00"),
                    .init(sourceURL: r01, canonicalFileName: "Old.r01")
                ],
                firstVolumeFileName: "Old.rar",
                displayName: "Old.rar"
            )
        ])
    }

    func testMagicByteSnifferRecognizesDisguisedArchives() throws {
        let cases: [(String, [UInt8], String)] = [
            ("disguised_zip.dat", [0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00], "zip"),
            ("disguised_7z.bin", [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04], "7z"),
            ("disguised_rar.mp4", [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00], "rar"),
            ("disguised_gz.bin", [0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00], "tar.gz"),
            ("disguised_xz.bin", [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 0x00, 0x00], "tar.xz")
        ]
        for (name, bytes, expected) in cases {
            let fileURL = tempRoot.appendingPathComponent(name)
            try Data(bytes).write(to: fileURL)
            XCTAssertEqual(LocalAudioArchiveVolumePlanner.sniffArchiveFormatExtension(at: fileURL), expected)
        }
    }

    func testSplitZipMergerRebuildsValidSingleVolumeZip() throws {
        // 构造一个 2 卷标准 PKWARE Split ZIP：
        // Disk 0 (.z01): PK\x07\x08 + Entry1(LFH + payload "AAA")
        // Disk 1 (.zip): Entry2(LFH + payload "BBBB") + CentralDirectory(Entry1@disk0:4, Entry2@disk1:0) + EOCD
        let name1 = Data("01.txt".utf8)
        let payload1 = Data("AAA".utf8)
        let lfh1 = makeStoreLFH(name: name1, payload: payload1)

        var disk0 = Data([0x50, 0x4B, 0x07, 0x08])
        let entry1RelOffsetOnDisk0 = UInt32(disk0.count) // 4
        disk0.append(lfh1)
        disk0.append(payload1)

        let name2 = Data("02.txt".utf8)
        let payload2 = Data("BBBB".utf8)
        let lfh2 = makeStoreLFH(name: name2, payload: payload2)

        var disk1 = Data()
        let entry2RelOffsetOnDisk1 = UInt32(disk1.count) // 0
        disk1.append(lfh2)
        disk1.append(payload2)

        let cdOffsetOnDisk1 = UInt32(disk1.count)
        var cd = Data()
        cd.append(makeCDEntry(name: name1, payloadSize: UInt32(payload1.count), disk: 0, localOffset: entry1RelOffsetOnDisk0))
        cd.append(makeCDEntry(name: name2, payloadSize: UInt32(payload2.count), disk: 1, localOffset: entry2RelOffsetOnDisk1))
        disk1.append(cd)

        var eocd = Data(count: 22)
        writeU32(&eocd, at: 0, value: 0x06054B50)
        writeU16(&eocd, at: 4, value: 1) // current disk = 1
        writeU16(&eocd, at: 6, value: 1) // cd start disk = 1
        writeU16(&eocd, at: 8, value: 2)
        writeU16(&eocd, at: 10, value: 2)
        writeU32(&eocd, at: 12, value: UInt32(cd.count))
        writeU32(&eocd, at: 16, value: cdOffsetOnDisk1)
        writeU16(&eocd, at: 20, value: 0)
        disk1.append(eocd)

        let z01URL = tempRoot.appendingPathComponent("Test.z01")
        let zipURL = tempRoot.appendingPathComponent("Test.zip")
        let mergedURL = tempRoot.appendingPathComponent("Merged.zip")
        try disk0.write(to: z01URL)
        try disk1.write(to: zipURL)

        try SplitZipMerger.merge(orderedParts: [z01URL], finalZipURL: zipURL, destinationURL: mergedURL)

        let merged = try Data(contentsOf: mergedURL)
        // 首部已剥离 PK\x07\x08，直接以标准 LFH (PK\x03\x04) 开头。
        XCTAssertEqual(readU32(merged, at: 0), 0x04034B50)

        let eocdPos = merged.count - 22
        XCTAssertEqual(readU32(merged, at: eocdPos), 0x06054B50)
        XCTAssertEqual(readU16(merged, at: eocdPos + 4), 0) // diskNumber == 0
        XCTAssertEqual(readU16(merged, at: eocdPos + 6), 0) // cdStartDisk == 0
        XCTAssertEqual(readU16(merged, at: eocdPos + 8), 2)
        XCTAssertEqual(readU16(merged, at: eocdPos + 10), 2)

        let newCDOffset = Int(readU32(merged, at: eocdPos + 16))
        let expectedEntry2Offset = UInt32(lfh1.count + payload1.count)
        XCTAssertEqual(readU32(merged, at: newCDOffset), 0x02014B50)
        XCTAssertEqual(readU16(merged, at: newCDOffset + 34), 0)
        XCTAssertEqual(readU32(merged, at: newCDOffset + 42), 0) // Entry 1 moved from 4 -> 0

        let cdEntry2Pos = newCDOffset + 46 + name1.count
        XCTAssertEqual(readU32(merged, at: cdEntry2Pos), 0x02014B50)
        XCTAssertEqual(readU16(merged, at: cdEntry2Pos + 34), 0)
        XCTAssertEqual(readU32(merged, at: cdEntry2Pos + 42), expectedEntry2Offset)
        XCTAssertEqual(readU32(merged, at: Int(expectedEntry2Offset)), 0x04034B50)
    }

    func testDuplicateUnnumberedArchivesWithSameBaseNameRemainDistinct() {
        let dirA = tempRoot.appendingPathComponent("A", isDirectory: true)
        let dirB = tempRoot.appendingPathComponent("B", isDirectory: true)
        let rarA = dirA.appendingPathComponent("pack.rar")
        let rarB = dirB.appendingPathComponent("pack.rar")
        let zipA = dirA.appendingPathComponent("bonus.zip")
        let zipB = dirB.appendingPathComponent("bonus.zip")

        let planned = LocalAudioArchiveVolumePlanner.plan(urls: [rarA, rarB, zipA, zipB]) { _ in false }
        XCTAssertEqual(planned, [
            .singleFile(url: rarA, displayName: "pack.rar"),
            .singleFile(url: rarB, displayName: "pack.rar"),
            .singleFile(url: zipA, displayName: "bonus.zip"),
            .singleFile(url: zipB, displayName: "bonus.zip")
        ])
    }

    // MARK: - Helpers

    private func makeStoreLFH(name: Data, payload: Data) -> Data {
        var data = Data(count: 30)
        writeU32(&data, at: 0, value: 0x04034B50)
        writeU16(&data, at: 4, value: 20)
        writeU32(&data, at: 18, value: UInt32(payload.count))
        writeU32(&data, at: 22, value: UInt32(payload.count))
        writeU16(&data, at: 26, value: UInt16(name.count))
        data.append(name)
        return data
    }

    private func makeCDEntry(name: Data, payloadSize: UInt32, disk: UInt16, localOffset: UInt32) -> Data {
        var data = Data(count: 46)
        writeU32(&data, at: 0, value: 0x02014B50)
        writeU16(&data, at: 4, value: 20)
        writeU16(&data, at: 6, value: 20)
        writeU32(&data, at: 20, value: payloadSize)
        writeU32(&data, at: 24, value: payloadSize)
        writeU16(&data, at: 28, value: UInt16(name.count))
        writeU16(&data, at: 34, value: disk)
        writeU32(&data, at: 42, value: localOffset)
        data.append(name)
        return data
    }

    private func readU16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readU32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func writeU16(_ data: inout Data, at offset: Int, value: UInt16) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private func writeU32(_ data: inout Data, at offset: Int, value: UInt32) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}
