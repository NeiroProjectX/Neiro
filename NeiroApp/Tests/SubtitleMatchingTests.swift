import XCTest
@testable import Neiro

final class SubtitleMatchingTests: XCTestCase {
    func testSameNamedCandidatesExposeDirectoryAndSourceWithoutExpandingUniqueNames() {
        func candidate(_ id: String, path: String, package: String) -> SubtitleMatchCandidate {
            SubtitleMatchCandidate(assetID: id, entryID: id, fileName: (path as NSString).lastPathComponent,
                relativePath: path, packageName: package, reason: "", isAutomaticMatch: false)
        }
        let first = candidate("a", path: "CD1/SE/01.lrc", package: "first.zip")
        let second = candidate("b", path: "CD2/NoSE/01.lrc", package: "first.zip")
        let translation = candidate("c", path: "CD1/SE/01.lrc", package: "translation.zip")
        let unique = candidate("d", path: "02.lrc", package: "first.zip")
        let details = SubtitleCandidateDisambiguation.details(for: [first, second, translation, unique])
        XCTAssertEqual(details.count, 3)
        XCTAssertEqual(Set(details.values).count, 3)
        XCTAssertTrue(details[first.assetID]?.contains("CD1/SE") == true)
        XCTAssertTrue(details[second.assetID]?.contains("CD2/NoSE") == true)
        XCTAssertTrue(details[translation.assetID]?.contains("translation.zip") == true)
        XCTAssertNil(details[unique.assetID])
        XCTAssertTrue(SubtitleCandidateDisambiguation.details(for: [first, first]).isEmpty)
    }

    func testRJExtractionUsesStrictIdentityAndBoundaries() {
        XCTAssertEqual(SubtitleRJ.normalized("rj123456"), "RJ00123456")
        XCTAssertEqual(SubtitleRJ.extract(from: "[RJ01619315] rj123456 RJ00123456.zip"), ["RJ00123456", "RJ01619315"])
        for text in ["RJ1234567", "RJ123456789", "RJ000000", "xRJ123456", "RJ123456x", "RJ123456９"] {
            XCTAssertTrue(SubtitleRJ.extract(from: text).isEmpty, text)
        }
    }

