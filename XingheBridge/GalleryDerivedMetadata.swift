import CryptoKit
import Foundation
import ImageIO
import Photos
import UIKit
import Vision

/// Only run for an explicit metadata export. A Vision search row mixes OCR, labels
/// and aliases into one normalized string, so it cannot supply structured results.
enum GalleryDerivedMetadata {
    private static let visionQueue = DispatchQueue(label: "xinghe.gallery.export.vision", qos: .utility)
    private enum Missing: String, Error {
        case timeout, networkRequired, noOriginal, unavailable, cancelled, unsupported
    }

    static func collect(_ asset: PHAsset, includePrivate: Bool,
                        originalDigest: [String: Any]? = nil) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard includePrivate else { return ["omissions": ["derived": "notAuthorized"]] }
        var result: [String: Any] = [:]
        var omissions: [String: String] = [:]
        if asset.mediaType == .image {
            let background = await MainActor.run { UIApplication.shared.applicationState != .active }
            do {
                result = try await Request().run(seconds: 6) { job in
                    // Avoid queueing decoded images behind a slow Vision request.
                    visionQueue.async {
                        if job.active { startAnalysis(asset, background: background, job: job) }
                    }
                }
                omissions = result.removeValue(forKey: "omissions") as? [String: String] ?? [:]
            } catch {
                try Task.checkCancellation()
                omissions["imageAnalysis"] = reason(error)
            }
        }
        try Task.checkCancellation()
        do {
            let digest: [String: Any]
            if let originalDigest, asset.mediaType == .image, originalDigest["hashResource"] as? String == "photo" {
                digest = originalDigest
            } else {
                digest = try await Request().run(seconds: 7) { job in
                    startHash(asset, job: job)
                }
            }
            result.merge(digest) { _, new in new }
        } catch {
            try Task.checkCancellation()
            omissions["sha256"] = reason(error)
        }
        try Task.checkCancellation()
        if !omissions.isEmpty { result["omissions"] = omissions }
        return result
    }

    private static func reason(_ error: Error) -> String {
        if let failure = error as? Missing { return failure.rawValue }
        let cause = error as NSError
        if cause.domain == PHPhotosErrorDomain, cause.code == PHPhotosError.Code.networkAccessRequired.rawValue {
            return Missing.networkRequired.rawValue
        }
        return Missing.unavailable.rawValue
    }

    /// Only for complete .photo bytes already loaded for ImageIO. Never hash a prefix.
    static func fileDigest(_ bytes: Data) -> [String: Any] {
        digest(SHA256.hash(data: bytes), count: Int64(bytes.count), resource: "photo")
    }

    private static func digest(_ value: SHA256.Digest, count: Int64, resource: String) -> [String: Any] {
        ["hashResource": resource, "hashedBytes": count,
         "sha256": value.map { String(format: "%02x", $0) }.joined()]
    }

    private static func startHash(_ asset: PHAsset, job: Request) {
        let kind: PHAssetResourceType
        switch asset.mediaType {
        case .image: kind = .photo
        case .video: kind = .video
        default: job.finish(.failure(Missing.unsupported)); return
        }
        guard let source = PHAssetResource.assetResources(for: asset).first(where: { $0.type == kind }) else {
            job.finish(.failure(Missing.noOriginal))
            return
        }
        // PhotoKit serializes both callbacks. Keep only the running digest in memory,
        // including for long videos. The current edit or MP4 export may differ.
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let manager = PHAssetResourceManager.default()
        var hash = SHA256()
        var count: Int64 = 0
        let id = manager.requestData(for: source, options: options, dataReceivedHandler: { data in
            guard job.active else { return }
            hash.update(data: data)
            count += Int64(data.count)
        }, completionHandler: { error in
            guard job.active else { return }
            if let error { job.finish(.failure(error)); return }
            guard count > 0 else { job.finish(.failure(Missing.unavailable)); return }
            job.finish(.success(digest(hash.finalize(), count: count, resource: kind == .video ? "video" : "photo")))
        })
        job.onCancel { manager.cancelDataRequest(id) }
    }

    private static func startAnalysis(_ asset: PHAsset, background: Bool, job: Request) {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        let manager = PHImageManager.default()
        let id = manager.requestImage(for: asset, targetSize: CGSize(width: 1440, height: 1440),
                                      contentMode: .aspectFit, options: options) { image, info in
            guard job.active else { return }
            if info?[PHImageCancelledKey] as? Bool == true { job.finish(.failure(Missing.cancelled)); return }
            let cloud = info?[PHImageResultIsInCloudKey] as? Bool == true
            if cloud && (image == nil || info?[PHImageResultIsDegradedKey] as? Bool == true) {
                job.finish(.failure(Missing.networkRequired))
                return
            }
            if let error = info?[PHImageErrorKey] as? NSError { job.finish(.failure(error)); return }
            if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
            guard let image, let cgImage = image.cgImage else {
                job.finish(.failure(Missing.unavailable))
                return
            }
            visionQueue.async {
                guard job.active else { return }
                let output = autoreleasepool { analyze(image, cgImage, background: background, job: job) }
                job.finish(.success(output))
            }
        }
        job.onCancel { manager.cancelImageRequest(id) }
    }

    private static func analyze(_ image: UIImage, _ pixels: CGImage, background: Bool, job: Request) -> [String: Any] {
        var output: [String: Any] = ["analysisVersion": "current"]
        var omissions: [String: String] = [:]
        if let rgb = rgba(image, width: 32, height: 32), let small = rgba(image, width: 9, height: 8) {
            output["featureRevision"] = "srgb-histogram-3x8-u8-v1"
            output["featureVector"] = histogram(rgb)
            output["perceptualHashAlgorithm"] = "dhash-64-v1"
            output["perceptualHash"] = differenceHash(small)
        } else {
            omissions["imageFeatures"] = "renderFailed"
        }
        job.checkpoint(output, omissions: omissions, pending: ["ocrText", "labels"])
        let ocr = VNRecognizeTextRequest()
        ocr.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        ocr.recognitionLevel = .accurate
        ocr.usesLanguageCorrection = true
        let classification = VNClassifyImageRequest()
        if background {
            classification.usesCPUOnly = true
            ocr.usesCPUOnly = true
        }
        let handler = VNImageRequestHandler(cgImage: pixels, orientation: orientation(image.imageOrientation))
        job.onCancel { classification.cancel(); ocr.cancel() }
        guard job.active else { return [:] }
        do {
            try handler.perform([classification])
            output["classificationRevision"] = classification.revision
            let labels = (classification.results ?? []).filter { $0.confidence >= 0.18 }
            output["labelsTruncated"] = labels.count > 20
            output["labels"] = labels.prefix(20).map { item -> [String: Any] in
                let tokens = GalleryContentText.body(lines: [], labels: [item.identifier])
                    .split(whereSeparator: { $0.isWhitespace })
                let aliases = Set(tokens.filter { token in
                    token.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) }
                }.map(String.init))
                return ["identifier": item.identifier, "confidence": Double(item.confidence),
                        "aliases": aliases.sorted()]
            }
        } catch {
            omissions["labels"] = "classificationFailed"
        }
        job.checkpoint(output, omissions: omissions, pending: ["ocrText"])
        guard job.active else { return [:] }
        do {
            try handler.perform([ocr])
            let rows = ocr.results ?? []
            let text = rows.prefix(120).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            output["ocrRevision"] = ocr.revision
            output["ocrText"] = String(text.prefix(8192))
            output["ocrTruncated"] = rows.count > 120 || text.count > 8192
        } catch {
            omissions["ocrText"] = "recognitionFailed"
        }
        if !omissions.isEmpty { output["omissions"] = omissions }
        return output
    }

    private static func orientation(_ value: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch value {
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

    /// Upright, top-left origin, sRGB, premultiplied on black. No pixels leave this function's caller.
    private static func rgba(_ image: UIImage, width: Int, height: Int) -> [UInt8]? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmap = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let success = bytes.withUnsafeMutableBytes { ptr -> Bool in
            guard let context = CGContext(data: ptr.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space, bitmapInfo: bitmap) else { return false }
            context.interpolationQuality = .high
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            defer { UIGraphicsPopContext() }
            image.draw(in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return true
        }
        return success ? bytes : nil
    }

    /// 8 bins per channel in R,G,B order. Quantize each proportion to 0...255.
    private static func histogram(_ pixels: [UInt8]) -> [Int] {
        var bins = [Int](repeating: 0, count: 24)
        for p in stride(from: 0, to: pixels.count, by: 4) {
            for c in 0..<3 { bins[c * 8 + Int(pixels[p + c] >> 5)] += 1 }
        }
        let count = pixels.count / 4
        return bins.map { ($0 * 255 + count / 2) / count }
    }

    /// Greyscale dHash, row-major, most significant bit first, left > right.
    private static func differenceHash(_ pixels: [UInt8]) -> String {
        func luma(_ pos: Int) -> Int {
            let p = pos * 4
            return Int(pixels[p]) * 299 + Int(pixels[p + 1]) * 587 + Int(pixels[p + 2]) * 114
        }
        var bits: UInt64 = 0
        for row in 0..<8 {
            for col in 0..<8 {
                let pos = row * 9 + col
                bits = (bits << 1) | (luma(pos) > luma(pos + 1) ? 1 : 0)
            }
        }
        return String(format: "%016llx", bits)
    }

    /// Resume exactly once, even if cancellation precedes the PhotoKit request ID
    /// or the system never calls the completion handler. No task group waits for Vision.
    private final class Request: @unchecked Sendable {
        typealias Payload = [String: Any]
        private let lock = NSLock()
        private var done = false
        private var aborted = false
        private var continuation: CheckedContinuation<Payload, Error>?
        private var cancellations: [() -> Void] = []
        private var partial: Payload?

        var active: Bool { lock.withLock { !done } }

        /// A slow OCR request should not erase an already computed hash or labels.
        func checkpoint(_ value: Payload, omissions: [String: String], pending: [String]) {
            var snapshot = value
            var missing = omissions
            for field in pending { missing[field] = Missing.timeout.rawValue }
            snapshot["omissions"] = missing
            lock.withLock { if !done { partial = snapshot } }
        }

        func run(seconds: Int, start: @escaping (Request) -> Void) async throws -> Payload {
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { waiter in
                    let accepted = lock.withLock { () -> Bool in
                        guard !done else { return false }
                        continuation = waiter
                        return true
                    }
                    guard accepted else { waiter.resume(throwing: CancellationError()); return }
                    let queue = DispatchQueue.global(qos: .utility)
                    queue.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                        guard let self else { return }
                        let snapshot = self.lock.withLock { self.partial }
                        if let snapshot { self.finish(.success(snapshot), abort: true) }
                        else { self.finish(.failure(Missing.timeout), abort: true) }
                    }
                    queue.async { if self.active { start(self) } }
                }
            }, onCancel: { self.finish(.failure(CancellationError()), abort: true) })
        }

        func onCancel(_ action: @escaping () -> Void) {
            let invoke = lock.withLock { () -> Bool in
                if !done { cancellations.append(action) }
                return aborted
            }
            if invoke { action() }
        }

        func finish(_ result: Result<Payload, Error>, abort: Bool = false) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            aborted = abort
            let waiter = continuation
            continuation = nil
            partial = nil
            let actions = cancellations
            cancellations.removeAll()
            lock.unlock()
            waiter?.resume(with: result)
            if abort { actions.forEach { $0() } }
        }
    }
}
