import Foundation
import SQLite3
#if os(iOS)
import CoreSpotlight
import ImageIO
import os
import Photos
import UIKit
import Vision

/// One worker reconciles the authorized catalog and analyzes local images serially.
actor GalleryContentIndex {
    private var store: GalleryContentStore?
    private var generation = UUID()
    private var worker: Task<Bool, Never>?
    private var retryWait: Task<Void, Error>?
    private var work = GalleryIndexWorkState()
    private var catalogVisible = false
    private var indexed = 0
    private var total = 0
    private var lastScheduled: Bool?
    private static let analysisQueue = DispatchQueue(label: "xinghe.gallery.vision", qos: .utility)
    private static let log = Logger(subsystem: "XingheBridge", category: "GalleryIndex")

    init() {
        // Builds 11 and 12 donated photos with no practical expiration. Purge
        // those entries independently of authorization and Vision processing.
        if #available(iOS 18.0, *) {
            Task.detached(priority: .utility) {
                do {
                    try await GallerySpotlightRetirement.run(in: .cachesDirectory, defaults: .standard) { domain in
                        let index = CSSearchableIndex(name: "GalleryImages",
                                                      protectionClass: .completeUntilFirstUserAuthentication)
                        try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
                    }
                } catch {
                    Self.log.error("Gallery Spotlight cleanup deferred until next launch, code=\((error as NSError).code)")
                }
            }
        }
    }

    private static var authorized: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    func hasPendingWork() -> Bool {
        Self.authorized && work.hasPendingWork
    }

    private func updateScheduling() {
        let pending = hasPendingWork()
        guard lastScheduled != pending else { return }
        lastScheduled = pending
        DispatchQueue.main.async {
            GalleryIndexBackground.shared.setNeedsProcessing(pending)
        }
    }

    func startIfNeeded() {
        start(forceRetry: false)
    }

    func search(_ term: String) async -> (ids: Set<String>, state: String, indexed: Int, total: Int) {
        startIfNeeded()
        let needle = GalleryContentText.normalize(term.trimmingCharacters(in: .whitespacesAndNewlines))
        guard Self.authorized else { return ([], "partial", 0, 0) }
        guard catalogVisible, !needle.isEmpty, let store = store else {
            return ([], work.status, indexed, total)
        }
        do {
            return (try store.matches(needle), work.status, indexed, total)
        } catch {
            return ([], "partial", indexed, total)
        }
    }

    func invalidate() {
        catalogVisible = false
        work.invalidate()
        retryWait?.cancel()
        startIfNeeded()
    }

    /// The scheduler may join a foreground worker or retry a partial pass.
    func runToCompletion() async -> Bool {
        // A newly granted execution window can interrupt an old foreground backoff.
        retryWait?.cancel()
        start(forceRetry: true)
        if let current = worker { return await current.value }
        return !hasPendingWork()
    }

    func stop() {
        guard !Task.isCancelled else { return }
        guard worker != nil || work.hasPendingWork else { return }
        generation = UUID()
        worker?.cancel()
        retryWait?.cancel()
        retryWait = nil
        worker = nil
        work.pause()
        store = nil
        catalogVisible = false
        updateScheduling()
    }

    private func start(forceRetry: Bool) {
        guard Self.authorized else {
            generation = UUID()
            worker?.cancel()
            retryWait?.cancel()
            retryWait = nil
            worker = nil
            work = GalleryIndexWorkState()
            catalogVisible = false
            indexed = 0
            total = 0
            store = nil
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .denied || status == .restricted {
                GalleryContentStore.removeCache()
            }
            updateScheduling()
            return
        }
        updateScheduling()
        guard worker == nil, work.shouldStart(at: Date(), forceRetry: forceRetry) else { return }
        let run = UUID()
        generation = run
        work.beginPass()
        worker = Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return false }
            while !Task.isCancelled {
                var complete = false
                do {
                    complete = try await self.processPass(run)
                } catch {
                    // Persistent rows survive expiration, unavailable protected data, and read errors.
                }
                guard !Task.isCancelled else { return false }
                if let result = await self.finishPass(run, complete: complete) { return result }
            }
            return false
        }
    }

    private func processPass(_ run: UUID) async throws -> Bool {
        let stored = try cachedVersions(for: run)
        // The fetch and scan can be large. Keep the actor available to searches and expiration.
        let plan = try await Self.plan(stored: stored)
        try Task.checkCancellation()
        let protectedDataAvailable = await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        if !protectedDataAvailable && plan.assets.count == 0 && !stored.isEmpty {
            // PhotoKit can temporarily be unable to supply its catalog. Reconcile after unlock.
            Self.log.notice("Index pass deferred: catalog unavailable while protected data is locked")
            return false
        }
        guard run == generation, let store = store, Self.authorized else { throw CancellationError() }
        do {
            try store.remove(plan.obsolete)
        } catch {
            Self.log.error("Index database prune failed sqliteCode=\(store.extendedErrorCode)")
            throw error
        }
        total = plan.assets.count
        indexed = total - plan.pending.count
        catalogVisible = !work.needsReconciliation
        if work.observePendingVersions(plan.pendingVersions) {
            DispatchQueue.main.async { GalleryIndexBackground.shared.foundNewPendingAssets() }
        }

        var written = 0
        var backgroundWrites = 0
        var failures = 0
        var reportedFailureStages = Set<String>()
        let pending = plan.pending.count
        if pending > 0 {
            Self.log.notice("Index pass started pending=\(pending) protectedDataAvailable=\(protectedDataAvailable)")
        }
        defer {
            if pending > 0 {
                Self.log.notice("Index pass ended pendingAtStart=\(pending) written=\(written) backgroundWrites=\(backgroundWrites) failures=\(failures)")
            }
        }
        for position in plan.pending {
            try Task.checkCancellation()
            let asset = plan.assets.object(at: position)
            let result = await Self.analyze(asset)
            let background = await MainActor.run { UIApplication.shared.applicationState == .background }
            try Task.checkCancellation()
            guard run == generation, Self.authorized else { throw CancellationError() }
            switch result {
            case .failure(let failure):
                failures += 1
                if reportedFailureStages.insert(failure.stage).inserted {
                    Self.log.notice("Index analysis failed stage=\(failure.stage, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code) background=\(background)")
                }
                continue
            case .success(let body):
                do {
                    try store.save(id: asset.localIdentifier, version: Self.version(asset), body: body)
                } catch {
                    failures += 1
                    Self.log.error("Index database write failed sqliteCode=\(store.extendedErrorCode) background=\(background)")
                    throw error
                }
                written += 1
                if background { backgroundWrites += 1 }
                indexed += 1
            }
            // Even with frequent notifications, advance past cloud-only images before rescanning.
            if work.needsReconciliation { break }
        }
        return indexed == total
    }

    private static func plan(stored: [String: Double]) async throws
        -> (assets: PHFetchResult<PHAsset>, pending: [Int], pendingVersions: [String: Double], obsolete: [String]) {
        var remaining = stored
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        var pending: [Int] = []
        var pendingVersions: [String: Double] = [:]
        for position in 0..<assets.count {
            try Task.checkCancellation()
            let asset = assets.object(at: position)
            let currentVersion = version(asset)
            if remaining[asset.localIdentifier] == currentVersion {
                remaining.removeValue(forKey: asset.localIdentifier)
            } else {
                pending.append(position)
                pendingVersions[asset.localIdentifier] = currentVersion
            }
        }
        return (assets, pending, pendingVersions, Array(remaining.keys))
    }

    private static func version(_ asset: PHAsset) -> Double {
        (asset.modificationDate ?? asset.creationDate)?.timeIntervalSinceReferenceDate ?? 0
    }

    private func cachedVersions(for run: UUID) throws -> [String: Double] {
        guard run == generation, Self.authorized else { throw CancellationError() }
        do {
            let currentStore = try store ?? GalleryContentStore()
            store = currentStore
            return try currentStore.versions()
        } catch {
            let cause = error as NSError
            Self.log.error("Index database open/read failed domain=\(cause.domain, privacy: .public) code=\(cause.code)")
            throw error
        }
    }

    /// nil keeps the same worker for a library change or an eligible retry.
    private func finishPass(_ run: UUID, complete: Bool) async -> Bool? {
        guard run == generation else { return false }
        if work.finishPass(complete: complete, now: Date()) {
            work.beginPass()
            return nil
        }
        if let deadline = work.nextRetryDate {
            let retry = await waitForRetry(until: deadline, run: run)
            guard run == generation else { return false }
            if Self.authorized && (work.needsReconciliation || retry) {
                work.beginPass()
                return nil
            }
        }
        worker = nil
        updateScheduling()
        return !hasPendingWork()
    }

    private func waitForRetry(until deadline: Date, run: UUID) async -> Bool {
        let delay = max(0, deadline.timeIntervalSinceNow)
        guard await GalleryIndexBackground.shared.canWaitForRetry(after: delay),
              run == generation, !work.needsReconciliation else { return false }
        Self.log.notice("index_retry_wait seconds=\(Int(delay.rounded())) indexed=\(self.indexed) total=\(self.total)")
        let wait = Task { try await Task.sleep(for: .seconds(delay)) }
        retryWait = wait
        _ = await wait.result
        guard run == generation else { return false }
        retryWait = nil
        return await GalleryIndexBackground.shared.canWaitForRetry(after: 0)
    }

    private struct AnalysisFailure: Error {
        let stage: String
        let domain: String
        let code: Int

        init(_ stage: String, cause: NSError? = nil) {
            self.stage = stage
            domain = cause?.domain ?? "none"
            code = cause?.code ?? 0
        }
    }

    private static func analyze(_ asset: PHAsset) async -> Result<String, AnalysisFailure> {
        let background = await MainActor.run { UIApplication.shared.applicationState != .active }
        return await withCheckedContinuation { continuation in
            analysisQueue.async {
                let result = autoreleasepool { recognize(asset, background: background) }
                continuation.resume(returning: result)
            }
        }
    }

    private static func recognize(_ asset: PHAsset, background: Bool) -> Result<String, AnalysisFailure> {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        var localImage: UIImage?
        var imageFailure = AnalysisFailure("photo_no_local_pixels")
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1440, height: 1440),
                                              contentMode: .aspectFit, options: options) { image, info in
            if let error = info?[PHImageErrorKey] as? NSError {
                imageFailure = AnalysisFailure("photo_fetch", cause: error)
            } else if info?[PHImageCancelledKey] as? Bool == true {
                imageFailure = AnalysisFailure("photo_cancelled")
            } else if info?[PHImageResultIsDegradedKey] as? Bool == true {
                imageFailure = AnalysisFailure("photo_degraded")
            } else if let image = image {
                localImage = image
            } else if info?[PHImageResultIsInCloudKey] as? Bool == true {
                imageFailure = AnalysisFailure("photo_cloud_only")
            }
        }
        guard let image = localImage, let pixels = image.cgImage else { return .failure(imageFailure) }
        let ocr = VNRecognizeTextRequest()
        ocr.recognitionLevel = .accurate
        ocr.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        ocr.usesLanguageCorrection = true
        let classification = VNClassifyImageRequest()
        if background {
            // Ordinary processing tasks have no general-purpose background GPU access.
            ocr.usesCPUOnly = true
            classification.usesCPUOnly = true
        }
        let handler = VNImageRequestHandler(cgImage: pixels, orientation: cgOrientation(image.imageOrientation))
        do {
            try handler.perform([ocr, classification])
            let lines = (ocr.results ?? []).prefix(120).compactMap { $0.topCandidates(1).first?.string }
            let labels = (classification.results ?? []).filter { $0.confidence >= 0.18 }
                .prefix(20).map { $0.identifier }
            return .success(GalleryContentText.body(lines: lines, labels: labels))
        } catch {
            return .failure(AnalysisFailure("vision", cause: error as NSError))
        }
    }

    private static func cgOrientation(_ orientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}
