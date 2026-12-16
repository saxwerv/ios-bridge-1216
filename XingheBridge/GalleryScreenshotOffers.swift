import Foundation

struct GalleryScreenshotJournal: Codable {
    struct Offer: Equatable, Codable {
        let assetId: String
        let name: String
        var json: [String: String] { ["id": assetId, "assetId": assetId, "name": name] }
    }

    // The installation ID namespaces PhotoKit's local identifiers on the receiver.
    let deviceId: String
    private(set) var lastObservedAt: Date
    private(set) var limited = false
    private(set) var knownIDs: Set<String>?
    private(set) var offers: [Offer] = []
    private(set) var revision: UInt64 = 0
    static let capacity = 128

    init(activatedAt: Date) {
        deviceId = UUID().uuidString
        lastObservedAt = activatedAt
    }

    // IDs follow capture order. Only resolve filenames for new, retained offers.
    mutating func reconcile(orderedIDs: [String], limited: Bool, at now: Date,
                            makeOffer: (String) -> Offer?) -> Bool {
        let visible = Set(orderedIDs)
        // Partial access can hide and later reveal the same asset. Remember its ID
        // without exposing its filename while it is outside the permitted scope.
        let known = limited ? (knownIDs ?? []).union(visible) : visible
        var changed = known != knownIDs || limited != self.limited
        if let previous = knownIDs {
            var next = offers.filter { visible.contains($0.assetId) }
            // Expanding from partial to full visibility exposes old assets. Use
            // the expanded set as the next baseline, keeping existing offers.
            let additions = self.limited && !limited ? [] : orderedIDs.filter { !previous.contains($0) }
            for id in additions.suffix(Self.capacity) {
                if let offer = makeOffer(id) { next.append(offer) }
            }
            next = Array(next.suffix(Self.capacity))
            if next != offers {
                offers = next
                revision += 1
                changed = true
            }
        }
        knownIDs = known
        self.limited = limited
        lastObservedAt = now
        return changed
    }
}

#if os(iOS)
import Photos

actor GalleryScreenshotOffers {
    struct Snapshot {
        let deviceId: String
        let offers: [GalleryScreenshotJournal.Offer]
        let revision: UInt64
    }

    enum AccessError: Error { case denied }

    private var journal: GalleryScreenshotJournal?
    private var observed: PHFetchResult<PHAsset>?
    private var lastAuthorization: PHAuthorizationStatus?

    private func authorization() throws -> PHAuthorizationStatus {
        let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard permission == .authorized || permission == .limited else {
            observed = nil
            lastAuthorization = nil
            throw AccessError.denied
        }
        return permission
    }

    // Routine pulls only check the current visibility of the retained assets.
    // Reconnect, foreground and PhotoKit changes reconcile the whole baseline.
    func available() throws -> Snapshot {
        let permission = try authorization()
        guard let journal, observed != nil, permission == lastAuthorization else { return try reconcile() }
        guard !journal.offers.isEmpty else {
            return Snapshot(deviceId: journal.deviceId, offers: [], revision: journal.revision)
        }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: journal.offers.map(\.assetId), options: nil)
        var visible: Set<String> = []
        result.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image && asset.mediaSubtypes.contains(.photoScreenshot) {
                visible.insert(asset.localIdentifier)
            }
        }
        return Snapshot(deviceId: journal.deviceId, offers: journal.offers.filter { visible.contains($0.assetId) },
                        revision: journal.revision)
    }

    func reconcile(change: PHChange? = nil) throws -> Snapshot {
        let permission = try authorization()
        if let change, let observed, let journal, permission == lastAuthorization,
           change.changeDetails(for: observed) == nil {
            return Snapshot(deviceId: journal.deviceId, offers: journal.offers, revision: journal.revision)
        }

        let file = try journalURL()
        var next: GalleryScreenshotJournal
        if let journal {
            next = journal
        } else {
            do {
                next = try PropertyListDecoder().decode(GalleryScreenshotJournal.self, from: Data(contentsOf: file))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                next = GalleryScreenshotJournal(activatedAt: Date())
            }
        }

        // The baseline uses PhotoKit identity, including inserts whose capture
        // date precedes their arrival in the library (imports and iCloud sync).
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d AND (mediaSubtypes & %d) != 0",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaSubtype.photoScreenshot.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)
        var ids: [String] = []
        var positions: [String: Int] = [:]
        result.enumerateObjects { asset, index, _ in
            ids.append(asset.localIdentifier)
            positions[asset.localIdentifier] = index
        }
        let limited = permission == .limited
        let lastObservedAt = next.lastObservedAt
        if next.reconcile(orderedIDs: ids, limited: limited, at: Date(), makeOffer: { id in
            guard let position = positions[id] else { return nil }
            let asset = result.object(at: position)
            // Limited access can insert existing photos when the user edits their selection.
            guard !limited || (asset.creationDate ?? .distantPast) >= lastObservedAt else { return nil }
            let resources = PHAssetResource.assetResources(for: asset)
            let original = resources.first { $0.type == .photo } ?? resources.first
            return GalleryScreenshotJournal.Offer(assetId: id, name: original?.originalFilename ?? "Screenshot.png")
        }) {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(next).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        journal = next
        observed = result
        lastAuthorization = permission
        return Snapshot(deviceId: next.deviceId, offers: next.offers, revision: next.revision)
    }

    private func journalURL() throws -> URL {
        let manager = FileManager.default
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var folder = support.appendingPathComponent("GalleryScreenshotOffers", isDirectory: true)
        if !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        return folder.appendingPathComponent("journal.plist")
    }
}
#endif
