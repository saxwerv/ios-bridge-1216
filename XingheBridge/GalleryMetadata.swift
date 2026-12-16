import Foundation
import CryptoKit

enum MetadataFailure: Int, Error {
    case denied = 403, stale = 409, busy = 429
}

// The QR secret never travels over HTTP. Domain separate the response key from
// request authentication. Bind each encrypted response to a fresh request.
struct MetadataAuth {
    private let key: SymmetricKey
    private let responseKey: SymmetricKey

    init(key: SymmetricKey = SymmetricKey(size: .bits256)) {
        self.key = key
        self.responseKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(
            for: Data("XHBR-META-AES-1".utf8), using: key)))
    }

    var hex: String { key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } }

    func verify(offset: Int, revision: String, nonce: String, proof: String) throws -> Data {
        guard offset >= 0, revision.isEmpty || UUID(uuidString: revision) != nil,
              nonce.utf8.count == 32, nonce.allSatisfy(\.isHexDigit),
              proof.utf8.count == 64, proof.allSatisfy(\.isHexDigit) else { throw MetadataFailure.denied }
        let bytes = Array(proof.utf8)
        var signature = Data()
        for i in stride(from: 0, to: bytes.count, by: 2) {
            guard let b = UInt8(String(decoding: bytes[i...i+1], as: UTF8.self), radix: 16)
            else { throw MetadataFailure.denied }
            signature.append(b)
        }
        let context = Data("XHBR-META-1|\(offset)|\(revision)|\(nonce)".utf8)
        guard HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: context, using: key)
        else { throw MetadataFailure.denied }
        return context
    }

    func encrypt(_ data: Data, aad: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: responseKey, authenticating: aad).combined
        else { throw MetadataFailure.denied }
        return combined
    }
}

// Each compact JSON object is serialized exactly once. Count the same bytes
// that are sent, excluding the manifest, record delimiters, nonce and tag.
struct MetadataPage {
    let revision: String
    let total, offset, nextOffset, assetBytes, albumBytes, partialCount: Int
    let body: Data

    init(revision: String, total: Int, offset: Int, albums: [[String: Any]], assets: [[String: Any]]) throws {
        guard offset >= 0, offset <= total, assets.count <= total - offset,
              offset == 0 || albums.isEmpty, !assets.isEmpty || total == 0 else { throw MetadataFailure.stale }
        self.revision = revision
        self.total = total
        self.offset = offset
        nextOffset = offset + assets.count
        let albumRows = try albums.map(Self.json)
        let assetRows = try assets.map(Self.json)
        albumBytes = albumRows.reduce(0) { $0 + $1.count }
        assetBytes = assetRows.reduce(0) { $0 + $1.count }
        partialCount = assets.filter { item in
            let derived = item["derived"] as? [String: Any]
            return item["omissions"] != nil || derived?["omissions"] != nil ||
                derived?["ocrTruncated"] as? Bool == true || derived?["labelsTruncated"] as? Bool == true
        }.count
        var output = try Self.json([
            "schema": 1, "revision": revision, "total": total, "offset": offset, "nextOffset": nextOffset,
            "albumCount": albums.count, "assetBytes": assetBytes, "albumBytes": albumBytes, "partialCount": partialCount
        ])
        for row in albumRows + assetRows {
            output.append(10)
            output.append(row)
        }
        body = output
    }