#endif

/// The Spotlight cache is separate from the active Vision database. The system
/// may have evicted the cache while keeping the donated items searchable.
enum GallerySpotlightRetirement {
    static func run(in caches: URL, defaults: UserDefaults,
                    removeDomain: (String) async throws -> Void) async throws {
        let key = "gallerySpotlight.retired.v1"
        let directory = caches.appendingPathComponent("GallerySpotlight-v1", isDirectory: true)
        let manager = FileManager.default
        guard !defaults.bool(forKey: key) || manager.fileExists(atPath: directory.path) else { return }
        defaults.removeObject(forKey: key)
        var localError: Error?
        do {
            try manager.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {
            // No local previews left. The Spotlight domain still needs cleanup.
        } catch {
            localError = error
        }
        try await removeDomain("com.example.xinghebridge.gallery")
        if let localError { throw localError }
        defaults.removeObject(forKey: "gallerySpotlight.rebuild")
        defaults.set(true, forKey: key)
    }
}

/// Tracks reconciliation requests separately from the lifetime of an analysis pass.
struct GalleryIndexWorkState {
    private enum Phase { case waiting, working, partial, ready }
    private var phase: Phase = .waiting
    private var retryAfter = Date.distantPast
    private static let retryIntervals: [TimeInterval] = [5, 15, 60, 300]
    private var retryStep = 0
    private var pendingVersions: [String: Double] = [:]
    private(set) var needsReconciliation = true

