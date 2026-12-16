import Foundation
import CryptoKit

@main
struct GalleryMetadataTests {
    static func main() throws {
        let key = SymmetricKey(data: Data(0..<32))
        let auth = MetadataAuth(key: key)
        let proof = "0c058ece32e537e94eb081ea5e7b5c19e860760b04f9c6a2d421efbc91fea981"
        let nonce = String(repeating: "1", count: 32)
        let aad = try auth.verify(offset: 0, revision: "", nonce: nonce, proof: proof)
        precondition((try? auth.verify(offset: 1, revision: "", nonce: nonce, proof: proof)) == nil)
        precondition((try? auth.verify(offset: 0, revision: "x", nonce: nonce, proof: proof)) == nil)
        precondition((try? auth.verify(offset: 0, revision: "", nonce: nonce, proof: "")) == nil)
        let assets: [[String: Any]] = [
            ["id":"a/1", "name":"小猫🐈.HEIC", "w":4032, "h":3024, "date":1000, "video":false, "dur":0,
             "albumIds":["x","y"], "isLivePhoto":true, "derived":["ocrText":"海边\n订单", "labels":[]]],
            ["id":"b/2", "name":"IMG.MOV", "w":1280, "h":720, "date":2000, "video":true, "dur":3.5,
             "omissions":["video":"needsDownload"]]
        ]
        let albums: [[String: Any]] = [
            ["id":"x", "name":"出行", "count":2, "cover":"a/1"],
            ["id":"y", "name":"🐈", "count":1, "cover":"a/1"]
        ]
        let page = try MetadataPage(revision: "v1", total: 2, offset: 0, albums: albums, assets: assets)
        let wire = try auth.encrypt(page.body, aad: aad)
        let independentKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("XHBR-META-AES-1".utf8), using: key)))
        let box = try AES.GCM.SealedBox(combined: wire)
        let bytes = try AES.GCM.open(box, using: independentKey, authenticating: aad)
        precondition(bytes == page.body && wire.count == bytes.count + 28)
        precondition((try? AES.GCM.open(box, using: independentKey, authenticating: Data())) == nil)
        let lines = bytes.split(separator: 10)
        precondition(lines.count == 5 && lines[1].count + lines[2].count == page.albumBytes)
        precondition(lines[3].count + lines[4].count == page.assetBytes)
        precondition(page.partialCount == 1 && page.nextOffset == 2)
        let p1 = try MetadataPage(revision: "v1", total: 2, offset: 0, albums: albums, assets: [assets[0]])
        let p2 = try MetadataPage(revision: "v1", total: 2, offset: 1, albums: [], assets: [assets[1]])
        precondition(p1.assetBytes + p2.assetBytes == page.assetBytes && p2.albumBytes == 0)
        let empty = try MetadataPage(revision: "e", total: 0, offset: 0, albums: [], assets: [])
        precondition(empty.assetBytes == 0 && empty.albumBytes == 0 && empty.nextOffset == 0)
        precondition((try? MetadataPage(revision: "v", total: 2, offset: 1, albums: albums, assets: [assets[1]])) == nil)
        precondition((try? MetadataPage(revision: "v", total: 1, offset: 0, albums: [], assets: [])) == nil)
        print("METADATA_TEST assets=\(page.assetBytes) albums=\(page.albumBytes) sum=\(page.assetBytes+page.albumBytes) wire=\(wire.count)")
        // Synthetic vector for the receiver's cross-platform regression test.
        print("META_VECTOR " + wire.base64EncodedString())
    }
}
