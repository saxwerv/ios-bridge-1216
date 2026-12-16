import Foundation

// From ios-bridge, run:
// swiftc XingheBridge/GallerySearchQuery.swift Tests/GallerySearchQueryTests.swift -o /tmp/gallery-query-tests && /tmp/gallery-query-tests
@main
struct GallerySearchQueryTests {
    static func main() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-01-01T00:10:00+08:00")!

        func parse(_ raw: String) -> GallerySearchQuery {
            GallerySearchQuery(raw, now: now, calendar: calendar)
        }

        let lastMonth = parse("上个月的截图")
        precondition(lastMonth.dateInterval?.start == iso.date(from: "2025-12-01T00:00:00+08:00"))
        precondition(lastMonth.dateInterval?.end == iso.date(from: "2026-01-01T00:00:00+08:00"))
        precondition(lastMonth.screenshots && lastMonth.mediaType == "image" && lastMonth.term.isEmpty)

        let favorites = parse("收藏的视频")
        precondition(favorites.favorites && favorites.mediaType == "video" && favorites.term.isEmpty)

        let combined = parse("上个月的截图里的“订单号”")
        precondition(combined.dateInterval == lastMonth.dateInterval && combined.screenshots && combined.term == "订单号")
        precondition(parse("画面里的“猫”").term == "猫")
        precondition(parse("今天").dateInterval?.start == iso.date(from: "2026-01-01T00:00:00+08:00"))
        precondition(parse("昨天").dateInterval?.end == iso.date(from: "2026-01-01T00:00:00+08:00"))
        precondition(parse("照片里 未支付的订单").term == "未支付的订单")
        let quotedOrder = parse("截图中「订单号」")
        precondition(quotedOrder.screenshots && quotedOrder.term == "订单号")
        precondition(parse("截图中的订单号").term == "订单号")
        let firstOfMarch = iso.date(from: "2024-03-01T00:00:00+08:00")!
        let february = GallerySearchQuery("上月截图", now: firstOfMarch, calendar: calendar)
        precondition(february.screenshots && february.dateInterval?.start == iso.date(from: "2024-02-01T00:00:00+08:00"))
        precondition(february.dateInterval?.end == firstOfMarch)

        for literal in ["IMG_1234.HEIC", "收藏的视频.mp4", "视频号", "视频中心", "照片里程碑",
                        "收藏夹", "上个月报表", "截图说明", "订单号", "猫"] {
            let query = parse(literal)
            precondition(query.term == literal && query.dateInterval == nil && query.mediaType == nil)
            precondition(!query.favorites && !query.screenshots)
        }

        let quoted = parse("「收藏的视频」")
        precondition(parse("「」").isEmpty && parse("   ").isEmpty && parse("“  ”").isEmpty)
        precondition(!favorites.isEmpty && !lastMonth.isEmpty)
        precondition(quoted.term == "收藏的视频" && !quoted.favorites && quoted.mediaType == nil)
        print("Gallery search query tests passed")
    }
}