    var hasPendingWork: Bool { phase != .ready }
    var nextRetryDate: Date? { phase == .partial ? retryAfter : nil }

    var status: String {
        switch phase {
        case .waiting, .working: return "building"
        case .partial: return "partial"
        case .ready: return "ready"
        }
    }

    func shouldStart(at date: Date, forceRetry: Bool = false) -> Bool {
        switch phase {
        case .waiting: return true
        case .partial: return forceRetry || date >= retryAfter
        case .working, .ready: return false
        }
    }

    mutating func invalidate() {
        needsReconciliation = true
        if phase != .working { phase = .waiting }
    }

    mutating func observePendingVersions(_ versions: [String: Double]) -> Bool {
        let foundNew = versions.contains { pendingVersions[$0.key] != $0.value }
        pendingVersions = versions
        if foundNew { retryStep = 0 }
        return foundNew
    }

    mutating func beginPass() {
        needsReconciliation = false
        phase = .working
    }

    /// Returns true when catalog changes arrived during this pass.
    mutating func finishPass(complete: Bool, now: Date) -> Bool {
        if needsReconciliation {
            phase = .waiting
            return true
        }
        phase = complete ? .ready : .partial
        if complete {
            retryStep = 0
            pendingVersions.removeAll()
        } else {
            retryAfter = now.addingTimeInterval(Self.retryIntervals[retryStep])
            retryStep = min(retryStep + 1, Self.retryIntervals.count - 1)
        }
        return false
    }