    func testSiblingAndNestedGroupsNeverBorrowAnotherWorkNumber() {
        let one = SubtitleGrouping.group(path: "RJ123456/CD1/01.lrc", packageName: "collection.zip")
        let two = SubtitleGrouping.group(path: "RJ234567/CD2/01.lrc", packageName: "collection.zip")
        let unknown = SubtitleGrouping.group(path: "unlabelled/01.lrc", packageName: "collection.zip")
        XCTAssertEqual(one.sourceID, "RJ00123456")
        XCTAssertEqual(two.sourceID, "RJ00234567")
        XCTAssertNil(unknown.sourceID)
        XCTAssertNotNil(unknown.issue)
        XCTAssertEqual(one.relativeTrackPath, "CD1/01.lrc")
        let nested = SubtitleGrouping.group(path: "bundle.zip/RJ234567.7z/NoSE/CD2/01.lrc", packageName: "RJ123456.zip")
        XCTAssertEqual(nested.sourceID, "RJ00234567")
        XCTAssertEqual(nested.relativeTrackPath, "NoSE/CD2/01.lrc")
        let loose = SubtitleGrouping.group(path: "mp3/02.lrc", packageName: "RJ123456.zip")
        XCTAssertEqual(loose.sourceID, "RJ00123456")
        XCTAssertEqual(loose.relativeTrackPath, "mp3/02.lrc")
        let outerVersion = SubtitleGrouping.group(path: "NoSE/RJ123456/01.lrc", packageName: "collection.zip")
        XCTAssertEqual(outerVersion.relativeTrackPath, "NoSE/01.lrc")
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["SE", "01.mp3"], candidates: [
            .init(id: "no-se", path: outerVersion.relativeTrackPath.split(separator: "/").map(String.init))
        ]))
    }

    func testNumberConflictsAreIsolatedInsteadOfChoosingFirstNumber() {
        let directoryConflict = SubtitleGrouping.group(path: "RJ123456 RJ234567/01.lrc", packageName: "RJ345678.zip")
        XCTAssertNil(directoryConflict.sourceID)
        XCTAssertNotNil(directoryConflict.issue)
        let fileConflict = SubtitleGrouping.group(path: "RJ123456/RJ234567-01.lrc", packageName: "collection.zip")
        XCTAssertNil(fileConflict.sourceID)
        XCTAssertEqual(fileConflict.scopePath, "RJ123456/RJ234567-01.lrc")
        let goodSibling = SubtitleGrouping.group(path: "RJ123456/02.lrc", packageName: "collection.zip")
        XCTAssertEqual(goodSibling.sourceID, "RJ00123456")
        XCTAssertNil(goodSibling.issue)
        XCTAssertNotEqual(fileConflict.scopePath, goodSibling.scopePath)
    }

    func testMatchPreservesDiscVersionLanguageAndExplicitFormat() {
        let candidates = [
            SubtitlePathCandidate(id: "wrong-disc", path: ["CD1", "NoSE", "01.lrc"]),
            SubtitlePathCandidate(id: "wrong-version", path: ["CD2", "SE", "01.lrc"]),
            SubtitlePathCandidate(id: "wrong-format", path: ["CD2", "NoSE", "01.wav.lrc"]),
            SubtitlePathCandidate(id: "right", path: ["Disc 2", "NoSE", "01.mp3.lrc"])
        ]
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["CD2", "NoSE", "01.mp3"], candidates: candidates), "right")
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["CD2", "SECut", "01.mp3"], candidates: candidates))
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["01.mp3"], candidates: [
            .init(id: "zh", path: ["01.zh.lrc"]), .init(id: "ja", path: ["01.ja.lrc"])
        ]))
    }

    func testExactNameNormalizationIsBoundedAndAmbiguityRemainsVisible() {
        let candidate = SubtitlePathCandidate(id: "one", path: ["01 Track.mp3.lrc"])
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["０１　Track.MP3"], candidates: [candidate]), "one")
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["02 Track.mp3"], candidates: [candidate]))
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["01 Track.mp3"], candidates: [
            candidate, SubtitlePathCandidate(id: "another-translation", path: ["01 Track.srt"])
        ]))
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["01.mp3"], candidates: [
            SubtitlePathCandidate(id: "only-subtitle", path: ["work-title.lrc"])
        ]))
    }

    func testEncodingVariantsShareSubtitlesButPreferTheirOwnExactPath() {
        let mp3 = SubtitlePathCandidate(id: "mp3", path: ["MP3", "Disc 1", "SE", "01.mp3.lrc"])
        let wav = SubtitlePathCandidate(id: "wav", path: ["WAV", "CD1", "SE", "01.wav.lrc"])
        for format in ["mp3", "wav", "flac", "m4a", "aac", "opus", "ogg", "aiff", "aif", "wma"] {
            let path = [format.uppercased(), "CD1", "SE", "01.\(format)"]
            XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: path, candidates: [mp3]), "mp3", format)
        }
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["WAV", "CD1", "SE", "01.wav"],
                                                       candidates: [mp3, wav]), "wav")
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["FLAC", "CD1", "SE", "01.flac"],
                                                     candidates: [mp3, wav]))
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["CD1", "SE", "01.flac"],
                                                       candidates: [mp3]), "mp3")
    }

    func testEncodingCompatibilityNeverDiscardsVersionLanguageOrRemoteScope() {
        let candidate = SubtitlePathCandidate(id: "subtitle", path: ["MP3", "CD1", "SE", "ja", "01.lrc"], scopeID: "one")
        for path in [
            ["WAV", "CD2", "SE", "ja", "01.wav"],
            ["WAV", "CD1", "NoSE", "ja", "01.wav"],
            ["WAV", "CD1", "SE", "zh", "01.wav"],
            ["WAV SE", "CD1", "SE", "ja", "01.wav"],
            ["WAV", "CD1", "SE", "ja", "02.wav"]
        ] {
            XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: path, candidates: [candidate]), path.joined(separator: "/"))
        }
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["WAV", "CD1", "SE", "ja", "01.wav"],
                                                     candidates: [candidate], audioScopeID: "another-directory"))
    }

    func testNumberedFormatFoldersShareSubtitlesAndStillPreferTheExactPath() {
        let mp3 = SubtitlePathCandidate(id: "mp3", path: ["01：mp3", "01.lrc"])
        let wav = SubtitlePathCandidate(id: "wav", path: ["02：wav", "01.lrc"])
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["02：wav", "01.wav"], candidates: [mp3]), "mp3")
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["02_WAV", "01.wav"], candidates: [mp3]), "mp3")
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["［03］ＦＬＡＣ", "01.flac"], candidates: [mp3]), "mp3")
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["02：wav", "01.wav"], candidates: [mp3, wav]), "wav")
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["[03]FLAC", "01.flac"], candidates: [mp3, wav]))
    }

    func testNumberedFormatMatchingDeduplicatesAssetsButPreservesTranslationAmbiguity() {
        let work = SubtitleWorkReference(workID: 1669340, sourceID: "RJ01669340", title: "Synthetic work")
        var snapshot = SubtitleLibrarySnapshot(groups: [
            .init(id: "g1", packageID: "p1", scopePath: "RJ01669340", detectedSourceID: work.sourceID,
                  recognitionIssue: nil, resolvedWork: work),
            .init(id: "g2", packageID: "p2", scopePath: "RJ01669340", detectedSourceID: work.sourceID,
                  recognitionIssue: nil, resolvedWork: work)
        ], entries: [
            .init(id: "first", packageID: "p1", groupID: "g1", assetID: "shared",
                  originalPath: "01：mp3/01.lrc", relativeTrackPath: "01：mp3/01.lrc"),
            .init(id: "copy", packageID: "p2", groupID: "g2", assetID: "shared",
                  originalPath: "01：mp3/01.lrc", relativeTrackPath: "01：mp3/01.lrc")
        ])
        let context = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                           relativePath: ["02：wav", "01.wav"], trackHash: nil, duration: 456.19003)
        let unique = SubtitleMatching.resolve(context: context, snapshot: snapshot)
        XCTAssertEqual(unique.automaticCandidate?.assetID, "shared")
        XCTAssertEqual(unique.candidates.count, 1)
        snapshot.entries.append(.init(id: "translation", packageID: "p2", groupID: "g2", assetID: "different",
                                      originalPath: "mp3/01.lrc", relativeTrackPath: "mp3/01.lrc"))
        let ambiguous = SubtitleMatching.resolve(context: context, snapshot: snapshot)
        XCTAssertNil(ambiguous.automaticCandidate)
        XCTAssertEqual(ambiguous.candidates.count, 2)
        XCTAssertNotNil(ambiguous.diagnostic)
    }

    func testFormatQualityLabelsNeverEraseContentOrVideoVersionNames() {
        let candidate = SubtitlePathCandidate(id: "subtitle", path: ["01:mp3 (320kbps)", "CD1", "SE", "ja", "01.lrc"])
        XCTAssertEqual(SubtitleMatching.automaticMatch(
            audioPath: ["02_WAV (24bit 48kHz)", "Disc 1", "SE", "ja", "01.wav"], candidates: [candidate]), "subtitle")
        for folder in ["02_WAV_NoSE", "02_WAV_zh", "03:字幕付き音声動画"] {
            XCTAssertNil(SubtitleMatching.automaticMatch(
                audioPath: [folder, "CD1", "SE", "ja", "01.wav"], candidates: [candidate]), folder)
        }
        XCTAssertNil(SubtitleMatching.automaticMatch(
            audioPath: ["03:字幕付き音声動画", "CD1", "SE", "ja", "01.mp4"], candidates: [candidate]))
    }

    func testStableTrackIdentityIncludesCatalogueAndOriginalDirectoryButNotHashOrURL() {
        let one = SubtitleTrackContext(workID: 42, sourceID: "RJ123456", relativePath: ["CD1", "01.mp3"], trackHash: "same", duration: 40)
        let two = SubtitleTrackContext(workID: 42, sourceID: "RJ123456", relativePath: ["CD2", "01.mp3"], trackHash: "same", duration: 40)
        let reissued = SubtitleTrackContext(workID: 42, sourceID: nil, relativePath: ["CD1", "01.mp3"], trackHash: "new-signed-media", duration: 41)
        let anotherCatalogue = SubtitleTrackContext(catalogueID: "private-catalogue", workID: 42, sourceID: "RJ123456",
            relativePath: ["CD1", "01.mp3"], trackHash: "same", duration: 40)
        XCTAssertNotEqual(one.stableKey, two.stableKey)
        XCTAssertEqual(one.stableKey, reissued.stableKey)
        XCTAssertNotEqual(one.stableKey, anotherCatalogue.stableKey)
    }

    func testRemoteSameNameDirectoriesUseEphemeralScopeWithoutGuessingGlobally() {
        let candidates = [
            SubtitlePathCandidate(id: "first", path: ["Disc", "01.vtt"], scopeID: "0"),
            SubtitlePathCandidate(id: "second", path: ["Disc", "01.vtt"], scopeID: "1")
        ]
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["Disc", "01.mp3"], candidates: candidates))
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["Disc", "01.mp3"], candidates: candidates, audioScopeID: "0"), "first")
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: ["Disc", "01.mp3"], candidates: candidates, audioScopeID: "1"), "second")
        XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: ["Disc", "01.mp3"], candidates: candidates, audioScopeID: "2"))
    }

    func testOrdinalFallbackPreservesDiscVersionAndLanguageBoundaries() {
        let audio = ["CD1", "SE", "ja", "01_first.wav"]
        for directory in [["CD2", "SE", "ja"], ["CD1", "NoSE", "ja"], ["CD1", "SE", "zh"], ["特典"]] {
            let candidate = SubtitlePathCandidate(id: "wrong", path: directory + ["01_other.srt"])
            XCTAssertNil(SubtitleMatching.automaticMatch(audioPath: audio, candidates: [candidate]))
        }
        let sameScope = SubtitlePathCandidate(id: "correct", path: ["CD1", "SE", "ja", "字幕", "01_other.srt"])
        XCTAssertEqual(SubtitleMatching.automaticMatch(audioPath: audio, candidates: [sameScope]), "correct")
    }

    func testTrackOrdinalExtractionPrefersExplicitMarkersOverLeadingNumbers() {
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "track01"), 1)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "Track 07"), 7)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "第02话"), 2)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "章节1【枫的夜袭】"), 1)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "トラック1【プロローグ】"), 1)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "音声01 序章"), 1)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "#1.お酒で乾杯！"), 1)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "10【枫的夜袭】"), 10)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "EX01. よちよち"), 1)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "01_序章"), 1)
        XCTAssertEqual(SubtitleMatching.trackOrdinal(in: "001"), 1)
        XCTAssertNil(SubtitleMatching.trackOrdinal(in: "7日间"))
        XCTAssertNil(SubtitleMatching.trackOrdinal(in: "序章"))
    }

    private func ordinalSnapshot(endings: [String: Double?]) -> (SubtitleLibrarySnapshot, SubtitleWorkReference) {
        let work = SubtitleWorkReference(workID: 101, sourceID: "RJ00000101", title: "Synthetic")
        var snapshot = SubtitleLibrarySnapshot(groups: [
            .init(id: "g1", packageID: "p1", scopePath: "RJ00000101", detectedSourceID: work.sourceID,
                  recognitionIssue: nil, resolvedWork: work)
        ])
        let defaults: [(id: String, path: String)] = [("a1", "字幕/01.lrc"), ("a2", "字幕/02.lrc")]
        for (index, item) in defaults.enumerated() {
            snapshot.entries.append(.init(id: "e\(index)", packageID: "p1", groupID: "g1", assetID: item.id,
                originalPath: "RJ00000101/\(item.path)", relativeTrackPath: item.path))
            snapshot.assets.append(.init(id: item.id, relativeStoragePath: "Assets/\(item.id).lrc",
                byteCount: 20, format: "lrc", isSynchronized: true, endingSeconds: endings[item.id] ?? nil))
        }
        return (snapshot, work)
    }

    func testOrdinalEvidenceNarrowsDirectoryAmbiguityToTheUniqueTrackNumber() {
        let (snapshot, work) = ordinalSnapshot(endings: [:])
        // 音轨 01_序章.wav 与同目录的 01/02.lrc 路径回退全部命中，序号唯一一致者才自动绑定。
        let context = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                           relativePath: ["01_序章.wav"], trackHash: nil, duration: nil)
        let resolved = SubtitleMatching.resolve(context: context, snapshot: snapshot)
        XCTAssertEqual(resolved.automaticCandidate?.assetID, "a1")
        XCTAssertEqual(resolved.automaticCandidate?.reason, "轨道序号一致")

        let secondTrack = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                               relativePath: ["02_終章.wav"], trackHash: nil, duration: nil)
        XCTAssertEqual(SubtitleMatching.resolve(context: secondTrack, snapshot: snapshot).automaticCandidate?.assetID, "a2")

        // 结构不同的目录不参与路径回退，纯序号回退同样唯一命中。
        let orphan = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                          relativePath: ["RJ00000101", "03_番外.wav"], trackHash: nil, duration: nil)
        XCTAssertNil(SubtitleMatching.resolve(context: orphan, snapshot: snapshot).automaticCandidate)
    }

    func testDurationGateDemotesMismatchedEndingsButKeepsMissingOrShortTracks() {
        let work = SubtitleWorkReference(workID: 101, sourceID: "RJ00000101", title: "Synthetic")
        func snapshot(ending: Double?) -> SubtitleLibrarySnapshot {
            var snapshot = SubtitleLibrarySnapshot(groups: [
                .init(id: "g1", packageID: "p1", scopePath: "RJ00000101", detectedSourceID: work.sourceID,
                      recognitionIssue: nil, resolvedWork: work)
            ])
            snapshot.entries.append(.init(id: "e1", packageID: "p1", groupID: "g1", assetID: "a1",
                originalPath: "01.lrc", relativeTrackPath: "01.lrc"))
            snapshot.assets.append(.init(id: "a1", relativeStoragePath: "Assets/a1.lrc",
                byteCount: 20, format: "lrc", isSynchronized: true, endingSeconds: ending))
            return snapshot
        }
        // 音轨 600s、字幕末行 300s：偏差 50% 拒绝自动绑定并给出时长诊断。
        let longTrack = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                             relativePath: ["01_序章.wav"], trackHash: nil, duration: 600)
        let rejected = SubtitleMatching.resolve(context: longTrack, snapshot: snapshot(ending: 300))
        XCTAssertNil(rejected.automaticCandidate)
        XCTAssertEqual(rejected.diagnostic, "字幕时长与音轨差异较大，请手动确认。")
        // 末行 590s：容差内维持自动绑定。
        XCTAssertEqual(SubtitleMatching.resolve(context: longTrack, snapshot: snapshot(ending: 590)).automaticCandidate?.assetID, "a1")
        // 旧索引没有末行数据、或音轨过短：守门不生效，保持既有行为。
        XCTAssertNotNil(SubtitleMatching.resolve(context: longTrack, snapshot: snapshot(ending: nil)).automaticCandidate)
        let shortTrack = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                              relativePath: ["01_序章.wav"], trackHash: nil, duration: 40)
        XCTAssertNotNil(SubtitleMatching.resolve(context: shortTrack, snapshot: snapshot(ending: 300)).automaticCandidate)
    }

    func testFreeTalkAndBonusTracksNeverBorrowMainOrdinalSubtitles() {
        let work = SubtitleWorkReference(workID: 101, sourceID: "RJ00000101", title: "Synthetic")
        var snapshot = SubtitleLibrarySnapshot(groups: [
            .init(id: "g1", packageID: "p1", scopePath: "RJ00000101", detectedSourceID: work.sourceID,
                  recognitionIssue: nil, resolvedWork: work)
        ])
        snapshot.entries = [
            .init(id: "e1", packageID: "p1", groupID: "g1", assetID: "main1",
                  originalPath: "RJ00000101/01_序章.lrc", relativeTrackPath: "01_序章.lrc")
        ]
        snapshot.assets = [
            .init(id: "main1", relativeStoragePath: "Assets/main1.lrc",
                  byteCount: 20, format: "lrc", isSynchronized: true)
        ]

        let freeTalk = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                            relativePath: ["01_フリートーク.wav"], trackHash: nil, duration: nil)
        let talkResolution = SubtitleMatching.resolve(context: freeTalk, snapshot: snapshot)
        XCTAssertNil(talkResolution.automaticCandidate)
        XCTAssertEqual(talkResolution.candidates.count, 1)

        let bonus = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                         relativePath: ["01_自由访谈.mp3"], trackHash: nil, duration: nil)
        XCTAssertNil(SubtitleMatching.resolve(context: bonus, snapshot: snapshot).automaticCandidate)

        let main = SubtitleTrackContext(workID: work.workID, sourceID: work.sourceID,
                                        relativePath: ["01_开篇.wav"], trackHash: nil, duration: nil)
        XCTAssertEqual(SubtitleMatching.resolve(context: main, snapshot: snapshot).automaticCandidate?.assetID, "main1")

        // 双方都带访谈身份且同名时仍应精准自动命中。
        snapshot.entries.append(.init(id: "e2", packageID: "p1", groupID: "g1", assetID: "talk1",
                                      originalPath: "RJ00000101/01_フリートーク.lrc",
                                      relativeTrackPath: "01_フリートーク.lrc"))
        snapshot.assets.append(.init(id: "talk1", relativeStoragePath: "Assets/talk1.lrc",
                                     byteCount: 20, format: "lrc", isSynchronized: true))
        XCTAssertEqual(SubtitleMatching.resolve(context: freeTalk, snapshot: snapshot).automaticCandidate?.assetID, "talk1")
    }

    func testUnresolvedMainSiteWorkResolvesImmediatelyByRJAndToleratesTitleWrappers() {
        var snapshot = SubtitleLibrarySnapshot(groups: [
            .init(id: "g1", packageID: "p1", scopePath: "RJ00910003 作品标题", detectedSourceID: "RJ00910003",
                  recognitionIssue: nil, resolvedWork: nil)
        ])
        snapshot.entries = [
            .init(id: "e1", packageID: "p1", groupID: "g1", assetID: "a1",
                  originalPath: "RJ00910003 作品标题/字幕/01_耳舐め.lrc",
                  relativeTrackPath: "RJ00910003 作品标题/字幕/01_耳舐め.lrc")
        ]
        snapshot.assets = [
            .init(id: "a1", relativeStoragePath: "Assets/a1.lrc",
                  byteCount: 20, format: "lrc", isSynchronized: true)
        ]

        let mainSiteByStem = SubtitleTrackContext(workID: 910003, sourceID: "RJ910003",
                                                  relativePath: ["01_耳舐め.wav"], trackHash: "910003/1", duration: nil)
        XCTAssertEqual(SubtitleMatching.resolve(context: mainSiteByStem, snapshot: snapshot).automaticCandidate?.assetID, "a1")

        let mainSiteByOrdinal = SubtitleTrackContext(workID: 910003, sourceID: "RJ910003",
                                                     relativePath: ["01_开篇.wav"], trackHash: "910003/2", duration: nil)
        XCTAssertEqual(SubtitleMatching.resolve(context: mainSiteByOrdinal, snapshot: snapshot).automaticCandidate?.assetID, "a1")

        // 非主站目录标识不得跨来源直接按 RJ 挂载本地字幕。
        let externalTrack = SubtitleTrackContext(catalogueID: "external:test", workID: 910003, sourceID: "RJ910003",
                                                 relativePath: ["01_耳舐め.wav"], trackHash: nil, duration: nil)
        XCTAssertTrue(SubtitleMatching.resolve(context: externalTrack, snapshot: snapshot).candidates.isEmpty)
    }

    func testMultiFormatAudioAndMegaPackWrappersAutoMatchUniqueWorkTracks() {
        let grouped = SubtitleGrouping.group(
            path: "20260101[100部]示例整合包/分类目录/RJ01910002 【作品标题】/track1_主线.lrc",
            packageName: "20260101[100部]示例整合包.zip"
        )
        XCTAssertEqual(grouped.sourceID, "RJ01910002")
        XCTAssertEqual(grouped.relativeTrackPath, "RJ01910002 【作品标题】/track1_主线.lrc")

        // 已按旧规则入库、仍带整合包外层目录与纯序命名的条目，也能在不重导的情况下自动对齐多格式音轨。
        var snapshot = SubtitleLibrarySnapshot(groups: [
            .init(id: "g1", packageID: "p1", scopePath: "RJ01910002", detectedSourceID: "RJ01910002", recognitionIssue: nil)
        ])
        for index in 1...5 {
            let path = "20260101[100部]示例整合包/RJ01910002 【作品标题】/0\(index).lrc"
            snapshot.entries.append(.init(
                id: "e\(index)", packageID: "p1", groupID: "g1", assetID: "a\(index)",
                originalPath: path, relativeTrackPath: path
            ))
            snapshot.assets.append(.init(
                id: "a\(index)", relativeStoragePath: "Assets/a\(index).lrc",
                byteCount: 20, format: "lrc", isSynchronized: true
            ))
        }

        for folder in [["MP3 (320kbps)"], ["高音質 WAV"], ["音声", "WAV 24bit"]] {
            let ctx = SubtitleTrackContext(
                workID: 1910002, sourceID: "RJ01910002",
                relativePath: folder + ["track1_主线音轨.mp3"],
                trackHash: nil, duration: 600
            )
            let resolved = SubtitleMatching.resolve(context: ctx, snapshot: snapshot)
            XCTAssertEqual(resolved.automaticCandidate?.assetID, "a1", folder.joined(separator: "/"))
        }

        // 自由访谈等非正篇角色音轨仍保持严格隔离，不借用正篇 track1 字幕。
        let talkCtx = SubtitleTrackContext(
            workID: 1910002, sourceID: "RJ01910002",
            relativePath: ["MP3", "01_フリートーク.mp3"], trackHash: nil, duration: 600
        )
        XCTAssertNil(SubtitleMatching.resolve(context: talkCtx, snapshot: snapshot).automaticCandidate)
    }

    func testSameRJGroupsShareCandidatesAcrossEditionsLocalAndSelfHosted() {
        let verifiedWork = SubtitleWorkReference(catalogueID: "asmr.one", workID: 910050, sourceID: "RJ00910050", title: "作品A")
        var snapshot = SubtitleLibrarySnapshot(groups: [
            .init(id: "g1", packageID: "p1", scopePath: "RJ00910050", detectedSourceID: "RJ00910050",
                  recognitionIssue: nil, resolvedWork: verifiedWork, isManuallyAssociated: true)
        ], verifiedWorks: [verifiedWork])
        snapshot.entries = [
            .init(id: "e1", packageID: "p1", groupID: "g1", assetID: "a1",
                  originalPath: "RJ00910050/01_耳舐め.lrc", relativeTrackPath: "01_耳舐め.lrc"),
            .init(id: "e2", packageID: "p1", groupID: "g1", assetID: "a2",
                  originalPath: "RJ00910050/02_囁き.lrc", relativeTrackPath: "02_囁き.lrc")
        ]
        snapshot.assets = [
            .init(id: "a1", relativeStoragePath: "Assets/a1.lrc", byteCount: 20, format: "lrc", isSynchronized: true),
            .init(id: "a2", relativeStoragePath: "Assets/a2.lrc", byteCount: 20, format: "lrc", isSynchronized: true)
        ]

        // 同 RJ 的主站其他版本（不同 workID）、本地导入（负数 workID）与自建音源均应共享候选。
        let anotherEdition = SubtitleTrackContext(catalogueID: "asmr.one", workID: 990050, sourceID: "RJ910050",
                                                  relativePath: ["01_フリートーク.wav"], trackHash: "990050/1", duration: nil)
        XCTAssertEqual(Set(SubtitleMatching.resolve(context: anotherEdition, snapshot: snapshot).candidates.map(\.assetID)), ["a1", "a2"])

        let localTrack = SubtitleTrackContext(catalogueID: "local", workID: -101, sourceID: "RJ00910050",
                                              relativePath: ["01_耳舐め.wav"], trackHash: "local/1", duration: nil)
        let localMatch = SubtitleMatching.resolve(context: localTrack, snapshot: snapshot)
        XCTAssertEqual(Set(localMatch.candidates.map(\.assetID)), ["a1", "a2"])
        XCTAssertEqual(localMatch.automaticCandidate?.assetID, "a1")

        let selfHostedTrack = SubtitleTrackContext(catalogueID: "selfhosted_nas", workID: 55, sourceID: "RJ910050",
                                                   relativePath: ["02_囁き.mp3"], trackHash: "nas/2", duration: nil)
        let selfHostedMatch = SubtitleMatching.resolve(context: selfHostedTrack, snapshot: snapshot)
        XCTAssertEqual(Set(selfHostedMatch.candidates.map(\.assetID)), ["a1", "a2"])
        XCTAssertEqual(selfHostedMatch.automaticCandidate?.assetID, "a2")

        // 外源网站仍保持严格隔离。
        let externalTrack = SubtitleTrackContext(catalogueID: "external:test", workID: 990050, sourceID: "RJ910050",
                                                 relativePath: ["01_耳舐め.wav"], trackHash: nil, duration: nil)
        XCTAssertTrue(SubtitleMatching.resolve(context: externalTrack, snapshot: snapshot).candidates.isEmpty)

        let lookup = SubtitleMatchLookupIndex(snapshot: snapshot)
        XCTAssertEqual(lookup.candidateGroups(for: anotherEdition).map(\.id), ["g1"])
        XCTAssertEqual(lookup.candidateGroups(for: localTrack).map(\.id), ["g1"])
        XCTAssertEqual(lookup.candidateGroups(for: selfHostedTrack).map(\.id), ["g1"])
        XCTAssertTrue(lookup.candidateGroups(for: externalTrack).isEmpty)
    }
}
