import Foundation

// macOS, from ios-bridge:
// swiftc XingheBridge/GalleryContentIndex.swift Tests/GalleryContentIndexTests.swift -o /tmp/gallery-content-tests && /tmp/gallery-content-tests
@main
struct GalleryContentIndexTests {
    static func main() async throws {
        try await testRetireSpotlight()
        testAutomaticIndexScheduling()
        testPartialRetryBackoff()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let receipt = GalleryContentText.body(lines: ["订单号 ＡＢ－１２３４５"], labels: [])
        let cat = GalleryContentText.body(lines: [], labels: ["adult_cat"])
        do {
            let db = try GalleryContentStore(fileURL: url)
            try db.save(id: "receipt", version: 1, body: receipt)
            try db.save(id: "pet", version: 2, body: cat)
        }
        let reopened = try GalleryContentStore(fileURL: url)
        func hits(_ term: String) throws -> Set<String> {
            try reopened.matches(GalleryContentText.normalize(term))
        }
        let orderHits = try hits("ab-12345")
        let captionHits = try hits("订单号")
        let catHits = try hits("猫")
        let kittyHits = try hits("猫咪")
        precondition(kittyHits == ["pet"], "An image classified adult_cat must match 猫咪 without OCR text")
        let unrelatedHits = try hits("狗")
        let versions = try reopened.versions()
        precondition(orderHits == ["receipt"] && captionHits == ["receipt"])
        precondition(catHits == ["pet"] && unrelatedHits.isEmpty)
        precondition(versions == ["receipt": 1, "pet": 2])

        try reopened.remove(["pet"])
        try reopened.save(id: "receipt", version: 3, body: GalleryContentText.body(lines: ["修改"], labels: []))
        let removedHits = try hits("猫")
        let obsoleteHits = try hits("ab-12345")
        let updatedHits = try hits("修改")
        precondition(removedHits.isEmpty && obsoleteHits.isEmpty && updatedHits == ["receipt"])
        print("Gallery content index tests passed")
    }

    static func testRetireSpotlight() async throws {
        // Only remove the retired index's derivatives, never the active SQLite store.
        let manager = FileManager.default
        let suite = UUID().uuidString
        let root = manager.temporaryDirectory.appendingPathComponent(suite)
        let old = root.appendingPathComponent("GallerySpotlight-v1")
        let active = root.appendingPathComponent("GalleryContentIndex-v1.sqlite")
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: root)
        }
        try manager.createDirectory(at: old, withIntermediateDirectories: true)
        try Data([1]).write(to: old.appendingPathComponent("submissions.sqlite"))
        try Data([2]).write(to: active)
        do {
            try await GallerySpotlightRetirement.run(in: root, defaults: defaults) { _ in
                throw URLError(.timedOut)
            }
            preconditionFailure("The failed system purge must be retried")
        } catch let error as URLError {
            precondition(error.code == .timedOut)
        }
        precondition(!manager.fileExists(atPath: old.path))
        var domains: [String] = []
        for _ in 0..<2 {
            try await GallerySpotlightRetirement.run(in: root, defaults: defaults) { domains.append($0) }
        }
        precondition(domains == ["com.example.xinghebridge.gallery"], "Retry once, then skip completed cleanup")
        let retained = try Data(contentsOf: active)
        precondition(retained == Data([2]))
    }

    static func testAutomaticIndexScheduling() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var work = GalleryIndexWorkState()
        precondition(work.hasPendingWork && work.shouldStart(at: now), "A newly opened index needs a scan")
        work.beginPass()

        // A burst of library changes during recognition requires one follow-up pass.
        work.invalidate()
        work.invalidate()
        precondition(!work.shouldStart(at: now, forceRetry: true), "An active scan must keep a single worker")
        precondition(work.finishPass(complete: true, now: now), "Changes during the scan must survive its completion")
        work.beginPass()
        precondition(!work.finishPass(complete: true, now: now), "The follow-up pass should consume the changes")
        precondition(!work.hasPendingWork && !work.shouldStart(at: now), "A complete, unchanged catalog can stay idle")

        work.invalidate()
        precondition(work.shouldStart(at: now), "An edit should restart a completed index without a search")
        work.beginPass()
        work.pause()
        precondition(work.hasPendingWork && work.shouldStart(at: now), "Expired work must be resumable immediately")

        work.beginPass()
        precondition(!work.finishPass(complete: false, now: now), "An unavailable photo must not cause a tight retry loop")
        precondition(work.hasPendingWork && !work.shouldStart(at: now), "Partial work must survive the retry backoff")
        precondition(work.shouldStart(at: now, forceRetry: true), "A new system processing slot may retry partial work")
        work.invalidate()
        precondition(work.shouldStart(at: now), "Fresh edits must be eligible even within the previous retry delay")
    }

    static func testPartialRetryBackoff() {
        var now = Date(timeIntervalSinceReferenceDate: 100_000)
        var work = GalleryIndexWorkState()
        precondition(work.observePendingVersions(["cloud": 1]))
        let delays: [TimeInterval] = [5, 15, 60, 300, 300]
        for delay in delays {
            precondition(!work.observePendingVersions(["cloud": 1]), "The same unavailable photo cannot renew a window")
            work.beginPass()
            precondition(!work.finishPass(complete: false, now: now))
            precondition(!work.shouldStart(at: now.addingTimeInterval(delay - 1)),
                         "Repeated searches must respect the backoff after a partial pass")
            now = now.addingTimeInterval(delay)
            precondition(work.shouldStart(at: now),
                         "Unfinished indexing must be eligible after \(delay) seconds")
        }

        work.invalidate()
        precondition(work.observePendingVersions(["cloud": 1, "new": 1]),
                     "A new photo during an older partial batch needs its own retry opportunity")
        work.beginPass()
        precondition(!work.finishPass(complete: false, now: now))
        precondition(work.shouldStart(at: now.addingTimeInterval(5)),
                     "A newly added image must not inherit a previous image's long retry delay")
        precondition(!work.observePendingVersions(["cloud": 1]), "Completing a photo cannot renew a window")
        precondition(work.observePendingVersions(["cloud": 2]), "An edit makes a previously unavailable photo new work")

        work.beginPass()
        precondition(!work.finishPass(complete: true, now: now))
        precondition(!work.hasPendingWork && !work.shouldStart(at: now.addingTimeInterval(600)),
                     "Reaching the retry deadline must not restart a completed index")
    }
}
