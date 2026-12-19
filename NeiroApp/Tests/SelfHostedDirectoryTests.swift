import XCTest
@testable import Neiro

@MainActor
final class SelfHostedDirectoryTests: XCTestCase {
    func testAuthMeDecodingHandlesOptionalDirectoryCapabilities() throws {
        let withCaps = #"{"auth":true,"user":{"loggedIn":true,"name":"Holic","group":"administrator"},"capabilities":{"directories":true,"directoryLabel":"声优"}}"#
        let decodedWithCaps = try JSONDecoder().decode(AuthMeResponse.self, from: Data(withCaps.utf8))
        XCTAssertTrue(decodedWithCaps.isValid)
        XCTAssertEqual(decodedWithCaps.capabilities?.directories, true)
        XCTAssertEqual(decodedWithCaps.capabilities?.directoryLabel, "声优")

        // 普通规范 Kikoeru 服务器不返回 capabilities 字段时应平稳解码为 nil
        let legacyJSON = #"{"auth":true,"user":{"loggedIn":true,"name":"admin","group":"user"}}"#
        let decodedLegacy = try JSONDecoder().decode(AuthMeResponse.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decodedLegacy.isValid)
        XCTAssertNil(decodedLegacy.capabilities)
    }

    func testLegacyServerProfileDefaultsSupportsDirectoriesToFalse() throws {
        let oldJSON = #"{"id":"11111111-1111-1111-1111-111111111111","name":"NAS","baseURLString":"https://nas.example.com","requiresAuth":false}"#
        let profile = try JSONDecoder().decode(SelfHostedServerProfile.self, from: Data(oldJSON.utf8))
        XCTAssertFalse(profile.supportsDirectories)
        XCTAssertNil(profile.directoryLabel)
    }

    func testDirectoryEntryBuildsSelfHostedAudioTrackWithDefaultCoverURL() throws {
        let payload = """
        {
          "path": "鬼花まりす",
          "label": "声优",
          "items": [
            {
              "type": "audio",
              "name": "深夜耳かき配信.mp3",
              "path": "鬼花まりす/25/311",
              "hash": "25/311",
              "workId": 25,
              "size": 198135930,
              "duration": 8014.0,
              "formatHint": "mp3",
              "mediaStreamUrl": "/api/media/stream/25/311",
              "mediaDownloadUrl": "/api/media/download/25/311",
              "artworkUrl": "/api/cover/default",
              "circleName": "鬼花まりす",
              "voiceActors": ["鬼花まりす"],
              "modifiedAt": "2026-12-17T08:25:01Z"
            }
          ],
          "pagination": { "currentPage": 1, "pageSize": 60, "totalCount": 1 }
        }
        """
        let page = try JSONDecoder().decode(SelfHostedDirectoryResponse.self, from: Data(payload.utf8))
        XCTAssertEqual(page.items.count, 1)
        let entry = try XCTUnwrap(page.items.first)
        let baseURL = try XCTUnwrap(URL(string: "https://asmr.example.com"))
        let track = try XCTUnwrap(entry.toAudioTrack(
            baseURL: baseURL,
            mediaRoute: .selfHosted(headers: ["Authorization": "Bearer abc"]),
            directoryFolderName: "鬼花まりす"
        ))
        XCTAssertEqual(track.streamUrl, "https://asmr.example.com/api/media/stream/25/311")
        XCTAssertEqual(track.artworkUrl, "https://asmr.example.com/api/cover/default")
        XCTAssertEqual(track.voiceActors, ["鬼花まりす"])
        XCTAssertEqual(track.artist, "鬼花まりす")
    }

    func testDirectoryEntryImageAndVideoResolveAsTrackNodes() throws {
        let img = SelfHostedDirectoryEntry(
            type: .image,
            name: "封面图.jpg",
            path: "Folder/10/0",
            hash: "10/0",
            workId: 10,
            size: 2048,
            formatHint: "jpg"
        )
        let imgNode = try XCTUnwrap(img.asTrackNode())
        XCTAssertTrue(imgNode.isImageFile)
        XCTAssertEqual(imgNode.mediaStreamUrl, "/api/media/stream/10/0")

        let vid = SelfHostedDirectoryEntry(
            type: .video,
            name: "Part1.mp4",
            path: "Folder/10/1",
            hash: "10/1",
            workId: 10,
            size: 4096,
            duration: 300,
            formatHint: "mp4",
            mediaStreamUrl: "/api/media/stream/10/1"
        )
        let vidNode = try XCTUnwrap(vid.asTrackNode())
        XCTAssertTrue(vidNode.isNativelyPlayableVideoFile)
        XCTAssertEqual(vidNode.mediaStreamUrl, "/api/media/stream/10/1")
    }
}
