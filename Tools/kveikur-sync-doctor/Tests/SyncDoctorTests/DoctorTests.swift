import KveikurCore
import XCTest
@testable import SyncDoctor

final class DoctorTests: XCTestCase {
    var root: URL!
    var sync: URL { root.appendingPathComponent("sync") }
    var queue: URL { sync.appendingPathComponent("queue") }
    var state: URL { sync.appendingPathComponent("state") }
    var localA: URL { root.appendingPathComponent("localA") }
    var localB: URL { root.appendingPathComponent("localB") }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("sync-doctor-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    /// Two devices through the real stores: A (Mac) and B (iPhone), each with a local copy and the shared folder.
    func buildTwoDevices() throws -> (a: UserStateStore, b: UserStateStore) {
        let a = UserStateStore(folder: localA, deviceID: "AAAA-1111", sharedFolder: state)
        let b = UserStateStore(folder: localB, deviceID: "BBBB-2222", sharedFolder: state)
        a.refresh(); b.refresh()
        try a.setLiked(true, trackID: "artist||one", updatedAt: now)
        try a.setLiked(true, trackID: "artist||two", updatedAt: now)
        try a.setAlbumRating(8, albumID: "artist|album", updatedAt: now)
        try a.setPlaylist(SharedPlaylist(id: "mix", name: "Mix", trackIDs: ["artist||one"], updatedAt: now))
        try a.append(PlaybackEvent(trackID: "artist||one", startedAt: now.addingTimeInterval(-100), listenedDuration: 60, deviceID: "AAAA-1111"))
        try a.append(PlaybackEvent(trackID: "artist||two", startedAt: now.addingTimeInterval(-50), listenedDuration: 60, deviceID: "AAAA-1111"))
        b.refresh()
        try b.setLiked(true, trackID: "artist||three", updatedAt: now)
        try b.append(PlaybackEvent(trackID: "artist||three", startedAt: now.addingTimeInterval(-10), listenedDuration: 30, deviceID: "BBBB-2222"))
        a.refresh()

        let handoffA = PlaybackHandoffStore(deviceID: "AAAA-1111", folder: queue)
        let handoffB = PlaybackHandoffStore(deviceID: "BBBB-2222", folder: queue)
        let tracks = [HandoffTrack(path: "/m/1.flac", title: "One", duration: 200), HandoffTrack(path: "/m/2.flac", title: "Two", duration: 200)]
        try handoffA.publish(name: "Mac", playing: true, index: 0, time: 10, tracks: tracks, at: now.addingTimeInterval(-60))
        let offerB = try handoffB.publish(name: "iPhone", playing: false, index: 1, time: 5, tracks: tracks, at: now.addingTimeInterval(-3_600))!
        try handoffA.claim(offerB, name: "Mac", at: now.addingTimeInterval(-30))
        return (a, b)
    }

    func testCleanFolderReportsDevicesClaimsAndCounts() throws {
        _ = try buildTwoDevices()
        let r = Doctor.diagnose(syncFolder: sync, localState: localA, now: now)

        XCTAssertEqual(r.problemCount, 0)
        XCTAssertTrue(r.folderExists)
        XCTAssertEqual(r.offers.map(\.name), ["Mac", "iPhone"])
        XCTAssertEqual(r.offers.map(\.generation), [1, 1])
        XCTAssertEqual(r.offers.map(\.playing), [true, false])
        XCTAssertEqual(r.offers.map(\.queueLength), [2, 2])
        XCTAssertEqual(r.offers.first?.writtenAt.timeIntervalSince1970 ?? 0, now.timeIntervalSince1970 - 60, accuracy: 0.001)
        XCTAssertEqual(r.claims.count, 1)
        XCTAssertEqual(r.claims.first?.status, .current)
        XCTAssertEqual(r.claims.first?.source, "BBBB-2222")
        XCTAssertTrue(r.staleOffers.isEmpty)
        XCTAssertTrue(r.futureOffers.isEmpty)

        XCTAssertEqual(r.sharedCounts.liked, 3)
        XCTAssertEqual(r.sharedCounts.ratings, 1)
        XCTAssertEqual(r.sharedCounts.playlists, 1)
        XCTAssertEqual(r.sharedCounts.events, 3)
        let byDevice = Dictionary(uniqueKeysWithValues: r.sharedDevices.map { ($0.id, $0.eventsByYear) })
        XCTAssertEqual(byDevice["AAAA-1111"]?.values.reduce(0, +), 2)
        XCTAssertEqual(byDevice["BBBB-2222"]?.values.reduce(0, +), 1)
        XCTAssertEqual(byDevice["AAAA-1111"]?.keys.first, 2027)
        XCTAssertEqual(r.comparison?.isEmpty, true, "A refreshed last, so its copy equals the folder")
        XCTAssertTrue(r.text().contains("OK: no conflicts"))
    }

    func testStaleAndFutureOffers() throws {
        _ = try buildTwoDevices()
        let handoff = PlaybackHandoffStore(deviceID: "CCCC-3333", folder: queue)
        try handoff.publish(name: "Old iPad", playing: false, index: 0, time: 0, tracks: [HandoffTrack(path: "/x")], at: now.addingTimeInterval(-30 * 3600))
        let skewed = PlaybackHandoffStore(deviceID: "DDDD-4444", folder: queue)
        try skewed.publish(name: "Skewed", playing: true, index: 0, time: 0, tracks: [HandoffTrack(path: "/x")], at: now.addingTimeInterval(3 * 3600))

        let r = Doctor.diagnose(syncFolder: sync, localState: localA, now: now)
        XCTAssertEqual(r.staleOffers, ["CCCC-3333"])
        XCTAssertEqual(r.futureOffers, ["DDDD-4444"])
        XCTAssertEqual(r.problemCount, 0, "stale and skewed offers are warnings, not failures")
        XCTAssertTrue(r.text().contains("clock skew"))
    }

    func testSupersededAndOrphanClaims() throws {
        _ = try buildTwoDevices()
        let handoffB = PlaybackHandoffStore(deviceID: "BBBB-2222", folder: queue)
        try handoffB.publish(name: "iPhone", playing: true, index: 0, time: 0, tracks: [HandoffTrack(path: "/y")], at: now, force: true)
        let orphan = PlaybackOffer(deviceID: "GONE-9999", deviceName: "Gone", generation: 3, writtenAt: now, playing: false, index: 0, time: 0, tracks: [])
        try PlaybackHandoffStore(deviceID: "AAAA-1111", folder: queue).claim(orphan, name: "Mac")

        let r = Doctor.diagnose(syncFolder: sync, localState: localA, now: now)
        // A's claim file holds one claim: it now points at the missing device.
        XCTAssertEqual(r.claims.map(\.status), [.offerMissing])
        XCTAssertEqual(r.offers.first { $0.id == "BBBB-2222" }?.generation, 2)
    }

    func testConflictPlaceholderCorruptAreReported() throws {
        _ = try buildTwoDevices()
        // Conflict copies, as iCloud names them.
        try fm.copyItem(at: state.appendingPathComponent("likes.json"), to: state.appendingPathComponent("likes 2.json"))
        try fm.copyItem(at: queue.appendingPathComponent("device-AAAA-1111.json"), to: queue.appendingPathComponent("device-AAAA-1111 2.json"))
        // A file that is not downloaded yet.
        try Data().write(to: state.appendingPathComponent(".history-BBBB-2222-2026.jsonl.icloud"))
        // Corrupt files.
        try Data("{ not json".utf8).write(to: queue.appendingPathComponent("device-CORRUPT.json"))
        try Data("[1, 2]".utf8).write(to: state.appendingPathComponent("ratings.json"))
        let history = state.appendingPathComponent("history-AAAA-1111-2027.jsonl")
        var lines = try String(contentsOf: history, encoding: .utf8)
        lines += "garbage line\n"
        try lines.write(to: history, atomically: true, encoding: .utf8)

        let r = Doctor.diagnose(syncFolder: sync, localState: localA, now: now)
        XCTAssertEqual(Set(r.conflicts), ["state/likes 2.json", "queue/device-AAAA-1111 2.json"])
        XCTAssertEqual(r.placeholders, ["state/history-BBBB-2222-2026.jsonl"])
        XCTAssertEqual(Set(r.undecodable.map(\.file)), ["queue/device-CORRUPT.json", "state/ratings.json", "state/history-AAAA-1111-2027.jsonl"])
        XCTAssertEqual(r.problemCount, 5)
        // The conflict copy does not replace the real offer of the device.
        XCTAssertEqual(r.offers.map(\.id), ["AAAA-1111", "BBBB-2222"])
        let text = r.text()
        XCTAssertTrue(text.contains("likes 2.json"))
        XCTAssertTrue(text.contains("FOUND 5 problem(s)"))
    }

    func testLocalAgainstSharedDifferences() throws {
        let (a, _) = try buildTwoDevices()
        // B writes more after A's last refresh: events only in the shared folder.
        let b = UserStateStore(folder: localB, deviceID: "BBBB-2222", sharedFolder: state)
        try b.append(PlaybackEvent(trackID: "artist||four", startedAt: now.addingTimeInterval(-5), listenedDuration: 30, deviceID: "BBBB-2222"))
        // A keeps a play and an unlike that never reached the folder.
        let offline = UserStateStore(folder: localA, deviceID: "AAAA-1111", sharedFolder: nil)
        try offline.append(PlaybackEvent(trackID: "artist||five", startedAt: now.addingTimeInterval(-4), listenedDuration: 30, deviceID: "AAAA-1111"))
        try offline.setLiked(false, trackID: "artist||one", updatedAt: now.addingTimeInterval(10))
        _ = a

        let r = Doctor.diagnose(syncFolder: sync, localState: localA, now: now)
        let c = try XCTUnwrap(r.comparison)
        XCTAssertEqual(c.eventsOnlyShared, ["BBBB-2222": 1])
        XCTAssertEqual(c.eventsOnlyLocal, ["AAAA-1111": 1])
        XCTAssertEqual(c.likesDiffer, 1)
        XCTAssertEqual(c.ratingsDiffer, 0)
        XCTAssertEqual(r.problemCount, 0)
        XCTAssertTrue(r.text().contains("likes that differ: 1"))
    }

    func testNothingIsModified() throws {
        _ = try buildTwoDevices()
        try Data().write(to: state.appendingPathComponent(".likes 2.json.icloud"))
        func snapshot() throws -> [String: Data] {
            var out: [String: Data] = [:]
            for case let url as URL in fm.enumerator(at: root, includingPropertiesForKeys: nil)! where !url.hasDirectoryPath {
                out[url.path] = try Data(contentsOf: url)
            }
            return out
        }
        let before = try snapshot()
        let mtimes = before.keys.map { (try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? nil }
        _ = Doctor.diagnose(syncFolder: sync, localState: localA, now: now)
        XCTAssertEqual(try snapshot(), before)
        XCTAssertEqual(before.keys.map { (try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? nil }, mtimes)
    }

    func testMissingFolders() {
        let r = Doctor.diagnose(syncFolder: root.appendingPathComponent("nope"), localState: root.appendingPathComponent("none"), now: now)
        XCTAssertFalse(r.folderExists)
        XCTAssertEqual(r.problemCount, 0)
        XCTAssertTrue(r.text().contains("does not exist"))
        let none = Doctor.diagnose(syncFolder: nil, localState: root.appendingPathComponent("none"), now: now)
        XCTAssertNil(none.comparison)
    }

    func testNameParsing() {
        XCTAssertEqual(Doctor.conflictOriginal("likes 2.json"), "likes.json")
        XCTAssertEqual(Doctor.conflictOriginal("device-ABC 12.json"), "device-ABC.json")
        XCTAssertEqual(Doctor.conflictOriginal("history-X-2026 3.jsonl"), "history-X-2026.jsonl")
        XCTAssertNil(Doctor.conflictOriginal("likes.json"))
        XCTAssertNil(Doctor.conflictOriginal("notes 2.json"))
        XCTAssertEqual(Doctor.parseHistoryName("history-42766607-F977-4328-80EC-AD1F3FE03765-2026.jsonl")?.device, "42766607-F977-4328-80EC-AD1F3FE03765")
        XCTAssertEqual(Doctor.parseHistoryName("history-AB-2026.jsonl")?.year, 2026)
        XCTAssertNil(Doctor.parseHistoryName("history-2026.jsonl"))
    }
}
