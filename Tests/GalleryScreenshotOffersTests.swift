import Foundation

@main
struct GalleryScreenshotOffersTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var journal = GalleryScreenshotJournal(activatedAt: now)
        func offer(_ id: String) -> GalleryScreenshotJournal.Offer? {
            GalleryScreenshotJournal.Offer(assetId: id, name: "\(id).png")
        }
        func observe(_ ids: [String], limited: Bool = false) -> Bool {
            journal.reconcile(orderedIDs: ids, limited: limited, at: now, makeOffer: offer)
        }

        precondition(observe(["old"]))
        precondition(journal.offers.isEmpty && journal.revision == 0)
        precondition(observe(["imported", "old", "captured"]))
        precondition(journal.offers.map(\.assetId) == ["imported", "captured"])
        precondition(!observe(["imported", "old", "captured"]))

        let encoded = try PropertyListEncoder().encode(journal)
        let identity = journal.deviceId
        journal = try PropertyListDecoder().decode(GalleryScreenshotJournal.self, from: encoded)
        precondition(journal.deviceId == identity && journal.revision == 1)
        precondition(observe(["imported", "old", "captured", "offline"]))
        precondition(journal.offers.map(\.assetId) == ["imported", "captured", "offline"])

        precondition(observe(["captured"], limited: true))
        precondition(journal.offers.map(\.assetId) == ["captured"])
        precondition(observe(["old", "imported", "captured", "offline", "newly-visible"]))
        precondition(journal.offers.map(\.assetId) == ["captured"])

        let burst = (0..<200).map { "shot-\($0)" }
        precondition(observe(burst))
        let retained = Array(burst.suffix(GalleryScreenshotJournal.capacity))
        precondition(journal.offers.map(\.assetId) == retained)
        precondition(journal.offers.last?.json == ["id": "shot-199", "assetId": "shot-199", "name": "shot-199.png"])
        precondition(!observe(burst))
        precondition(observe(Array(burst.dropLast())))
        precondition(journal.offers.map(\.assetId) == Array(retained.dropLast()))
        print("Gallery screenshot offer tests passed")
    }
}