    private static func json(_ item: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

#if os(iOS)
import Photos

actor GalleryMetadataSession {
    private let auth = MetadataAuth()
    private let expires = Date().addingTimeInterval(30 * 60)
    nonisolated var qrKey: String { auth.hex }
    private var seen = Set<String>()
    private var busy = false
    private var fetch: PHFetchResult<PHAsset>?
    private var last: MetadataPage?
    private var assetBytes = 0, albumBytes = 0, partial = 0

    func response(server: HuaweiGalleryServer, query: [String: String]) async throws -> (Data, String) {
        guard let offset = Int(query["offset"] ?? ""), let nonce = query["nonce"],
              let proof = query["proof"], let revision = query["revision"],
              Date() < expires else { throw MetadataFailure.denied }
        let aad = try auth.verify(offset: offset, revision: revision, nonce: nonce, proof: proof)
        guard seen.insert(nonce).inserted else { throw MetadataFailure.denied }
        let page = try await next(server: server, offset: offset, revision: revision, local: false)
        guard Date() < expires else { throw MetadataFailure.denied }
        return (try auth.encrypt(page.body, aad: aad), page.revision)
    }

    func next(server: HuaweiGalleryServer, offset: Int, revision: String, local: Bool) async throws -> MetadataPage {
        guard !busy else { throw MetadataFailure.busy }
        busy = true
        defer { busy = false }
        guard let current = server.metadataRevision(), Self.authorized else { throw MetadataFailure.denied }
        let albums: [[String: Any]]
        if offset == 0 && revision.isEmpty {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            fetch = PHAsset.fetchAssets(with: options)
            albums = server.albumItems()
            last = nil
            assetBytes = 0
            albumBytes = 0
            partial = 0
        } else {
            guard let last, revision == current, revision == last.revision else { throw MetadataFailure.stale }
            // If the transport lost a reply, return that page without accounting twice.
            if offset == last.offset { return last }
            guard offset == last.nextOffset && offset < last.total else { throw MetadataFailure.stale }
            albums = []
        }
        guard let fetch else { throw MetadataFailure.stale }
        let start = ProcessInfo.processInfo.systemUptime
        var assets: [[String: Any]] = []
        for i in offset..<min(fetch.count, offset + 8) {
            try Task.checkCancellation()
            guard await server.metadataActive(self, local: local) else { throw MetadataFailure.denied }
            guard server.metadataRevision() == current else { throw MetadataFailure.stale }
            let asset = fetch.object(at: i)
            var fields = HuaweiGalleryServer.assetJSON(asset)
            var extra = try await GalleryAssetMetadata.collect(asset, includePrivate: true)
            let digest = extra.removeValue(forKey: "_originalDigest") as? [String: Any]
            fields.merge(extra, uniquingKeysWith: { original, _ in original })
            try Task.checkCancellation()
            guard await server.metadataActive(self, local: local) else { throw MetadataFailure.denied }
            let derived = try await GalleryDerivedMetadata.collect(asset, includePrivate: true, originalDigest: digest)
            fields["derived"] = derived
            if var resources = fields["resources"] as? [[String: Any]] {
                let role = asset.mediaType == .video ? "video" : "photo"
                if let index = resources.firstIndex(where: { $0["role"] as? String == role }) {
                    if derived["hashResource"] as? String == role, let size = derived["hashedBytes"] {
                        resources[index]["bytes"] = size
                    }
                    fields["resourceBytes"] = resources[index]["bytes"]
                }
                if resources.contains(where: { $0["bytes"] == nil }) {
                    var missing = fields["omissions"] as? [String: String] ?? [:]
                    missing["resourceBytes"] = "incomplete"
                    fields["omissions"] = missing
                }
                fields["resources"] = resources
            }
            assets.append(fields)
            if ProcessInfo.processInfo.systemUptime - start >= 2 { break }
        }
        try Task.checkCancellation()
        guard Self.authorized else { throw MetadataFailure.denied }
        guard server.metadataRevision() == current else { throw MetadataFailure.stale }
        let page = try MetadataPage(revision: current, total: fetch.count, offset: offset, albums: albums, assets: assets)
        last = page
        assetBytes += page.assetBytes
        albumBytes += page.albumBytes
        partial += page.partialCount
        let prefix = page.nextOffset == page.total ? "合计" : "已统计"
        let status = "\(page.nextOffset)/\(page.total) 项，\(prefix) \(assetBytes + albumBytes) B\n媒体 \(assetBytes) B，相册 \(albumBytes) B，部分字段缺失或截断 \(partial) 项"
        await server.metadataProgress(self, local: local, status: status)
        if page.nextOffset == page.total { self.fetch = nil }
        return page
    }

    private static var authorized: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }
}
#endif
