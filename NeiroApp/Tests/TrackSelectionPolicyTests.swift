import XCTest
@testable import Neiro

final class TrackSelectionPolicyTests: XCTestCase {
    func testAudioFormatOrderNormalizesAndAppendsMissingFormats() {
        XCTAssertEqual(
            TrackSelectionPolicy.audioFormatOrder(from: " MP3, flac,mp3,unknown"),
            ["mp3", "flac", "wav", "opus", "m4a", "aac"]
        )
        XCTAssertEqual(
            TrackSelectionPolicy.audioFormatOrder(from: nil),
            TrackSelectionPolicy.defaultAudioFormats
        )
    }

    func testFormatPrioritySelectsBestDuplicateAndKeepsUniqueTracksInOrder() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Tracks","children":[
            {"type":"audio","title":"Track 01.mp3","hash":"1/01-mp3"},
            {"type":"audio","title":"Track 01.flac","hash":"1/01-flac"},
            {"type":"audio","title":"Track 02.wav","hash":"1/02-wav"}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: ["flac", "wav", "mp3", "opus", "m4a", "aac"],
            preferNoSoundEffects: false
        )

        XCTAssertEqual(selected.compactMap(\.hash), ["1/01-flac", "1/02-wav"])
    }

    func testExternalCanonicalNamesRemainInAutomaticAndClickedSiblingQueues() throws {
        let names = ["caf\u{00E9}.mp3", "cafe\u{0301}.mp3", "caf%C3%A9.mp3", "03.mp3"]
        let nodes = try names.map { try externalAudio($0) }
        let paths = [[0], [1], [2], [3]]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: false), paths)
        for requested in [[0], [1]] {
            XCTAssertEqual(TrackSelectionPolicy.siblingAudioPaths(in: nodes, for: requested,
                                                                  formatOrder: ["wav", "mp3"]), paths)
        }
        let selected = TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav", "mp3"],
                                                              preferNoSoundEffects: false)
        XCTAssertEqual(selected.map { Data($0.title.utf8) }, names.map { Data($0.utf8) })
    }

    func testExternalUnicodeIdentityIsPreservedBeforeLowercasing() throws {
        // U+0130 小写化会变成 i + U+0307；必须在这一步之前保留不同原始名字。
        let nodes = try [externalAudio("\u{0130}.mp3"), externalAudio("i\u{0307}.mp3")]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["mp3"],
                                                               preferNoSoundEffects: false), [[0], [1]])
        XCTAssertEqual(TrackSelectionPolicy.siblingAudioPaths(in: nodes, for: [1], formatOrder: ["mp3"]),
                       [[0], [1]])
    }

    func testExternalASCIINormalizationKeepsAmbiguousSameFormatFilesInTreeOrder() throws {
        let nodes = try [
            externalAudio("a-b.mp3"), externalAudio("unique.mp3"), externalAudio("a_b.mp3"),
            externalAudio("A B.MP3"), externalAudio("ab.wav")
        ]
        let paths = [[0], [1], [2], [3], [4]]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: false), paths)
        XCTAssertEqual(TrackSelectionPolicy.siblingAudioPaths(in: nodes, for: [2], formatOrder: ["wav", "mp3"]),
                       paths, "同格式真实键不同，整组保留且不跨越中间曲目重排")
    }

    func testExternalUnambiguousASCIIFormatsStillUsePreferenceAndExplicitSelection() throws {
        let nodes = try [
            externalAudio("01 Voice.MP3"), externalAudio("01_voice.wav"), externalAudio("02-bonus.mp3")
        ]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: false), [[1], [2]])
        XCTAssertEqual(TrackSelectionPolicy.siblingAudioPaths(in: nodes, for: [0], formatOrder: ["wav", "mp3"]),
                       [[0], [2]])
    }

    func testExternalCanonicalStemsApplyFormatPreferenceIndependently() throws {
        let nodes = try [
            externalAudio("caf\u{00E9}.mp3"), externalAudio("caf\u{00E9}.wav"),
            externalAudio("cafe\u{0301}.mp3"), externalAudio("cafe\u{0301}.wav"), externalAudio("03.mp3")
        ]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: false), [[1], [3], [4]])
        XCTAssertEqual(TrackSelectionPolicy.siblingAudioPaths(in: nodes, for: [2], formatOrder: ["wav", "mp3"]),
                       [[1], [2], [4]])
    }

    func testExternalEffectsAndFormatPreferencesKeepTheirExistingOrder() throws {
        let nodes = try [
            TrackNode(type: .folder, title: "SE", hash: "dir:work/SE", children: [
                externalAudio("01.mp3", directory: "work/SE"), externalAudio("01.wav", directory: "work/SE")
            ], sourceTrackMount: SourceTrackMount(rawTrackKey: "work/SE")),
            TrackNode(type: .folder, title: "NoSE", hash: "dir:work/NoSE", children: [
                externalAudio("01.mp3", directory: "work/NoSE"), externalAudio("01.wav", directory: "work/NoSE")
            ], sourceTrackMount: SourceTrackMount(rawTrackKey: "work/NoSE"))
        ]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: false), [[0, 1]])
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: true), [[1, 1]])
    }

    func testExternalAmbiguousTracksPreventOuterFormatDirectoryCollapse() throws {
        let nodes = try [
            TrackNode(type: .folder, title: "MP3", hash: "dir:work/MP3", children: [
                externalAudio("a-b.mp3", directory: "work/MP3"), externalAudio("a_b.mp3", directory: "work/MP3")
            ], sourceTrackMount: SourceTrackMount(rawTrackKey: "work/MP3")),
            TrackNode(type: .folder, title: "WAV", hash: "dir:work/WAV", children: [
                externalAudio("ab.wav", directory: "work/WAV")
            ], sourceTrackMount: SourceTrackMount(rawTrackKey: "work/WAV"))
        ]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: false), [[0, 0], [0, 1], [1, 0]])
    }

    func testOfficialCanonicalTitleGroupingKeepsExistingBehavior() throws {
        let nodes = try [
            TrackNode(type: .audio, title: "caf\u{00E9}.mp3", hash: "1/mp3"),
            TrackNode(type: .audio, title: "cafe\u{0301}.wav", hash: "1/wav")
        ]
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: ["wav", "mp3"],
                                                               preferNoSoundEffects: false), [[1]])
        XCTAssertEqual(TrackSelectionPolicy.siblingAudioPaths(in: nodes, for: [0], formatOrder: ["wav", "mp3"]), [[0]])
    }

    func testMultiDiscSameNameTracksAreNotDeduped() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Disc 1","children":[
            {"type":"audio","title":"Track01.mp3","hash":"1/d1-01-mp3"},
            {"type":"audio","title":"Track01.flac","hash":"1/d1-01-flac"},
            {"type":"audio","title":"Track02.mp3","hash":"1/d1-02-mp3"}
          ]},
          {"type":"folder","title":"Disc 2","children":[
            {"type":"audio","title":"Track01.mp3","hash":"1/d2-01-mp3"},
            {"type":"audio","title":"Track02.mp3","hash":"1/d2-02-mp3"}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: false
        )

        XCTAssertEqual(
            selected.compactMap(\.hash),
            ["1/d1-01-flac", "1/d1-02-mp3", "1/d2-01-mp3", "1/d2-02-mp3"]
        )
    }

    func testChapterFoldersWithSameStemAreAllKept() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"前篇","children":[
            {"type":"audio","title":"01.wav","hash":"1/p1-01"},
            {"type":"audio","title":"02.wav","hash":"1/p1-02"}
          ]},
          {"type":"folder","title":"后篇","children":[
            {"type":"audio","title":"01.wav","hash":"1/p2-01"},
            {"type":"audio","title":"02.wav","hash":"1/p2-02"}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: false
        )

        XCTAssertEqual(
            selected.compactMap(\.hash),
            ["1/p1-01", "1/p1-02", "1/p2-01", "1/p2-02"]
        )
    }

    func testTappedVariantStaysInItsDirectoryAndKeepsTheExplicitFormat() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Disc 1","children":[
            {"type":"audio","title":"Track01.mp3","hash":"1/d1-01-mp3"}
          ]},
          {"type":"folder","title":"Disc 2","children":[
            {"type":"audio","title":"Track01.mp3","hash":"1/d2-01-mp3"},
            {"type":"audio","title":"Track01.flac","hash":"1/d2-01-flac"}
          ]}
        ]
        """)
        XCTAssertEqual(
            TrackSelectionPolicy.siblingAudioPaths(
                in: nodes, for: [1, 0], formatOrder: TrackSelectionPolicy.defaultAudioFormats
            ),
            [[1, 0]]
        )
    }

    func testNoSoundEffectsFolderWinsAndUsesPreferredFormat() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Versions","children":[
            {"type":"folder","title":"SE","children":[
              {"type":"audio","title":"Track 01.flac","hash":"1/se-01-flac"},
              {"type":"audio","title":"Track 02.mp3","hash":"1/se-02-mp3"}
            ]},
            {"type":"folder","title":"No SE","children":[
              {"type":"audio","title":"Track 01.mp3","hash":"1/clean-01-mp3"},
              {"type":"audio","title":"Track 01.flac","hash":"1/clean-01-flac"},
              {"type":"audio","title":"Track 02.mp3","hash":"1/clean-02-mp3"}
            ]}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: ["flac", "wav", "mp3", "opus", "m4a", "aac"],
            preferNoSoundEffects: true
        )

        XCTAssertEqual(selected.compactMap(\.hash), ["1/clean-01-flac", "1/clean-02-mp3"])
    }

    func testNoSoundEffectsPreferenceRequiresBothKeywordGroups() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"No Music","children":[
            {"type":"audio","title":"Track 01.mp3","hash":"1/no-music"}
          ]},
          {"type":"folder","title":"SE Only","children":[
            {"type":"audio","title":"Track 02.mp3","hash":"1/se-only"}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: true
        )

        XCTAssertEqual(selected.compactMap(\.hash), ["1/no-music", "1/se-only"])
    }

    func testEnglishKeywordsSupportCamelCaseWithoutMatchingNoise() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Noise","children":[
            {"type":"audio","title":"Track 01.mp3","hash":"1/noise"}
          ]},
          {"type":"folder","title":"NoSE","children":[
            {"type":"audio","title":"Track 01.wav","hash":"1/no-se"}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: true
        )

        XCTAssertEqual(selected.compactMap(\.hash), ["1/noise", "1/no-se"])
    }

    func testJapaneseKeywordsSelectNoEffectFolder() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"効果音カット","children":[
            {"type":"audio","title":"Track 01.mp3","hash":"1/effects-cut"}
          ]},
          {"type":"folder","title":"SEなし","children":[
            {"type":"audio","title":"Track 01.wav","hash":"1/se-none"}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: true
        )

        XCTAssertEqual(selected.compactMap(\.hash), ["1/se-none"])
    }

    func testSimplifiedChineseKeywordsSelectNoEffectFolder() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"SE","children":[
            {"type":"audio","title":"Track 01.mp3","hash":"1/se"}
          ]},
          {"type":"folder","title":"音效无","children":[
            {"type":"audio","title":"Track 01.wav","hash":"1/simplified"}
          ]}
        ]
        """)

        let selected = TrackSelectionPolicy.selectAudioNodes(
            from: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: true
        )

        XCTAssertEqual(selected.compactMap(\.hash), ["1/simplified"])
    }

    func testRootQueueKeepsRequestedFormatAndAppliesPreferenceToOtherSiblings() throws {
        let nodes = try decodeTree("""
        [
          {"type":"audio","title":"Track 01.mp3","hash":"1/01-mp3"},
          {"type":"audio","title":"Track 01.flac","hash":"1/01-flac"},
          {"type":"audio","title":"Track 02.mp3","hash":"1/02-mp3"},
          {"type":"folder","title":"Bonus","children":[
            {"type":"audio","title":"Track 03.wav","hash":"1/03"}
          ]},
          {"type":"audio","title":"Track 02.flac","hash":"1/02-flac"},
          {"type":"text","title":"readme.txt","hash":"1/readme"}
        ]
        """)
        XCTAssertEqual(
            TrackSelectionPolicy.siblingAudioPaths(
                in: nodes, for: [0], formatOrder: TrackSelectionPolicy.defaultAudioFormats
            ),
            [[0], [4]]
        )
    }

    func testNestedQueueExcludesDescendantsParentsAndParallelVersions() throws {
        let nodes = try decodeTree("""
        [
          {"type":"audio","title":"Root.mp3","hash":"1/root"},
          {"type":"folder","title":"Versions","children":[
            {"type":"audio","title":"Parent.mp3","hash":"1/parent"},
            {"type":"folder","title":"SE","children":[
              {"type":"audio","title":"01.mp3","hash":"1/se-01"},
              {"type":"folder","title":"Bonus","children":[
                {"type":"audio","title":"01.mp3","hash":"1/bonus"}
              ]},
              {"type":"audio","title":"02.mp3","hash":"1/se-02"}
            ]},
            {"type":"folder","title":"No SE","children":[
              {"type":"audio","title":"01.mp3","hash":"1/clean"}
            ]}
          ]}
        ]
        """)
        XCTAssertEqual(
            TrackSelectionPolicy.siblingAudioPaths(
                in: nodes, for: [1, 1, 2], formatOrder: TrackSelectionPolicy.defaultAudioFormats
            ),
            [[1, 1, 0], [1, 1, 2]]
        )
    }

    func testIdenticalHashAndTitleInDuplicateNamedFoldersStillUseTheRequestedPath() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Disc","children":[
            {"type":"audio","title":"01.mp3","hash":"1/shared"},
            {"type":"audio","title":"02.mp3","hash":"1/first-only"}
          ]},
          {"type":"folder","title":"Disc","children":[
            {"type":"audio","title":"01.mp3","hash":"1/shared"},
            {"type":"audio","title":"03.mp3","hash":"1/second-only"}
          ]}
        ]
        """)
        XCTAssertEqual(
            TrackSelectionPolicy.siblingAudioPaths(
                in: nodes, for: [1, 0], formatOrder: TrackSelectionPolicy.defaultAudioFormats
            ),
            [[1, 0], [1, 1]]
        )
    }

    func testInvalidOrNonAudioPathsNeverFallBackToTheWholeWork() throws {
        let nodes = try decodeTree("""
        [
          {"type":"audio","title":"01.mp3","hash":"1/01"},
          {"type":"folder","title":"Empty"},
          {"type":"text","title":"readme.txt","hash":"1/readme"}
        ]
        """)
        for path in [[], [-1], [3], [1], [1, 0], [0, 0], [2]] {
            XCTAssertTrue(
                TrackSelectionPolicy.siblingAudioPaths(
                    in: nodes, for: path, formatOrder: TrackSelectionPolicy.defaultAudioFormats
                ).isEmpty,
                "Invalid path must not expand playback: \(path)"
            )
        }
    }

    @MainActor
    func testQueueMappingKeepsRequestedFolderSubtitleAndSkipsUnplayableSiblings() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FolderQueueURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = AsmrAPI(client: APIClient(baseURL: URL(string: "https://folder-queue.test")!,
                                            session: session))
        let work = try JSONDecoder().decode(Work.self, from: Data(FolderQueueURLProtocol.workJSON.utf8))
        let vm = WorkDetailViewModel(work: work, api: api)
        await vm.load()
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.audioTracks.count, 4)

        let requested = try XCTUnwrap(TrackNode.node(at: [1, 0], in: vm.tracks))
        let queue = try XCTUnwrap(vm.playbackQueue(at: [1, 0], requested: requested,
                                                 formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(queue.tracks.map(\.title), ["01.mp3", "03.mp3"])
        XCTAssertEqual(queue.tracks.compactMap(\.hash), ["1/shared", "1/second-only"])
        XCTAssertEqual(queue.startIndex, 0)
        XCTAssertEqual(queue.tracks[0].lyricUrl, "https://folder-queue.test/second.vtt")

        let laterTrack = try XCTUnwrap(TrackNode.node(at: [1, 2], in: vm.tracks))
        let laterQueue = try XCTUnwrap(vm.playbackQueue(at: [1, 2], requested: laterTrack,
                                                      formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(laterQueue.tracks.map(\.title), ["01.flac", "03.mp3"])
        XCTAssertEqual(laterQueue.startIndex, 1)

        let invalid = try XCTUnwrap(TrackNode.node(at: [1, 4], in: vm.tracks))
        XCTAssertNil(vm.playbackQueue(at: [1, 4], requested: invalid,
                                     formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertNil(vm.playbackQueue(at: [1, 2], requested: requested,
                                     formatOrder: TrackSelectionPolicy.defaultAudioFormats))

        let automatic = vm.automaticPlaybackTracks(formatOrder: ["mp3"], preferNoSoundEffects: true)
        XCTAssertEqual(automatic.compactMap(\.hash), ["1/shared", "1/shared", "1/second-only"])
        XCTAssertEqual(automatic.prefix(2).compactMap(\.lyricUrl),
                       ["https://folder-queue.test/first.vtt", "https://folder-queue.test/second.vtt"])
        let firstContext = try XCTUnwrap(automatic[0].subtitleContext)
        let secondContext = try XCTUnwrap(automatic[1].subtitleContext)
        XCTAssertNotEqual(firstContext.stableKey, secondContext.stableKey,
                          "同 hash 的不同目录必须保留各自的字幕绑定")
        XCTAssertEqual(queue.tracks[0].subtitleContext, automatic[1].subtitleContext)
        let restored = try XCTUnwrap(vm.resumePlaybackQueue(track: queue.tracks[0],
            formatOrder: TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(restored.tracks[0].subtitleContext?.stableKey, secondContext.stableKey)
        XCTAssertEqual(restored.tracks[0].lyricUrl, "https://folder-queue.test/second.vtt")
        XCTAssertEqual(restored.startIndex, 0)
        XCTAssertNil(vm.resumePlaybackQueue(trackHash: "1/shared",
                                            formatOrder: TrackSelectionPolicy.defaultAudioFormats),
                     "旧 hash 断点缺少目录身份，不能猜测切换到另一个目录的字幕")
    }

    @MainActor
    func testAutomaticPlaybackUsesBothPreferencesWhileResumeAndManualSelectionKeepExplicitVersion() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FolderQueueURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = AsmrAPI(client: APIClient(baseURL: URL(string: "https://folder-queue.test")!, session: session))
        let work = try JSONDecoder().decode(Work.self, from: Data(FolderQueueURLProtocol.preferencesWorkJSON.utf8))
        let vm = WorkDetailViewModel(work: work, api: api)
        await vm.load()
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.audioTracks.count, 8)

        XCTAssertEqual(vm.automaticPlaybackTracks(formatOrder: ["wav"], preferNoSoundEffects: true).compactMap(\.hash),
                       ["2/d1-wav-clean", "2/d2-wav-clean"])
        XCTAssertEqual(vm.automaticPlaybackTracks(formatOrder: ["mp3"], preferNoSoundEffects: true).compactMap(\.hash),
                       ["2/d1-mp3-clean", "2/d2-mp3-clean"])
        XCTAssertEqual(vm.automaticPlaybackTracks(formatOrder: ["wav"], preferNoSoundEffects: false).compactMap(\.hash),
                       ["2/d1-wav-se", "2/d2-wav-se"])

        let requestedPath = [0, 0, 0, 0]
        let requested = try XCTUnwrap(TrackNode.node(at: requestedPath, in: vm.tracks))
        let manual = try XCTUnwrap(vm.playbackQueue(at: requestedPath, requested: requested, formatOrder: ["wav"]))
        XCTAssertEqual(manual.tracks.compactMap(\.hash), ["2/d1-mp3-se"])
        let resumed = try XCTUnwrap(vm.resumePlaybackQueue(trackHash: "2/d2-mp3-se", formatOrder: ["wav"]))
        XCTAssertEqual(resumed.tracks.compactMap(\.hash), ["2/d2-mp3-se"])
        XCTAssertEqual(resumed.startIndex, 0)
        XCTAssertNil(vm.resumePlaybackQueue(trackHash: "2/missing", formatOrder: ["wav"]))
    }

    func testPreferredDirectoryDescendsThroughContainerAndFormatVersion() throws {
        let nodes = try decodeTree("""
        [{"type":"folder","title":"作品","children":[
          {"type":"folder","title":"MP3","children":[{"type":"audio","title":"01.mp3","hash":"1/mp3"}]},
          {"type":"folder","title":"WAV","children":[{"type":"audio","title":"01.wav","hash":"1/wav"}]}
        ]}]
        """)
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: ["wav", "mp3"], preferNoSoundEffects: false), [0, 1])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: ["mp3", "wav"], preferNoSoundEffects: false), [0, 0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(
            from: nodes, formatOrder: ["wav", "mp3"], preferNoSoundEffects: false).compactMap(\.hash), ["1/wav"])
    }

    func testPreferredDirectoryAppliesPureVoiceThenFormat() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"SE","children":[{"type":"audio","title":"01.flac","hash":"1/se"}]},
          {"type":"folder","title":"No SE","children":[
            {"type":"folder","title":"MP3","children":[{"type":"audio","title":"01.mp3","hash":"1/clean-mp3"}]},
            {"type":"folder","title":"WAV","children":[{"type":"audio","title":"01.wav","hash":"1/clean-wav"}]}
          ]}
        ]
        """)
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: ["wav"], preferNoSoundEffects: true), [1, 1])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: ["wav"], preferNoSoundEffects: false), [0])
    }

    func testPureVoiceSelectionKeepsBothDiscsAndStopsNavigationAtTheirParent() throws {
        let nodes = try decodeTree("""
        [{"type":"folder","title":"作品","children":[
          {"type":"folder","title":"Disc 1","children":[
            {"type":"folder","title":"SE","children":[{"type":"audio","title":"01.mp3","hash":"1/d1-se"}]},
            {"type":"folder","title":"No SE","children":[{"type":"audio","title":"01.mp3","hash":"1/d1-clean"}]}
          ]},
          {"type":"folder","title":"Disc 2","children":[
            {"type":"folder","title":"SE","children":[{"type":"audio","title":"01.mp3","hash":"1/d2-se"}]},
            {"type":"folder","title":"No SE","children":[{"type":"audio","title":"01.mp3","hash":"1/d2-clean"}]}
          ]}
        ]}]
        """)
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: [], preferNoSoundEffects: true), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(
            from: nodes, formatOrder: [], preferNoSoundEffects: true).compactMap(\.hash),
                       ["1/d1-clean", "1/d2-clean"])
    }

    func testVersionWithExtraTracksIsNotDiscarded() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"MP3","children":[
            {"type":"audio","title":"01.mp3","hash":"1/mp3"},
            {"type":"audio","title":"Bonus.mp3","hash":"1/bonus"}
          ]},
          {"type":"folder","title":"FLAC","children":[{"type":"audio","title":"01.flac","hash":"1/flac"}]}
        ]
        """)
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: [], preferNoSoundEffects: false), [])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(
            from: nodes, formatOrder: [], preferNoSoundEffects: false).compactMap(\.hash),
                       ["1/mp3", "1/bonus", "1/flac"])
    }

    func testUnknownFoldersAndRootAudioPreventAutomaticDescent() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"前篇","children":[{"type":"audio","title":"01.mp3","hash":"1/first"}]},
          {"type":"folder","title":"后篇","children":[{"type":"audio","title":"01.flac","hash":"1/second"}]}
        ]
        """)
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: [], preferNoSoundEffects: true), [])
        let rootAudio = try decodeTree("""
        [{"type":"audio","title":"Opening.mp3","hash":"1/opening"},
         {"type":"folder","title":"Main","children":[{"type":"audio","title":"01.mp3","hash":"1/main"}]}]
        """)
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: rootAudio, formatOrder: [], preferNoSoundEffects: true), [])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: [], formatOrder: [], preferNoSoundEffects: true), [])
    }

    func testFormatDirectoriesWithDifferentChapterLayoutAreNotEquivalent() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"MP3","children":[
            {"type":"folder","title":"Disc 1","children":[{"type":"audio","title":"01.mp3","hash":"1/mp3"}]}
          ]},
          {"type":"folder","title":"WAV","children":[
            {"type":"folder","title":"Disc 2","children":[{"type":"audio","title":"01.wav","hash":"1/wav"}]}
          ]}
        ]
        """)
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: [], preferNoSoundEffects: false), [])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(
            from: nodes, formatOrder: [], preferNoSoundEffects: false).count, 2)
    }

    func testEffectsMarkersDoNotMergeDifferentDiscsOrIndependentContent() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Disc 1 SE","children":[{"type":"audio","title":"01.mp3","hash":"1/d1-se"}]},
          {"type":"folder","title":"Disc 2 No SE","children":[{"type":"audio","title":"01.mp3","hash":"1/d2-clean"}]},
          {"type":"folder","title":"Bonus SE","children":[{"type":"audio","title":"01.mp3","hash":"1/bonus"}]}
        ]
        """)
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(
            from: nodes, formatOrder: [], preferNoSoundEffects: true).compactMap(\.hash),
                       ["1/d1-se", "1/d2-clean", "1/bonus"])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: [], preferNoSoundEffects: true), [])
    }

    func testMatchingDiscNamesAllowEffectsVersionSelection() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"Disc 1 SE","children":[{"type":"audio","title":"01.mp3","hash":"1/se"}]},
          {"type":"folder","title":"Disc 1 NoSE","children":[{"type":"audio","title":"01.wav","hash":"1/clean"}]}
        ]
        """)
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(
            in: nodes, formatOrder: [], preferNoSoundEffects: true), [[1, 0]])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: [], preferNoSoundEffects: true), [1])
    }

    func testDuplicateFormatFolderNamesRemainIndependent() throws {
        let nodes = try decodeTree("""
        [
          {"type":"folder","title":"MP3","children":[{"type":"audio","title":"01.mp3","hash":"1/first"}]},
          {"type":"folder","title":"MP3","children":[{"type":"audio","title":"01.mp3","hash":"1/second"}]},
          {"type":"folder","title":"WAV","children":[{"type":"audio","title":"01.wav","hash":"1/wav"}]}
        ]
        """)
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(
            in: nodes, formatOrder: ["wav"], preferNoSoundEffects: false), [[0, 0], [1, 0], [2, 0]])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(
            in: nodes, formatOrder: ["wav"], preferNoSoundEffects: false), [])
    }

    func testMixedFormatAndPureVoiceScreenshotTreeDescendsToAllSixTracks() throws {
        let nodes = try versionFixture([
            audioFolder("mp3", format: "mp3", prefix: "normal-mp3"),
            audioFolder("wav", format: "wav", prefix: "normal-wav"),
            audioFolder("无 se", format: "wav", prefix: "clean"),
            folder("台本", children: [["type": "text", "title": "台本.txt", "hash": "1/script"]])
        ])
        for preferClean in [false, true] {
            for order in [["wav", "mp3"], ["mp3", "wav"]] {
                let index = preferClean ? 2 : (order[0] == "wav" ? 1 : 0)
                assertVersionSelection(nodes, order: order, preferClean: preferClean,
                                       path: [0, index], prefix: preferClean ? "clean" : "normal-" + order[0])
            }
        }
    }

    func testMixedVersionsContinueThroughWrapperAndNestedCleanFormats() throws {
        let nodes = try versionFixture([folder("音声", children: [
            audioFolder("mp3", format: "mp3", prefix: "normal-mp3"),
            audioFolder("wav", format: "wav", prefix: "normal-wav"),
            folder("効果音なし", children: [
                audioFolder("MP3版", format: "mp3", prefix: "clean-mp3"),
                audioFolder("WAV (16bit)", format: "wav", prefix: "clean-wav")
            ])
        ])])
        for preferClean in [false, true] {
            for order in [["wav", "mp3"], ["mp3", "wav"]] {
                let formatIndex = order[0] == "wav" ? 1 : 0
                let path = preferClean ? [0, 0, 2, formatIndex] : [0, 0, formatIndex]
                assertVersionSelection(nodes, order: order, preferClean: preferClean, path: path,
                                       prefix: (preferClean ? "clean-" : "normal-") + order[0])
            }
        }
    }

    func testFormatBeforeEffectsUsesTheSamePreferenceOrder() throws {
        let nodes = try versionFixture(["mp3", "wav"].map { format in
            folder(format, children: [
                audioFolder("SEあり", format: format, prefix: "normal-" + format),
                audioFolder("SEなし", format: format, prefix: "clean-" + format)
            ])
        })
        for preferClean in [false, true] {
            for order in [["wav", "mp3"], ["mp3", "wav"]] {
                assertVersionSelection(nodes, order: order, preferClean: preferClean,
                                       path: [0, order[0] == "wav" ? 1 : 0, preferClean ? 1 : 0],
                                       prefix: (preferClean ? "clean-" : "normal-") + order[0])
            }
        }
    }

    func testEffectsPreferencePrecedesOuterFormatWhenOnlyOneVersionIsClean() throws {
        let nodes = try versionFixture([
            folder("MP3", children: [audioFolder("No Sound Effects", format: "mp3", prefix: "clean")]),
            folder("WAV", children: [audioFolder("SEあり", format: "wav", prefix: "normal")])
        ])
        assertVersionSelection(nodes, order: ["wav", "mp3"], preferClean: true, path: [0, 0, 0], prefix: "clean")
        assertVersionSelection(nodes, order: ["mp3", "wav"], preferClean: false, path: [0, 1, 0], prefix: "normal")
    }

    func testMultilingualVersionLabelsAndExplicitQualitySuffixes() throws {
        let cleanNames = ["无音效", "効果音なし", "効果音無し", "SEなし", "no sound effects", "without_sound_effects", "ＷＡＶ【効果音なし】"]
        for cleanName in cleanNames {
            let nodes = try versionFixture([
                audioFolder("ＭＰ３版", format: "mp3", prefix: "normal-mp3"),
                audioFolder("WAV (16bit / 44.1kHz)", format: "wav", prefix: "normal-wav"),
                audioFolder(cleanName, format: "wav", prefix: "clean")
            ])
            assertVersionSelection(nodes, order: ["mp3", "wav"], preferClean: true, path: [0, 2], prefix: "clean")
            assertVersionSelection(nodes, order: ["wav", "mp3"], preferClean: false, path: [0, 1], prefix: "normal-wav")
        }
        let combined = try versionFixture([
            audioFolder("WAV SEあり", format: "wav", prefix: "normal"),
            audioFolder("MP3 无音效", format: "mp3", prefix: "clean")
        ])
        assertVersionSelection(combined, order: ["wav", "mp3"], preferClean: true, path: [0, 1], prefix: "clean")
        assertVersionSelection(combined, order: ["mp3", "wav"], preferClean: false, path: [0, 0], prefix: "normal")
    }

    func testMixedVersionsPreserveIndependentFoldersAndAdditionalTracks() throws {
        for independentName in ["独立内容", "WAV 前篇", "Disc 2 No SE", "Noise", "WAV extras"] {
            let nodes = try versionFixture([
                audioFolder("mp3", format: "mp3", prefix: "normal-mp3"),
                audioFolder("wav", format: "wav", prefix: "normal-wav"),
                audioFolder("无 se", format: "wav", prefix: "clean"),
                audioFolder(independentName, format: "wav", prefix: "independent")
            ])
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                       preferNoSoundEffects: true), [0])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                 preferNoSoundEffects: true).compactMap(\.hash),
                           hashes("clean") + hashes("independent"))
        }
        let extra = try versionFixture([
            audioFolder("mp3", format: "mp3", prefix: "normal-mp3"),
            audioFolder("wav", format: "wav", prefix: "normal-wav"),
            audioFolder("NoSE", format: "wav", prefix: "clean", count: 7)
        ])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: extra, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: true), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: extra, formatOrder: ["wav"],
                                                             preferNoSoundEffects: true).compactMap(\.hash),
                       hashes("normal-wav") + hashes("clean", count: 7))
    }

    func testNumberedFormatDirectoriesUsePreferencesWithoutErasingDiscNames() throws {
        for names in [["01_mp3", "02_wav"], ["03：mp3", "04：wav"]] {
            let nodes = try versionFixture([
                audioFolder(names[0], format: "mp3", prefix: "mp3"),
                audioFolder(names[1], format: "wav", prefix: "wav")
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 1], prefix: "wav")
            assertVersionSelection(nodes, order: ["mp3"], preferClean: false, path: [0, 0], prefix: "mp3")
        }
        let discs = try versionFixture([
            audioFolder("01_mp3 Disc 1", format: "mp3", prefix: "disc1"),
            audioFolder("02_wav Disc 2", format: "wav", prefix: "disc2")
        ])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: discs, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: false), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: discs, formatOrder: ["wav"],
                                                             preferNoSoundEffects: false).compactMap(\.hash),
                       hashes("disc1") + hashes("disc2"))
    }

    func testDefaultEffectsPreferenceRecognizesCompactAndNumberedVersionLabels() throws {
        for cleanName in ["SEcut", "SEless", "SEoff", "SE（なし）", "SE【無し】", "SE: off", "02_wav SEなし"] {
            let nodes = try versionFixture([
                audioFolder(cleanName, format: "wav", prefix: "clean"),
                audioFolder("01_mp3 SEあり", format: "mp3", prefix: "normal")
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 1], prefix: "normal")
            assertVersionSelection(nodes, order: ["mp3"], preferClean: true, path: [0, 0], prefix: "clean")
        }
    }

    func testChapterNumberPrefixDoesNotMakeEffectsVersionClean() throws {
        let nodes = try versionFixture([
            audioFolder("No. 1 SE", format: "mp3", prefix: "normal"),
            audioFolder("No. 1 No SE", format: "wav", prefix: "clean")
        ])
        assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 0], prefix: "normal")
        assertVersionSelection(nodes, order: ["mp3"], preferClean: true, path: [0, 1], prefix: "clean")
    }

    func testEffectsOnlyContentIsNotAnAlternativeVoiceVersion() throws {
        let nodes = try versionFixture([
            audioFolder("SE Only", format: "wav", prefix: "effects-only"),
            audioFolder("SE", format: "mp3", prefix: "normal")
        ])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: false), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                             preferNoSoundEffects: false).compactMap(\.hash),
                       hashes("effects-only") + hashes("normal"))
    }

    func testNestedVersionsWithDifferentTrackCountsPreventOuterFormatCollapse() throws {
        let nodes = try versionFixture([
            folder("MP3", children: [
                audioFolder("SE", format: "mp3", prefix: "normal", count: 6),
                audioFolder("NoSE", format: "mp3", prefix: "clean", count: 7)
            ]),
            folder("WAV", children: [audioFolder("SE", format: "wav", prefix: "wav", count: 7)])
        ])
        for preferClean in [false, true] {
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                       preferNoSoundEffects: preferClean), [0])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                 preferNoSoundEffects: preferClean).compactMap(\.hash),
                           hashes("normal") + hashes("clean", count: 7) + hashes("wav", count: 7))
        }
    }

    func testUserProvidedNoEffectsDirectoryNamesRespectBothPreferences() throws {
        let names = [
            "SE無し", "MP3無音效", "wav無音效", "se無し", "mp3_NoSE", "wav_NoSE", "无SE", "SEなし",
            "03_SE無し", "mp3_無SE", "wav_無SE", "02_本編SEなし", "3。无音效Ver", "04_MP3_NOSE",
            "02_WAV_NOSE", "02SE無し", "无se", "mp3_SEなし", "wav_SEなし"
        ]
        for name in names {
            let format = name.lowercased().contains("mp3") ? "mp3" : "wav"
            let nodes = try versionFixture([
                audioFolder("SE有り", format: format, prefix: "normal"),
                audioFolder(name, format: format, prefix: "clean")
            ])
            assertVersionSelection(nodes, order: [format], preferClean: false, path: [0, 0], prefix: "normal")
            assertVersionSelection(nodes, order: [format], preferClean: true, path: [0, 1], prefix: "clean")
        }
    }

    func testUserProvidedMainAndEffectsDirectoryNamesRemainDefaultVersions() throws {
        let names = [
            "SE有り", "本編", "SEあり", "02_mp3", "01_wav", "01_本編SEありMP3",
            "1.本篇WAV版（高音质）", "03_MP3_SE", "01_WAV_SE", "本編MP3", "本編WAV", "[本編mp3]",
            "★本編", "音声", "02_本編"
        ]
        for name in names {
            let format = name.lowercased().contains("mp3") ? "mp3" : "wav"
            let nodes = try versionFixture([
                audioFolder(name, format: format, prefix: "normal"),
                audioFolder("NoSE", format: format, prefix: "clean")
            ])
            assertVersionSelection(nodes, order: [format], preferClean: false, path: [0, 0], prefix: "normal")
            assertVersionSelection(nodes, order: [format], preferClean: true, path: [0, 1], prefix: "clean")
        }
    }

    func testUserProvidedNoiseLabelsPreferUneditedWithoutBecomingNoSE() throws {
        let pairs = [
            ("MP3 (Reduced Noise Ver.)", "MP3 (Unedited Ver.)", "mp3"),
            ("WAV (Reduced Noise Ver.)", "WAV (Unedited Ver.)", "wav"),
            ("mp3 (Noise Red. Ver.)", "mp3 (Unedited Ver.)", "mp3"),
            ("wav (Noise Red. Ver.)", "wav (Unedited Ver.)", "wav")
        ]
        for (reduced, unedited, format) in pairs {
            let nodes = try versionFixture([
                audioFolder(reduced, format: format, prefix: "reduced"),
                audioFolder(unedited, format: format, prefix: "unedited")
            ])
            for preferClean in [false, true] {
                assertVersionSelection(nodes, order: [format], preferClean: preferClean,
                                       path: [0, 1], prefix: "unedited")
            }
            let effectsVariants = try versionFixture([
                audioFolder(reduced, format: format, prefix: "reduced"),
                audioFolder("SE無し", format: format, prefix: "clean")
            ])
            assertVersionSelection(effectsVariants, order: [format], preferClean: false, path: [0, 0], prefix: "reduced")
            assertVersionSelection(effectsVariants, order: [format], preferClean: true, path: [0, 1], prefix: "clean")
        }
    }

    func testBackgroundVoiceRemovalIsIndependentAndFallsBackWhenItIsTheOnlyVersion() throws {
        let noBGV = audioFolder("[本編wav：BGVなし]", format: "wav", prefix: "no-bgv")
        let versions = try versionFixture([
            noBGV, audioFolder("本編WAV", format: "wav", prefix: "original")
        ])
        for preferClean in [false, true] {
            assertVersionSelection(versions, order: ["wav"], preferClean: preferClean, path: [0, 1], prefix: "original")
            assertVersionSelection(try versionFixture([noBGV]), order: ["wav"], preferClean: preferClean,
                                   path: [0, 0], prefix: "no-bgv")
        }
        let effectsVariants = try versionFixture([
            noBGV, audioFolder("WAV SE無し", format: "wav", prefix: "clean")
        ])
        assertVersionSelection(effectsVariants, order: ["wav"], preferClean: false, path: [0, 0], prefix: "no-bgv")
        assertVersionSelection(effectsVariants, order: ["wav"], preferClean: true, path: [0, 1], prefix: "clean")
    }

    func testMixedUserLabelsKeepEffectsBeforeFormatAndOriginalPreference() throws {
        let nodes = try versionFixture([folder("02_本編", children: [
            folder("01_WAV_SE", children: [
                audioFolder("WAV (Reduced Noise Ver.)", format: "wav", prefix: "normal-wav-reduced"),
                audioFolder("WAV (Unedited Ver.)", format: "wav", prefix: "normal-wav")
            ]),
            audioFolder("01_本編SEありMP3 (Reduced Noise Ver.)", format: "mp3", prefix: "normal-mp3"),
            folder("02_本編SEなし", children: [
                audioFolder("[本編wav：BGVなし]", format: "wav", prefix: "clean-wav-no-bgv"),
                audioFolder("本編WAV", format: "wav", prefix: "clean-wav"),
                audioFolder("mp3 (Unedited Ver.)", format: "mp3", prefix: "clean-mp3")
            ])
        ])])
        assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 0, 0, 1], prefix: "normal-wav")
        assertVersionSelection(nodes, order: ["mp3"], preferClean: false, path: [0, 0, 1], prefix: "normal-mp3")
        assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 0, 2, 1], prefix: "clean-wav")
        assertVersionSelection(nodes, order: ["mp3"], preferClean: true, path: [0, 0, 2, 2], prefix: "clean-mp3")
    }

    func testVersionMetadataDoesNotEraseChapterNumbersOrDistinctContent() throws {
        let names = ["01_本編 前篇MP3", "02_本編 後篇WAV", "Disc 1 SE有り", "Disc 2 SE無し", "Bonus WAV (Reduced Noise Ver.)"]
        let nodes = try versionFixture(names.enumerated().map { index, name in
            audioFolder(name, format: "wav", prefix: "part-\(index)")
        })
        for preferClean in [false, true] {
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                       preferNoSoundEffects: preferClean), [0])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                 preferNoSoundEffects: preferClean).compactMap(\.hash),
                           names.indices.flatMap { hashes("part-\($0)") })
        }
        let additional = try versionFixture([
            audioFolder("WAV (Reduced Noise Ver.)", format: "wav", prefix: "reduced", count: 7),
            audioFolder("WAV (Unedited Ver.)", format: "wav", prefix: "original")
        ])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: additional, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: false), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: additional, formatOrder: ["wav"],
                                                             preferNoSoundEffects: false).compactMap(\.hash),
                       hashes("reduced", count: 7) + hashes("original"))
    }

    func testVersionMetadataComposesCaseWidthOrdinalsAndWrappers() throws {
        let ordinaryNames = ["WaV SE有り", "SEあり wAv", "（Unedited Ver.） ＷＡＶ"]
        for ordinal in ["01_", "02", "1.", "3。", "０１＿", "01 - "] {
            for name in ordinaryNames {
                for wrapper in ["%@", "[%@]", "★（%@）"] {
                    let label = String(format: wrapper, ordinal + name)
                    let nodes = try versionFixture([
                        audioFolder(label, format: "wav", prefix: "normal"),
                        audioFolder("【０２＿ＷＡＶ＿ＮｏＳＥ】", format: "wav", prefix: "clean")
                    ])
                    assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 0], prefix: "normal")
                    assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 1], prefix: "clean")
                }
            }
        }
    }

    func testConflictingAndUnknownVersionLabelsDoNotHideDirectories() throws {
        for uncertain in ["WAV SEあり SEなし", "WAV (Reduced Noise Unedited)", "WAV BGVあり BGVなし", "WAV 未知版本"] {
            let nodes = try versionFixture([
                audioFolder(uncertain, format: "wav", prefix: "uncertain"),
                audioFolder("MP3", format: "mp3", prefix: "original")
            ])
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                       preferNoSoundEffects: false), [0])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                 preferNoSoundEffects: false).compactMap(\.hash),
                           hashes("uncertain") + hashes("original"))
        }
    }

    func testEffectiveProfilesDistinguishSameFormatFoldersByInheritedVersion() throws {
        let effects = try versionFixture([
            folder("MP3", children: [audioFolder("SE無し", format: "mp3", prefix: "clean")]),
            folder("本編MP3", children: [audioFolder("SE有り", format: "mp3", prefix: "normal")])
        ])
        assertVersionSelection(effects, order: ["mp3"], preferClean: false, path: [0, 1, 0], prefix: "normal")
        assertVersionSelection(effects, order: ["mp3"], preferClean: true, path: [0, 0, 0], prefix: "clean")
        for (altered, original) in [("De-noised", "Raw Audio"), ("BGVなし", "BGVあり"),
                                    ("BGMなし", "BGMあり"), ("環境音なし", "環境音あり")] {
            let nodes = try versionFixture([
                folder("WAV", children: [audioFolder(altered, format: "wav", prefix: "altered")]),
                folder("本編WAV", children: [audioFolder(original, format: "wav", prefix: "original")])
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 1, 0], prefix: "original")
        }
    }

    func testCompleteProfilePrefersEffectsAcrossAllDiscsOverOneBetterDisc() throws {
        let nodes = try versionFixture([
            folder("WAV", children: [
                folder("Disc 1", children: [audioFolder("SEあり", format: "wav", prefix: "wav-disc1")]),
                folder("Disc 2", children: [audioFolder("SEなし", format: "wav", prefix: "wav-disc2")])
            ]),
            folder("MP3", children: [
                folder("Disc 1", children: [audioFolder("SEあり", format: "mp3", prefix: "mp3-disc1")]),
                folder("Disc 2", children: [audioFolder("SEあり", format: "mp3", prefix: "mp3-disc2")])
            ])
        ])
        for preferClean in [false, true] {
            let selectedFormat = preferClean ? "wav" : "mp3"
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav", "mp3"],
                                                                       preferNoSoundEffects: preferClean), [0, preferClean ? 0 : 1])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav", "mp3"],
                                                                 preferNoSoundEffects: preferClean).compactMap(\.hash),
                           hashes(selectedFormat + "-disc1") + hashes(selectedFormat + "-disc2"))
        }
    }

    func testChildSelectionUsesInheritedMetadataAndMoreSpecificLabels() throws {
        let nodes = try versionFixture([folder("SE無し", children: [
            audioFolder("MP3", format: "mp3", prefix: "inherited-clean"),
            audioFolder("WAV SE有り", format: "wav", prefix: "explicit-normal")
        ])])
        assertVersionSelection(nodes, order: ["mp3"], preferClean: false, path: [0, 0, 1], prefix: "explicit-normal")
        assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 0, 0], prefix: "inherited-clean")
    }

    func testExplicitEffectsAndVoiceAliasesRemainIndependentOfOtherProcessing() throws {
        let cleanNames = ["SE抜き", "SE抜", "SEカット", "SEオミット", "SFX無し", "Without SE", "wo_SE", "w/o_SE",
                          "Non-SE", "SE-", "去音效", "剔除音效", "消音效", "Voice Only", "Voice_Only", "VoiceOnly",
                          "VocalOnly", "ボイスのみ", "声のみ", "純声", "纯人声", "纯语音", "人声纯享"]
        let ordinaryNames = ["SE入り", "SE入", "SE付き", "SEつき", "With SE", "With_SE", "w_SE", "SE+", "含音效", "带音效", "原版音效"]
        for name in cleanNames {
            let nodes = try versionFixture([
                audioFolder(name, format: "wav", prefix: "clean"),
                audioFolder("With SFX", format: "wav", prefix: "normal")
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 1], prefix: "normal")
            assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 0], prefix: "clean")
        }
        for name in ordinaryNames {
            let nodes = try versionFixture([
                audioFolder(name, format: "wav", prefix: "normal"),
                audioFolder("Voice Only", format: "wav", prefix: "clean")
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 0], prefix: "normal")
            assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 1], prefix: "clean")
        }
    }

    func testSharedRemovalScopeAndBackgroundComponentsStaySeparate() throws {
        for combined in ["SE・BGMカット", "BGM_SE_Cut"] {
            let noEffects = try versionFixture([
                audioFolder(combined, format: "wav", prefix: "both-removed"),
                audioFolder("SEあり BGMあり", format: "wav", prefix: "normal")
            ])
            assertVersionSelection(noEffects, order: ["wav"], preferClean: true, path: [0, 0], prefix: "both-removed")
            let keepMusic = try versionFixture([
                audioFolder(combined, format: "wav", prefix: "both-removed"),
                audioFolder("SEなし BGMあり", format: "wav", prefix: "music-kept")
            ])
            assertVersionSelection(keepMusic, order: ["wav"], preferClean: true, path: [0, 1], prefix: "music-kept")
        }
        for background in ["BGM", "BGV", "環境音"] {
            for effects in ["SEあり", "SE"] {
                let nodes = try versionFixture([
                    audioFolder(effects + " " + background + "なし", format: "wav", prefix: "background-removed"),
                    audioFolder("SEなし", format: "wav", prefix: "clean")
                ])
                assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 0], prefix: "background-removed")
                assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 1], prefix: "clean")
            }
        }
        let allComponents = try versionFixture([
            audioFolder("SEあり BGMなし", format: "wav", prefix: "no-bgm"),
            audioFolder("SEあり BGVなし", format: "wav", prefix: "no-bgv"),
            audioFolder("SEあり 環境音なし", format: "wav", prefix: "no-ambience"),
            audioFolder("SEあり", format: "wav", prefix: "original")
        ])
        assertVersionSelection(allComponents, order: ["wav"], preferClean: false, path: [0, 3], prefix: "original")
    }

    func testNoiseAndQualityAliasesDoNotImplyPureVoiceOrOverrideActualFormat() throws {
        for noise in ["Noise Cut", "ノイズ除去", "NR", "De-noised", "去底噪"] {
            let nodes = try versionFixture([
                audioFolder(noise, format: "wav", prefix: "reduced"),
                audioFolder("生音", format: "wav", prefix: "original")
            ])
            for preferClean in [false, true] {
                assertVersionSelection(nodes, order: ["wav"], preferClean: preferClean, path: [0, 1], prefix: "original")
            }
        }
        for quality in ["Hi-Res", "High-Resolution", "ハイレゾ", "24bit", "48k24b", "320k", "320kbps", "VBR",
                        "Portable", "携帯向け", "スマホ用", "高解析", "便携"] {
            let nodes = try versionFixture([
                audioFolder("WAV " + quality, format: "mp3", prefix: "actual-mp3"),
                audioFolder("MP3", format: "wav", prefix: "actual-wav")
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 1], prefix: "actual-wav")
        }
    }

    func testUserCombinedLabelsAndNestedRawAudioUseEffectiveProfiles() throws {
        let pairs = [
            ("01_FLAC(24bit_96kHz)_効果音あり", "02_FLAC(24bit_96kHz)_ボイスのみ", "flac", "flac"),
            ("WAV_48k24b_With_SFX", "WAV_48k24b_Voice_Only", "wav", "wav"),
            ("【便携MP3】全音效演出版", "【高解析WAV】纯人声版", "mp3", "wav")
        ]
        for (normal, clean, normalFormat, cleanFormat) in pairs {
            let nodes = try versionFixture([
                audioFolder(normal, format: normalFormat, prefix: "normal"),
                audioFolder(clean, format: cleanFormat, prefix: "clean")
            ])
            assertVersionSelection(nodes, order: [cleanFormat], preferClean: false, path: [0, 0], prefix: "normal")
            assertVersionSelection(nodes, order: [normalFormat], preferClean: true, path: [0, 1], prefix: "clean")
        }
        let nested = try versionFixture(["Raw_Audio", "De-noised"].enumerated().map { index, title in
            folder(title, children: [
                audioFolder("WAV_SE", format: "wav", prefix: "normal-\(index)"),
                audioFolder("WAV_NoSE", format: "wav", prefix: "clean-\(index)")
            ])
        })
        assertVersionSelection(nested, order: ["wav"], preferClean: false, path: [0, 0, 0], prefix: "normal-0")
        assertVersionSelection(nested, order: ["wav"], preferClean: true, path: [0, 0, 1], prefix: "clean-0")
    }

    func testWeakLabelsDevicesAndContentRestrictionsRemainIndependent() throws {
        let groups = [
            ["01_WAV_通常演出(声+SE+BGM)", "02_WAV_睡眠特化(SE・BGMカット)", "03_WAV_心音のみ"],
            ["[WAV] 生音版 (No EQ)", "[WAV] ノイズ除去版 (De-noised)"],
            ["KU100_WAV_効果音つき", "3Dio_MP3_ボイスのみ"],
            ["WAV Dry", "WAV DryMix", "WAV 安眠", "WAV 睡眠", "WAV 水音なし", "01_FLAC_去底噪纯享"],
            ["Track_A_WAV_SE", "Disc_A_WAV_SE", "Disc_B_WAV_NoSE"],
            ["WAV ★ SE", "WAV SE"]
        ]
        for names in groups {
            let nodes = try versionFixture(names.enumerated().map { index, name in
                audioFolder(name, format: "wav", prefix: "content-\(index)")
            })
            for preferClean in [false, true] {
                XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                           preferNoSoundEffects: preferClean), [0])
                XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                     preferNoSoundEffects: preferClean).compactMap(\.hash),
                               names.indices.flatMap { hashes("content-\($0)") })
            }
        }
    }

    func testParenthesizedAndLetterOrdinalsOnlyApplyToKnownVersionMetadata() throws {
        for prefix in ["(01)", "[01]", "【01】", "01-", "A_", "B_", "C_", "D_", "E_", "Z_", "Ｚ＿", "●01_", "◆01_", "!01_"] {
            let nodes = try versionFixture([
                audioFolder(prefix + "WAV_SE", format: "wav", prefix: "normal"),
                audioFolder("WAV_NoSE", format: "wav", prefix: "clean")
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 0], prefix: "normal")
            assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 1], prefix: "clean")
        }
    }

    func testCompactASCIIFormatAndEffectsLabelsAreCaseIndependent() throws {
        let groups = [
            (["MP3NoSE", "NoSEWAV", "WAVNoSFX", "WithoutSFXMP3", "WAVSEcut", "SFXoffWAV"], true),
            (["WAVSE", "WAVWithSFX", "WithSFXWAV", "SEWAV", "MP3SEon", "MP3SFX", "ＷＡＶＷｉｔｈＳＦＸ"], false)
        ]
        for (names, isClean) in groups {
            for name in names {
                for label in [name, name.lowercased(), name.uppercased()] {
                    let format = label.lowercased().contains("mp3") ? "mp3" : "wav"
                    let nodes = try versionFixture([
                        audioFolder(label, format: format, prefix: "compact"),
                        audioFolder(isClean ? "SEあり" : "SEなし", format: format, prefix: "opposite")
                    ])
                    for preferClean in [false, true] {
                        let selectsCompact = preferClean == isClean
                        assertVersionSelection(nodes, order: [format], preferClean: preferClean,
                                               path: [0, selectsCompact ? 0 : 1], prefix: selectsCompact ? "compact" : "opposite")
                    }
                }
            }
        }
    }

    func testCompactLabelBoundariesAndLetterOrdinalsKeepUnknownContent() throws {
        for independent in ["WAVNoise", "WAVNoiseRed", "NoiseRedWAV", "WAVSession", "WAVSeaside", "MP3NoSEBonus",
                            "Disc1_WAVSE", "Track_E_MP3NoSE", "Z_Bonus_WAVNoSE"] {
            let nodes = try versionFixture([
                audioFolder(independent, format: "wav", prefix: "independent"),
                audioFolder("MP3", format: "mp3", prefix: "normal")
            ])
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                       preferNoSoundEffects: true), [0])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                 preferNoSoundEffects: true).compactMap(\.hash),
                           hashes("independent") + hashes("normal"))
        }
        let chapters = try versionFixture([
            audioFolder("E_Chapter SE", format: "wav", prefix: "chapter-e"),
            audioFolder("Z_Chapter NoSE", format: "wav", prefix: "chapter-z")
        ])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: chapters, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: true), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: chapters, formatOrder: ["wav"],
                                                             preferNoSoundEffects: true).compactMap(\.hash),
                       hashes("chapter-e") + hashes("chapter-z"))
    }

    func testTiedCompleteProfilesRemainAmbiguous() throws {
        let nodes = try versionFixture(["WAV", "本編WAV"].enumerated().map { version, title in
            folder(title, children: (0..<2).map { disc in
                folder("Disc \(disc + 1)", children: [
                    audioFolder(version == disc ? "SEあり" : "SEなし", format: "wav", prefix: "v\(version)-d\(disc)")
                ])
            })
        })
        for preferClean in [false, true] {
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                       preferNoSoundEffects: preferClean), [0])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                 preferNoSoundEffects: preferClean).compactMap(\.hash),
                           hashes("v0-d0") + hashes("v0-d1") + hashes("v1-d0") + hashes("v1-d1"))
        }
    }

    func testEqualProfileCountsDoNotReplaceDifferentPerDiscCoverage() throws {
        let nodes = try versionFixture([
            folder("WAV", children: [
                folder("Disc 1", children: [
                    ["type": "audio", "title": "01.wav", "hash": "1/a-disc1"],
                    audioFolder("WAV", format: "wav", prefix: "a-disc1-copy", count: 1)
                ]),
                audioFolder("Disc 2", format: "wav", prefix: "a-disc2", count: 1)
            ]),
            folder("MP3", children: [
                audioFolder("Disc 1", format: "wav", prefix: "b-disc1", count: 1),
                folder("Disc 2", children: [
                    ["type": "audio", "title": "01.mp3", "hash": "1/b-disc2"],
                    audioFolder("MP3", format: "mp3", prefix: "b-disc2-copy", count: 1)
                ])
            ])
        ])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: false), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                             preferNoSoundEffects: false).compactMap(\.hash),
                       ["1/a-disc1", "1/a-disc1-copy-1", "1/a-disc2-1", "1/b-disc1-1", "1/b-disc2", "1/b-disc2-copy-1"])
    }

    func testExplicitPresentationVariantsDoNotInferNoSEFromSleep() throws {
        let versions = try versionFixture([
            audioFolder("01_通常版(SE・BGM付き)", format: "wav", prefix: "normal"),
            audioFolder("02_安眠特化(SE・BGMカット)", format: "wav", prefix: "sleep")
        ])
        assertVersionSelection(versions, order: ["wav"], preferClean: false, path: [0, 0], prefix: "normal")
        assertVersionSelection(versions, order: ["wav"], preferClean: true, path: [0, 1], prefix: "sleep")
        for sleep in ["睡眠 SEあり", "安眠 BGMなし"] {
            let nodes = try versionFixture([
                audioFolder(sleep, format: "wav", prefix: "sleep-with-effects"),
                audioFolder("通常 SEあり BGMあり", format: "wav", prefix: "normal")
            ])
            for preferClean in [false, true] {
                assertVersionSelection(nodes, order: ["wav"], preferClean: preferClean, path: [0, 1], prefix: "normal")
            }
        }
        for original in ["Full Mix", "フル演出", "通常演出"] {
            let nodes = try versionFixture([
                audioFolder(original, format: "wav", prefix: "normal"),
                audioFolder("Voice Only", format: "wav", prefix: "clean")
            ])
            assertVersionSelection(nodes, order: ["wav"], preferClean: false, path: [0, 0], prefix: "normal")
            assertVersionSelection(nodes, order: ["wav"], preferClean: true, path: [0, 1], prefix: "clean")
        }
    }

    func testAmbienceRequiresExplicitRemovalOrPresenceAndQualityUsesActualAudio() throws {
        for ambience in ["No_Ambience", "No_Ambient"] {
            let nodes = try versionFixture([
                audioFolder(ambience, format: "wav", prefix: "removed"),
                audioFolder("With Ambience", format: "wav", prefix: "original")
            ])
            for preferClean in [false, true] {
                assertVersionSelection(nodes, order: ["wav"], preferClean: preferClean, path: [0, 1], prefix: "original")
            }
        }
        let independent = try versionFixture(["Ambient", "Ambient WAV", "Ambience Only", "環境音のみ"].enumerated().map { index, title in
            audioFolder(title, format: "wav", prefix: "recording-\(index)")
        })
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: independent, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: false), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: independent, formatOrder: ["wav"],
                                                             preferNoSoundEffects: false).count, 24)
        for quality in ["HiRes", "高音質"] {
            let nodes = try versionFixture([
                audioFolder(quality, format: "flac", prefix: "flac"),
                audioFolder("MP3", format: "mp3", prefix: "mp3")
            ])
            assertVersionSelection(nodes, order: ["flac"], preferClean: false, path: [0, 0], prefix: "flac")
            assertVersionSelection(nodes, order: ["mp3"], preferClean: false, path: [0, 1], prefix: "mp3")
        }
    }

    func testCombShapedVersionTreeHasLinearSubtreeAnalysisCount() throws {
        for depth in [4, 8, 12] {
            var branch = audioFolder("MP3", format: "mp3", prefix: "deep")
            for level in 0..<depth {
                branch = folder("MP3", children: [branch, audioFolder("WAV", format: "wav", prefix: "side-\(level)")])
            }
            let nodes = try versionFixture([branch])
            let analysis = TrackSelectionPolicy.analyzeAudioPaths(in: nodes, formatOrder: ["mp3"], preferNoSoundEffects: false)
            let deepest = Array(repeating: 0, count: depth + 2)
            XCTAssertEqual(analysis.paths, (0..<6).map { deepest + [$0] })
            XCTAssertLessThanOrEqual(analysis.subtreeAnalyses, 6 * (2 * depth + 2),
                                     "节点线性增加时不得重复展开同一子树；不使用墙钟阈值")
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["mp3"],
                                                                       preferNoSoundEffects: false), deepest)
        }
    }

    func testMixedVersionAmbiguityNeverDiscardsDuplicateFormats() throws {
        let nodes = try versionFixture([
            audioFolder("MP3", format: "mp3", prefix: "first"),
            audioFolder("MP3版", format: "mp3", prefix: "second"),
            audioFolder("WAV", format: "wav", prefix: "wav"),
            audioFolder("NoSE", format: "wav", prefix: "clean")
        ])
        for preferClean in [false, true] {
            XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                       preferNoSoundEffects: preferClean), [0])
            XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                                 preferNoSoundEffects: preferClean).compactMap(\.hash),
                           hashes("first") + hashes("second") + hashes("wav") + hashes("clean"))
        }
    }

    func testNestedDuplicateVersionsPreventOuterFormatCollapse() throws {
        let nodes = try versionFixture([
            folder("MP3", children: [
                audioFolder("NoSE", format: "mp3", prefix: "first"),
                audioFolder("SEなし", format: "mp3", prefix: "second")
            ]),
            folder("WAV", children: [audioFolder("NoSE", format: "wav", prefix: "wav")])
        ])
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: ["wav"],
                                                                   preferNoSoundEffects: true), [0])
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: ["wav"],
                                                             preferNoSoundEffects: true).compactMap(\.hash),
                       hashes("first") + hashes("second") + hashes("wav"))
    }

    func testDirectoryRefreshFollowsReorderedAndInsertedSiblings() throws {
        let old = try decodeTree("""
        [{"type":"folder","title":"A"},{"type":"folder","title":"B"}]
        """)
        let reordered = [old[1], old[0]]
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([1], from: old, in: reordered), [0])
        let inserted = try decodeTree("""
        [{"type":"folder","title":"X"},{"type":"folder","title":"A"},{"type":"folder","title":"B"}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([1], from: old, in: inserted), [2])
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([], from: old, in: inserted), [])
    }

    func testDirectoryRefreshRejectsDeletedDirectoryEvenWhenItsOldIndexIsValid() throws {
        let old = try decodeTree("""
        [{"type":"folder","title":"A"},{"type":"folder","title":"B"}]
        """)
        let replacement = try decodeTree("""
        [{"type":"folder","title":"A"},{"type":"folder","title":"C"}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([1], from: old, in: replacement), [])
        let fileWithSameName = try decodeTree("""
        [{"type":"audio","title":"B"}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([1], from: old, in: fileWithSameName), [])
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([-1], from: old, in: replacement), [])
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([2], from: old, in: replacement), [])
    }

    func testDirectoryRefreshRejectsAmbiguousTitlesAndPrefersAvailableHash() throws {
        let unnamedIdentity = try decodeTree("""
        [{"type":"folder","title":"Disc"}]
        """)
        let duplicateTitles = try decodeTree("""
        [{"type":"folder","title":"Disc","hash":"1/a"},
         {"type":"folder","title":"Disc","hash":"1/b"}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0], from: unnamedIdentity, in: duplicateTitles), [])
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0], from: duplicateTitles,
                                                     in: [duplicateTitles[1], duplicateTitles[0]]), [1])
        let renamed = try decodeTree("""
        [{"type":"folder","title":"Renamed","hash":"1/a"}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0], from: duplicateTitles, in: renamed), [0])
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0], from: duplicateTitles, in: [duplicateTitles[1]]), [],
                       "有 hash 时不得改按同名目录匹配另一个身份")
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0], from: duplicateTitles,
                                                     in: [duplicateTitles[0], duplicateTitles[0]]), [])
    }

    func testDirectoryRefreshRebasesEachAncestorAndRejectsMissingOrAmbiguousChild() throws {
        let old = try decodeTree("""
        [{"type":"folder","title":"Disc","children":[
          {"type":"folder","title":"SE"},{"type":"folder","title":"NoSE"}
        ]},{"type":"folder","title":"Bonus"}]
        """)
        let reordered = try decodeTree("""
        [{"type":"folder","title":"Bonus","children":[{"type":"folder","title":"NoSE"}]},
         {"type":"folder","title":"Disc","children":[
           {"type":"folder","title":"NoSE"},{"type":"folder","title":"SE"}
         ]}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0, 1], from: old, in: reordered), [1, 0])
        let missingChild = try decodeTree("""
        [{"type":"folder","title":"Disc","children":[{"type":"folder","title":"SE"}]},
         {"type":"folder","title":"Bonus","children":[{"type":"folder","title":"NoSE"}]}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0, 1], from: old, in: missingChild), [],
                       "同名子目录不能跨父目录接续")
        let ambiguousChild = try decodeTree("""
        [{"type":"folder","title":"Disc","children":[
          {"type":"folder","title":"NoSE"},{"type":"folder","title":"NoSE"}
        ]}]
        """)
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0, 1], from: old, in: ambiguousChild), [])
    }

    private func decodeTree(_ json: String) throws -> [TrackNode] {
        try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8))
    }

    private func externalAudio(_ title: String, directory: String = "work") throws -> TrackNode {
        let path = "\(directory)/\(title)"
        return try TrackNode(type: .audio, title: title, hash: path,
                             sourceTrackMount: SourceTrackMount(rawTrackKey: path))
    }

    private func folder(_ title: String, children: [[String: Any]]) -> [String: Any] {
        ["type": "folder", "title": title, "children": children]
    }

    private func audioFolder(_ title: String, format: String, prefix: String, count: Int = 6) -> [String: Any] {
        folder(title, children: (1...count).map {
            ["type": "audio", "title": String(format: "%02d.%@", $0, format), "hash": "1/\(prefix)-\($0)"]
        })
    }

    private func hashes(_ prefix: String, count: Int = 6) -> [String] {
        (1...count).map { "1/\(prefix)-\($0)" }
    }

    private func versionFixture(_ children: [[String: Any]]) throws -> [TrackNode] {
        let data = try JSONSerialization.data(withJSONObject: [folder("这是截图中的作品长名称", children: children)])
        return try JSONDecoder().decode([TrackNode].self, from: data)
    }

    private func assertVersionSelection(_ nodes: [TrackNode], order: [String], preferClean: Bool,
                                        path: [Int], prefix: String, file: StaticString = #filePath, line: UInt = #line) {
        func directoryTitles(_ tree: [TrackNode]) -> [String] {
            tree.filter(\.isFolder).flatMap { [$0.title] + directoryTitles($0.children ?? []) }
        }
        let context = "目录：\(directoryTitles(nodes).joined(separator: " | "))；格式：\(order.joined(separator: ","))；纯声优先：\(preferClean)"
        XCTAssertEqual(TrackSelectionPolicy.preferredDirectoryPath(in: nodes, formatOrder: order,
                                                                   preferNoSoundEffects: preferClean), path, context, file: file, line: line)
        XCTAssertEqual(TrackSelectionPolicy.selectedAudioPaths(in: nodes, formatOrder: order,
                                                               preferNoSoundEffects: preferClean),
                       (0..<6).map { path + [$0] }, context, file: file, line: line)
        XCTAssertEqual(TrackSelectionPolicy.selectAudioNodes(from: nodes, formatOrder: order,
                                                             preferNoSoundEffects: preferClean).compactMap(\.hash),
                       hashes(prefix), context, file: file, line: line)
    }
}