    mutating func pause() {
        phase = .waiting
        needsReconciliation = true
    }
}

enum GalleryContentText {
    static func normalize(_ text: String) -> String {
        text.folding(options: [.widthInsensitive, .caseInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX")).lowercased()
    }

    static func body(lines: [String], labels: [String]) -> String {
        let text = String(lines.joined(separator: "\n").prefix(8192))
        let terms = labels.map { label -> String in
            let words = normalize(label).split { !$0.isLetter && !$0.isNumber }.map(String.init)
            let translations = words.compactMap { chineseAliases[$0] }
            return ([label, words.joined(separator: " ")] + translations).joined(separator: " ")
        }
        return normalize(([text] + terms).joined(separator: "\n"))
    }

    private static let chineseAliases = [
        "cat": "猫 猫咪 小猫 貓 貓咪", "kitten": "猫 小猫 貓 小貓", "feline": "猫 貓",
        "dog": "狗 小狗 狗狗", "puppy": "小狗 狗狗", "canine": "狗", "corgi": "柯基 狗",
        "bird": "鸟 鳥", "animal": "动物 動物", "flower": "花 花卉 鲜花 鮮花",
        "tree": "树 樹", "mountain": "山 山脉 山脈", "beach": "海滩 沙滩 海灘 沙灘",
        "ocean": "海 海洋 大海", "sea": "海 大海", "lake": "湖 湖泊",
        "sunset": "日落 夕阳 夕陽", "landscape": "风景 風景", "food": "食物 美食",
        "car": "汽车 轿车 汽車 轎車", "automobile": "汽车 轿车 汽車 轎車",
        "vehicle": "车辆 車輛", "document": "文档 文件 文檔"
    ]
}

/// The actor exclusively owns this SDK SQLite connection. A versioned cache filename
/// allows recognition rules to change without retaining incompatible recognition data.
final class GalleryContentStore {
    static let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("GalleryContentIndex-v1.sqlite")
    private let db: OpaquePointer
    var extendedErrorCode: Int32 { sqlite3_extended_errcode(db) }
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private enum Failure: Error { case database }

    private static func cacheFiles(at url: URL) -> [URL] {
        [url] + ["-journal", "-wal", "-shm"].map { URL(fileURLWithPath: url.path + $0) }
    }

    static func removeCache() {
        guard let url = fileURL else { return }
        for file in cacheFiles(at: url) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    init(fileURL: URL? = GalleryContentStore.fileURL) throws {
        guard let url = fileURL else { throw Failure.database }
        var handle: OpaquePointer?
        var flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        #if os(iOS)
        // SQLite's creation flag alone does not change an existing build 3 database.
        let manager = FileManager.default
        let protection = FileProtectionType.completeUntilFirstUserAuthentication
        for file in Self.cacheFiles(at: url) where manager.fileExists(atPath: file.path) {
            let attributes = try manager.attributesOfItem(atPath: file.path)
            let current = attributes[.protectionKey]
            if (current as? FileProtectionType) != protection && (current as? String) != protection.rawValue {
                try manager.setAttributes([.protectionKey: protection], ofItemAtPath: file.path)
            }
        }
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #endif
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let opened = handle else {
            sqlite3_close(handle)
            throw Failure.database
        }
        db = opened
        try execute("CREATE TABLE IF NOT EXISTS photos (id TEXT PRIMARY KEY, version REAL NOT NULL, body TEXT NOT NULL)")
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
    }

    private func statement<T>(_ sql: String, _ operation: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let query = prepared else {
            throw Failure.database
        }
        defer { sqlite3_finalize(query) }
        return try operation(query)
    }

    private func bind(_ text: String, at index: Int32, to query: OpaquePointer) throws {
        guard sqlite3_bind_text(query, index, text, -1, transient) == SQLITE_OK else { throw Failure.database }
    }

    private func rows(_ query: OpaquePointer, _ consume: () -> Void) throws {
        while true {
            switch sqlite3_step(query) {
            case SQLITE_ROW: consume()
            case SQLITE_DONE: return
            default: throw Failure.database
            }
        }
    }

    func versions() throws -> [String: Double] {
        try statement("SELECT id, version FROM photos") { query in
            var result: [String: Double] = [:]
            try rows(query) {
                result[String(cString: sqlite3_column_text(query, 0))] = sqlite3_column_double(query, 1)
            }
            return result
        }
    }

    func matches(_ needle: String) throws -> Set<String> {
        try statement("SELECT id FROM photos WHERE instr(body, ?) > 0") { query in
            try bind(needle, at: 1, to: query)
            var matches = Set<String>()
            try rows(query) {
                matches.insert(String(cString: sqlite3_column_text(query, 0)))
            }
            return matches
        }
    }

    func save(id: String, version: Double, body: String) throws {
        try statement("INSERT OR REPLACE INTO photos (id, version, body) VALUES (?, ?, ?)") { query in
            try bind(id, at: 1, to: query)
            guard sqlite3_bind_double(query, 2, version) == SQLITE_OK else { throw Failure.database }
            try bind(body, at: 3, to: query)
            guard sqlite3_step(query) == SQLITE_DONE else { throw Failure.database }
        }
    }

    func remove(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try execute("BEGIN")
        do {
            try statement("DELETE FROM photos WHERE id = ?") { query in
                for id in ids {
                    sqlite3_reset(query)
                    try bind(id, at: 1, to: query)
                    guard sqlite3_step(query) == SQLITE_DONE else { throw Failure.database }
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
