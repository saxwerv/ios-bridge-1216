import Foundation

/// Leading filter phrases can be joined with “的” or whitespace. Once free
/// text starts, keep the remainder together for filename, OCR and label search.
struct GallerySearchQuery {
    let term: String
    let dateInterval: DateInterval?
    let mediaType: String?
    let screenshots: Bool
    let favorites: Bool

    var isEmpty: Bool {
        term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && dateInterval == nil
            && mediaType == nil && !screenshots && !favorites
    }

    private enum Filter {
        case date(Calendar.Component, Int)
        case image, video, screenshot, favorite, content
    }

    private static let words: [(String, Filter)] = [
        ("上个月", .date(.month, -1)), ("上月", .date(.month, -1)),
        ("这个月", .date(.month, 0)), ("本月", .date(.month, 0)),
        ("上周", .date(.weekOfYear, -1)), ("本周", .date(.weekOfYear, 0)),
        ("昨天", .date(.day, -1)), ("今天", .date(.day, 0)),
        ("去年", .date(.year, -1)), ("今年", .date(.year, 0)),
        ("截屏", .screenshot), ("截图", .screenshot),
        ("照片", .image), ("图片", .image), ("视频", .video),
        ("收藏", .favorite), ("画面", .content)
    ]

    init(_ raw: String, now: Date = Date(), calendar: Calendar = .current) {
        var tail = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var interval: DateInterval?
        var media: String?
        var screenshot = false
        var favorite = false

        // A filename such as “收藏的视频.mp4” must survive tokenization.
        let ext = (tail as NSString).pathExtension
        let isFilename = (1...5).contains(ext.count)
            && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            && !tail.contains(where: { $0.isWhitespace })
        if !isFilename {
            parse: while let (word, filter) = Self.words.first(where: { tail.hasPrefix($0.0) }),
                         let remainder = Self.remainder(after: word, in: tail) {
                let separator = tail.dropFirst(word.count)
                var startsContent = separator.hasPrefix("里") || separator.hasPrefix("中")
                switch filter {
                case let .date(unit, offset):
                    guard interval == nil, let base = calendar.dateInterval(of: unit, for: now),
                          let start = calendar.date(byAdding: unit, value: offset, to: base.start)
                    else { break parse }
                    interval = calendar.dateInterval(of: unit, for: start)
                case .image:
                    guard media != "video" else { break parse }
                    media = "image"
                case .video:
                    guard media != "image" else { break parse }
                    media = "video"
                case .screenshot:
                    guard media != "video" else { break parse }
                    media = "image"
                    screenshot = true
                case .favorite: favorite = true
                case .content:
                    guard !remainder.isEmpty else { break parse }
                    startsContent = true
                }
                tail = remainder
                if startsContent { break }
            }
        }
        term = Self.unquote(tail)
        dateInterval = interval
        mediaType = media
        screenshots = screenshot
        favorites = favorite
    }

    private static func remainder(after word: String, in text: String) -> String? {
        let suffix = text.dropFirst(word.count)
        if suffix.isEmpty { return "" }
        if suffix.first?.isWhitespace == true {
            return suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for separator in ["里的", "中的", "的"] where suffix.hasPrefix(separator) {
            return suffix.dropFirst(separator.count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if suffix.first == "里" || suffix.first == "中" {
            let remaining = suffix.dropFirst()
            if let next = remaining.first, next.isWhitespace || quotePairs[next] != nil {
                return remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Also accept common adjacent filters such as “上月截图”.
        return words.contains(where: { suffix == $0.0 }) ? String(suffix) : nil
    }

    private static let quotePairs: [Character: Character] = ["“": "”", "「": "」", "『": "』", "\"": "\""]

    private static func unquote(_ text: String) -> String {
        guard text.count >= 2, let first = text.first, let last = text.last else { return text }
        return quotePairs[first] == last ? String(text.dropFirst().dropLast()) : text
    }
}
