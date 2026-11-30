import XCTest
@testable import Neiro

/// 事件值的构造、payload、跨 actor 传递与相等性测试。
/// Sendable 合规由编译器检查；运行时验证传递后业务字段不变。
final class PlaybackPersistenceEventTests: XCTestCase {

    private actor EventRelay {
        func relay(_ event: PlaybackPersistenceEvent) -> PlaybackPersistenceEvent { event }
    }

    /// historyDelta 跨 actor 传递后完整保留 payload。
    func testHistoryDeltaSendableAcrossActor() async {
        let relay = EventRelay()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "音轨A",
                                     workTitle: "作品A", circleName: "社团X",
                                     sourceID: "RJ01234567", queueIndex: 2,
                                     queueCount: 5, completed: false)
        let event = PlaybackPersistenceEvent.historyDelta(
            workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track,
            revision: 5, at: Date(timeIntervalSince1970: 100)
        )
        let returned = await relay.relay(event)
        guard case let .historyDelta(workID, deltaSeconds, deltaPlays, t, revision, at) = returned else {
            return XCTFail("应返回 historyDelta")
        }
        XCTAssertEqual(workID, 1)
        XCTAssertEqual(deltaSeconds, 10)
        XCTAssertEqual(deltaPlays, 1)
        XCTAssertEqual(t, track)
        XCTAssertEqual(revision, 5)
        XCTAssertEqual(at.timeIntervalSince1970, 100)
        XCTAssertEqual(t.workTitle, "作品A")
        XCTAssertEqual(t.circleName, "社团X")
        XCTAssertEqual(t.sourceID, "RJ01234567")
        XCTAssertEqual(t.queueIndex, 2)
        XCTAssertEqual(t.queueCount, 5)
        XCTAssertEqual(t.completed, false)
    }

    /// historySnapshot 跨 actor 传递后完整保留 payload。
    func testHistorySnapshotSendableAcrossActor() async {
        let relay = EventRelay()
        let snap = PlaybackHistorySnapshot(workID: 2, trackHash: "2/f1", trackTitle: "B",
                                           position: 120, duration: 300,
                                           playedAt: Date(timeIntervalSince1970: 200),
                                           workTitle: "作品B", circleName: "社团Y",
                                           sourceID: "RJ01234568", queueIndex: 1,
                                           queueCount: 3, completed: true)
        let event = PlaybackPersistenceEvent.historySnapshot(workID: 2, snapshot: snap, revision: 3, at: Date(timeIntervalSince1970: 200))
        let returned = await relay.relay(event)
        guard case let .historySnapshot(workID, snapshot, revision, at) = returned else {
            return XCTFail("应返回 historySnapshot")
        }
        XCTAssertEqual(workID, 2)
        XCTAssertEqual(snapshot, snap)
        XCTAssertEqual(revision, 3)
        XCTAssertEqual(at.timeIntervalSince1970, 200)
        XCTAssertEqual(snapshot.workTitle, "作品B")
        XCTAssertEqual(snapshot.circleName, "社团Y")
        XCTAssertEqual(snapshot.sourceID, "RJ01234568")
        XCTAssertEqual(snapshot.queueIndex, 1)
        XCTAssertEqual(snapshot.queueCount, 3)
        XCTAssertEqual(snapshot.completed, true)
    }

    /// sessionStart/Tick/Close 构造 + payload 正确。
    func testSessionEventsPayload() async {
        let relay = EventRelay()
        let track = PlaybackTrackRef(workID: 3, trackHash: "3/f1", trackTitle: "C")
        let start = PlaybackPersistenceEvent.sessionStart(workID: 3, track: track, sessionID: "s3", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: "2024-01-15", initialTrackCount: 1, revision: 1)
        let tick = PlaybackPersistenceEvent.sessionTick(sessionID: "s3", deltaSeconds: 15, revision: 2, at: Date(timeIntervalSince1970: 115))
        let close = PlaybackPersistenceEvent.sessionClose(sessionID: "s3", endedAt: Date(timeIntervalSince1970: 200), revision: 3)

        let rStart = await relay.relay(start)
        let rTick = await relay.relay(tick)
        let rClose = await relay.relay(close)

        guard case let .sessionStart(workID, t, sessionID, startedAt, statisticalDay, initialTrackCount, revision) = rStart else {
            return XCTFail("应返回 sessionStart")
        }
        XCTAssertEqual(workID, 3)
        XCTAssertEqual(t, track)
        XCTAssertEqual(sessionID, "s3")
        XCTAssertEqual(startedAt.timeIntervalSince1970, 100)
        XCTAssertEqual(statisticalDay, "2024-01-15")
        XCTAssertEqual(initialTrackCount, 1)
        XCTAssertEqual(revision, 1)

        guard case let .sessionTick(sid, deltaSeconds, revision, at) = rTick else {
            return XCTFail("应返回 sessionTick")
        }
        XCTAssertEqual(sid, "s3")
        XCTAssertEqual(deltaSeconds, 15)
        XCTAssertEqual(revision, 2)
        XCTAssertEqual(at.timeIntervalSince1970, 115)

        guard case let .sessionClose(sid, endedAt, revision) = rClose else {
            return XCTFail("应返回 sessionClose")
        }
        XCTAssertEqual(sid, "s3")
        XCTAssertEqual(endedAt.timeIntervalSince1970, 200)
        XCTAssertEqual(revision, 3)
    }

    /// clearHistory 构造 + payload 正确。
    func testClearHistoryPayload() async {
        let relay = EventRelay()
        let event = PlaybackPersistenceEvent.clearHistory(workID: 7, revision: 9, at: Date(timeIntervalSince1970: 300))
        let returned = await relay.relay(event)
        guard case let .clearHistory(workID, revision, at) = returned else {
            return XCTFail("应返回 clearHistory")
        }
        XCTAssertEqual(workID, 7)
        XCTAssertEqual(revision, 9)
        XCTAssertEqual(at.timeIntervalSince1970, 300)
    }

    /// PlaybackTrackRef 按字段值判断相等。
    func testTrackRefEquatable() {
        let a = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                 workTitle: "W", circleName: "C", sourceID: "RJ1",
                                 queueIndex: 0, queueCount: 0, completed: false)
        let b = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                 workTitle: "W", circleName: "C", sourceID: "RJ1",
                                 queueIndex: 0, queueCount: 0, completed: false)
        XCTAssertEqual(a, b)
        let c = PlaybackTrackRef(workID: 1, trackHash: "1/f2", trackTitle: "A",
                                 workTitle: "W", circleName: "C", sourceID: "RJ1",
                                 queueIndex: 0, queueCount: 0, completed: false)
        XCTAssertNotEqual(a, c)
        // 作品元数据或完成状态的差异也应判为不等。
        let d = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                 workTitle: "W2", circleName: "C", sourceID: "RJ1",
                                 queueIndex: 0, queueCount: 0, completed: false)
        XCTAssertNotEqual(a, d)
        let e = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                 workTitle: "W", circleName: "C", sourceID: "RJ1",
                                 queueIndex: 0, queueCount: 0, completed: true)
        XCTAssertNotEqual(a, e)
    }

    /// PlaybackHistorySnapshot 按字段值判断相等。
    func testHistorySnapshotEquatable() {
        let a = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                        position: 50, duration: 300,
                                        playedAt: Date(timeIntervalSince1970: 100),
                                        workTitle: "W", circleName: "C", sourceID: "RJ1",
                                        queueIndex: 0, queueCount: 0, completed: false)
        let b = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                        position: 50, duration: 300,
                                        playedAt: Date(timeIntervalSince1970: 100),
                                        workTitle: "W", circleName: "C", sourceID: "RJ1",
                                        queueIndex: 0, queueCount: 0, completed: false)
        XCTAssertEqual(a, b)
        let c = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                        position: 60, duration: 300,
                                        playedAt: Date(timeIntervalSince1970: 100),
                                        workTitle: "W", circleName: "C", sourceID: "RJ1",
                                        queueIndex: 0, queueCount: 0, completed: false)
        XCTAssertNotEqual(a, c)
    }
}