/// 在同 hash 音频旁提供不同字幕，以验证字幕定位不会跨目录。
private final class FolderQueueURLProtocol: URLProtocol {
    static let workJSON = #"{"id":1,"title":"Folder queue test"}"#
    static let preferencesWorkJSON = #"{"id":2,"title":"Audio preferences test"}"#
    private static let preferencesTreeJSON = """
    [
      {"type":"folder","title":"Disc 1","children":[
        {"type":"folder","title":"MP3","children":[
          {"type":"folder","title":"SE","children":[{"type":"audio","title":"01.mp3","hash":"2/d1-mp3-se"}]},
          {"type":"folder","title":"NoSE","children":[{"type":"audio","title":"01.mp3","hash":"2/d1-mp3-clean"}]}
        ]},
        {"type":"folder","title":"WAV","children":[
          {"type":"folder","title":"SE","children":[{"type":"audio","title":"01.wav","hash":"2/d1-wav-se"}]},
          {"type":"folder","title":"NoSE","children":[{"type":"audio","title":"01.wav","hash":"2/d1-wav-clean"}]}
        ]}
      ]},
      {"type":"folder","title":"Disc 2","children":[
        {"type":"folder","title":"MP3","children":[
          {"type":"folder","title":"SE","children":[{"type":"audio","title":"01.mp3","hash":"2/d2-mp3-se"}]},
          {"type":"folder","title":"NoSE","children":[{"type":"audio","title":"01.mp3","hash":"2/d2-mp3-clean"}]}
        ]},
        {"type":"folder","title":"WAV","children":[
          {"type":"folder","title":"SE","children":[{"type":"audio","title":"01.wav","hash":"2/d2-wav-se"}]},
          {"type":"folder","title":"NoSE","children":[{"type":"audio","title":"01.wav","hash":"2/d2-wav-clean"}]}
        ]}
      ]}
    ]
    """
    private static let treeJSON = """
    [
      {"type":"folder","title":"Disc","children":[
        {"type":"audio","title":"01.mp3","hash":"1/shared"},
        {"type":"text","title":"01.vtt","mediaStreamUrl":"https://folder-queue.test/first.vtt"}
      ]},
      {"type":"folder","title":"Disc","children":[
        {"type":"audio","title":"01.mp3","hash":"1/shared"},
        {"type":"audio","title":"01.flac","hash":"1/second-flac"},
        {"type":"audio","title":"03.mp3","hash":"1/second-only"},
        {"type":"text","title":"01.vtt","mediaStreamUrl":"https://folder-queue.test/second.vtt"},
        {"type":"audio","title":"Broken.mp3","hash":"invalid"}
      ]}
    ]
    """

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body: String
        switch url.path {
        case "/api/work/1": body = Self.workJSON
        case "/api/tracks/1": body = Self.treeJSON
        case "/api/work/2": body = Self.preferencesWorkJSON
        case "/api/tracks/2": body = Self.preferencesTreeJSON
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { }
}
