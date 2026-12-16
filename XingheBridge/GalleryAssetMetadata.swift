import AVFoundation
import CoreLocation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Optional fields for one authorized asset. Only the metadata endpoint invokes this
/// path. Browsing the ordinary gallery never opens every photo or video.
enum GalleryAssetMetadata {
    private typealias Fields = [String: Any]

    private enum Scan {
        case albums([String])
        case media(Fields)
        case measured(Int, Read<Int64>)
    }

    static func collect(_ asset: PHAsset, includePrivate: Bool) async throws -> [String: Any] {
        try Task.checkCancellation()
        let types = asset.mediaSubtypes
        var fields: Fields = [
            "isFavorite": asset.isFavorite,
            "editState": asset.hasAdjustments ? "adjusted" : "noAdjustments",
            "mediaSubtypes": types.rawValue,
            "playbackStyle": asset.playbackStyle.rawValue,
            "sourceType": asset.sourceType.rawValue,
            "availability": "unknown"
        ]
        if let date = asset.modificationDate, date.timeIntervalSince1970.isFinite {
            fields["modifiedAtMs"] = (date.timeIntervalSince1970 * 1000).rounded(.towardZero)
        }
        if asset.mediaType == .image {
            fields["isScreenshot"] = types.contains(.photoScreenshot)
            fields["isLivePhoto"] = types.contains(.photoLive)
            fields["photoHDR"] = types.contains(.photoHDR)
            fields["isPanorama"] = types.contains(.photoPanorama)
            fields["hasDepthEffect"] = types.contains(.photoDepthEffect)
            fields["isAnimated"] = asset.playbackStyle == .imageAnimated
            fields["isBurstRepresentative"] = asset.representsBurst
            if includePrivate { fields["burstId"] = asset.burstIdentifier }
        } else if asset.mediaType == .video {
            fields["highFrameRate"] = types.contains(.videoHighFrameRate)
            fields["isTimelapse"] = types.contains(.videoTimelapse)
            fields["isCinematic"] = types.contains(.videoCinematic)
        }
        if includePrivate, let location = asset.location {
            let point = location.coordinate
            if CLLocationCoordinate2DIsValid(point), location.horizontalAccuracy >= 0 {
                fields["coordinates"] = ["latitude": point.latitude, "longitude": point.longitude]
            }
            if location.verticalAccuracy >= 0, location.altitude.isFinite {
                fields["altitudeMeters"] = location.altitude
            }
        }

        let resources = PHAssetResource.assetResources(for: asset)
        let original: PHAssetResourceType = asset.mediaType == .video ? .video : .photo
        let primaryIndex = resources.firstIndex { $0.type == original }
        let primary = primaryIndex.map { resources[$0] }
        fields["sourceUTI"] = primary?.uniformTypeIdentifier
        var rows = resources.map { describe($0, includePrivate: includePrivate) }
        // The main resource is already read by the original hash pass. Read each
        // companion only if Photos couldn't supply its size, without buffering it.
        let toMeasure = resources.indices.filter { $0 != primaryIndex && rows[$0]["bytes"] == nil }
        if resources.contains(where: { UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true }) {
            // ProRAW cannot be inferred from a DNG extension alone.
            fields["rawKind"] = "RAW"
        }

        // Each PHImageManager or PHAssetResourceManager callback can stall on
        // protected data. A timeout must not block the remaining page or discard
        // the catalog fields. Interrupting an AsyncStream also unblocks its reader.
        let (results, output) = AsyncStream<Scan>.makeStream()
        let worker = Task.detached(priority: .utility) {
            if includePrivate {
                var albumIDs = Set<String>()
                for type in [PHAssetCollectionType.album, .smartAlbum] {
                    guard !Task.isCancelled else { return }
                    let albums = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: type, options: nil)
                    for i in 0..<albums.count { albumIDs.insert(albums.object(at: i).localIdentifier) }
                }
                output.yield(.albums(albumIDs.sorted()))
            }
            guard !Task.isCancelled else { return }
            if asset.mediaType == .image, let photo = primary {
                output.yield(.media(await readPhoto(photo, includePrivate: includePrivate)))
            } else if asset.mediaType == .video {
                output.yield(.media(await readVideo(asset, includePrivate: includePrivate)))
            } else if asset.mediaType == .image {
                output.yield(.media(["omissions": ["image": "originalUnavailable"]]))
            } else {
                output.yield(.media([:]))
            }
        }
        let sizes = Task.detached(priority: .utility) {
            for index in toMeasure {
                guard !Task.isCancelled else { return }
                output.yield(.measured(index, await countBytes(resources[index])))
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            output.finish()
        }
        defer {
            timeout.cancel()
            worker.cancel()
            sizes.cancel()
            output.finish()
        }
        var received = false
        var pending = Set(toMeasure)
        var omissions: [String: String] = [:]
        for await event in results {
            switch event {
            case .albums(let ids):
                fields["albumIds"] = ids
            case .media(var detail):
                if let missing = detail.removeValue(forKey: "omissions") as? [String: String] {
                    omissions.merge(missing) { _, new in new }
                }
                if asset.mediaType == .image, let index = primaryIndex {
                    rows[index]["availability"] = detail["availability"] ?? "unknown"
                    if let count = detail.removeValue(forKey: "originalImageBytes") { rows[index]["bytes"] = count }
                }
                fields.merge(detail) { _, new in new }
                received = true
            case .measured(let index, let result):
                pending.remove(index)
                switch result {
                case .available(let bytes):
                    rows[index]["bytes"] = bytes
                    rows[index]["availability"] = "local"
                case .unavailable(let why):
                    rows[index]["availability"] = why == "needsDownload" ? why : "unknown"
                    omissions["resources[\(index)].bytes"] = why
                }
            }
            if received && pending.isEmpty { break }
        }
        try Task.checkCancellation()
        if !received { omissions["details"] = "timeout" }
        for index in pending { omissions["resources[\(index)].bytes"] = "timeout" }
        if !omissions.isEmpty { fields["omissions"] = omissions }
        fields["resources"] = rows
        return fields
    }

    private static func describe(_ resource: PHAssetResource, includePrivate: Bool) -> Fields {
        let uti = resource.uniformTypeIdentifier
        var row: Fields = ["role": role(resource.type), "type": resource.type.rawValue, "uti": uti]
        if includePrivate { row["name"] = (resource.originalFilename as NSString).lastPathComponent }
        row["mime"] = UTType(uti)?.preferredMIMEType
        if resource.pixelWidth > 0 { row["w"] = resource.pixelWidth }
        if resource.pixelHeight > 0 { row["h"] = resource.pixelHeight }
        // dataSize is public from iOS 27. Older SDKs cannot name this property.
        #if compiler(>=6.4)
        if #available(iOS 27.0, *), let bytes = resource.dataSize, bytes >= 0 {
            row["bytes"] = bytes
        }
        #endif
        return row
    }

    private static func role(_ type: PHAssetResourceType) -> String {
        if #available(iOS 17.0, *), type == .photoProxy { return "photoProxy" }
        switch type {
        case .photo: return "photo"
        case .video: return "video"
        case .audio: return "audio"
        case .alternatePhoto: return "alternatePhoto"
        case .fullSizePhoto: return "fullSizePhoto"
        case .fullSizeVideo: return "fullSizeVideo"
        case .pairedVideo: return "pairedVideo"
        case .fullSizePairedVideo: return "fullSizePairedVideo"
        case .adjustmentData: return "adjustmentData"
        case .adjustmentBasePhoto: return "adjustmentBasePhoto"
        case .adjustmentBaseVideo: return "adjustmentBaseVideo"
        case .adjustmentBasePairedVideo: return "adjustmentBasePairedVideo"
        default: return "unknown"
        }
    }

    private enum Read<Value> {
        case available(Value)
        case unavailable(String)
    }

    private static func reason(_ error: Error?) -> String {
        guard let error else { return "unavailable" }
        let cause = error as NSError
        if cause.domain == PHPhotosErrorDomain, cause.code == PHPhotosError.Code.networkAccessRequired.rawValue {
            return "needsDownload"
        }
        return "unavailable"
    }

    private static func unavailable(_ key: String, _ reason: String) -> Fields {
        ["availability": reason == "needsDownload" ? reason : "unknown", "omissions": [key: reason]]
    }

    private static func countBytes(_ resource: PHAssetResource) async -> Read<Int64> {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let manager = PHAssetResourceManager.default()
        let (results, output) = AsyncStream<Read<Int64>>.makeStream()
        var count: Int64 = 0
        let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { chunk in
            count += Int64(chunk.count)
        }, completionHandler: { error in
            if let error {
                output.yield(.unavailable(reason(error)))
            } else {
                output.yield(.available(count))
            }
            output.finish()
        })
        for await result in results { return result }
        manager.cancelDataRequest(id)
        return .unavailable("cancelled")
    }

    /// PhotoKit delivers data and completion on one serial queue. Bound memory for
    /// large RAW files. Only a completed .photo stream may supply a file digest.
    private static func readPhoto(_ resource: PHAssetResource, includePrivate: Bool) async -> Fields {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let manager = PHAssetResourceManager.default()
        let (results, output) = AsyncStream<Read<(Data, Bool)>>.makeStream()
        let limit = 32 * 1024 * 1024
        var bytes = Data()
        var truncated = false
        let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { chunk in
            guard !truncated else { return }
            let room = limit - bytes.count
            bytes.append(contentsOf: chunk.prefix(room))
            if chunk.count > room {
                truncated = true
                output.yield(.available((bytes, false)))
                output.finish()
            }
        }, completionHandler: { error in
            guard !truncated else { return }
            if error != nil || bytes.isEmpty {
                output.yield(.unavailable(reason(error)))
            } else {
                output.yield(.available((bytes, true)))
            }
            output.finish()
        })
        for await result in results {
            switch result {
            case .unavailable(let why):
                return unavailable("image", why)
            case .available(let (data, complete)):
                if !complete { manager.cancelDataRequest(id) }
                guard !Task.isCancelled else { return [:] }
                return autoreleasepool { imageFields(data, complete: complete, includePrivate: includePrivate) }
            }
        }
        manager.cancelDataRequest(id)
        return [:]
    }

    private static func imageFields(_ data: Data, complete: Bool, includePrivate: Bool) -> Fields {
        var fields: Fields = ["metadataVersion": "original"]
        if complete {
            fields["availability"] = "local"
            fields["originalImageBytes"] = data.count
            if includePrivate { fields["_originalDigest"] = GalleryDerivedMetadata.fileDigest(data) }
        } else {
            fields["omissions"] = ["image": "partialLargeImage"]
        }
        // Never decode a full-resolution pixel buffer just to read the headers.
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let input: CGImageSource?
        if complete {
            input = CGImageSourceCreateWithData(data as CFData, options)
        } else {
            input = CGImageSourceCreateIncremental(options)
            if let input { CGImageSourceUpdateData(input, data as CFData, false) }
        }
        guard let input, let props = CGImageSourceCopyPropertiesAtIndex(input, 0, options) as? [String: Any] else {
            if complete { fields["omissions"] = ["image": "propertiesUnavailable"] }
            return fields
        }
        if complete {
            let count = CGImageSourceGetCount(input)
            if count > 0 { fields["frameCount"] = count }
            if CGImageSourceCopyAuxiliaryDataInfoAtIndex(input, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
                fields["hasHDRGainMap"] = true
            }
        }
        fields["orientation"] = props[kCGImagePropertyOrientation as String] as? Int
        fields["bitDepth"] = props[kCGImagePropertyDepth as String] as? Int
        fields["colorSpace"] = text(props[kCGImagePropertyProfileName as String])
        fields["colorModel"] = text(props[kCGImagePropertyColorModel as String])
        if let dng = props[kCGImagePropertyDNGDictionary as String] as? Fields {
            let profile = text(dng["ProfileName"])?.lowercased()
            fields["rawKind"] = profile?.contains("apple proraw") == true ? "Apple ProRAW" : "DNG"
        }
        // Do not serialize the ImageIO dictionary. It may contain GPS, MakerNote,
        // embedded binaries, serial numbers, free text and stale location edits.
        guard includePrivate else { return fields }
        if let tiff = props[kCGImagePropertyTIFFDictionary as String] as? Fields {
            fields["make"] = text(tiff[kCGImagePropertyTIFFMake as String])
            fields["model"] = text(tiff[kCGImagePropertyTIFFModel as String])
        }
        if let exif = props[kCGImagePropertyExifDictionary as String] as? Fields {
            fields["lensModel"] = text(exif[kCGImagePropertyExifLensModel as String])
            fields["focalLengthMm"] = number(exif[kCGImagePropertyExifFocalLength as String])
            fields["focalLength35mm"] = number(exif[kCGImagePropertyExifFocalLenIn35mmFilm as String])
            fields["fNumber"] = number(exif[kCGImagePropertyExifFNumber as String])
            fields["exposureSeconds"] = number(exif[kCGImagePropertyExifExposureTime as String])
            let iso = exif[kCGImagePropertyExifISOSpeedRatings as String]
            fields["iso"] = number((iso as? [Any])?.first) ?? number(iso)
            let offset = text(exif[kCGImagePropertyExifOffsetTimeOriginal as String])
            if let stamp = text(exif[kCGImagePropertyExifDateTimeOriginal as String]) {
                fields["capturedAt"] = stamp
                fields["captureOffset"] = offset
                fields["captureSubseconds"] = text(exif[kCGImagePropertyExifSubsecTimeOriginal as String])
            }
        }
        return fields
    }

    private static func number(_ value: Any?) -> Double? {
        guard let n = (value as? NSNumber)?.doubleValue, n.isFinite else { return nil }
        return n
    }

    private static func text(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty, !string.hasPrefix("/"), !string.lowercased().hasPrefix("file:") else { return nil }
        return String(string.prefix(256))
    }

    private static func readVideo(_ asset: PHAsset, includePrivate: Bool) async -> Fields {
        let manager = PHImageManager.default()
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.version = .current
        options.deliveryMode = .highQualityFormat
        let (results, output) = AsyncStream<Read<AVAsset>>.makeStream()
        let id = manager.requestAVAsset(forVideo: asset, options: options) { av, _, info in
            if let av {
                output.yield(.available(av))
            } else {
                let inCloud = info?[PHImageResultIsInCloudKey] as? Bool == true
                let error = info?[PHImageErrorKey] as? Error
                output.yield(.unavailable(inCloud ? "needsDownload" : reason(error)))
            }
            output.finish()
        }
        for await result in results {
            switch result {
            case .unavailable(let why):
                return unavailable("video", why)
            case .available(let av):
                guard !Task.isCancelled else { return [:] }
                return await videoFields(av, includePrivate: includePrivate)
            }
        }
        manager.cancelImageRequest(id)
        return [:]
    }

    // The current video can be an AVComposition, e.g. after a Photos edit.
    // Do not assume AVURLAsset, expose file paths or estimate bytes from bitrate.
    private static func videoFields(_ av: AVAsset, includePrivate: Bool) async -> Fields {
        var fields: Fields = ["metadataVersion": "current", "availability": "local"]
        guard let tracks = try? await av.loadTracks(withMediaType: .video), let track = tracks.first else {
            fields["omissions"] = ["video": "tracksUnavailable"]
            return fields
        }
        if let fps = try? await track.load(.nominalFrameRate), fps.isFinite, fps > 0 {
            fields["nominalFps"] = Double(fps)
        }
        if let bitrate = try? await track.load(.estimatedDataRate), bitrate.isFinite, bitrate > 0 {
            fields["videoBitrateBps"] = Double(bitrate)
        }
        if let t = (try? await track.load(.preferredTransform)) {
            let values = [t.a, t.b, t.c, t.d, t.tx, t.ty].map { Double($0) }
            if values.allSatisfy({ $0.isFinite }) { fields["videoTransform"] = values }
        }
        guard !Task.isCancelled else { return [:] }
        if let formats = try? await track.load(.formatDescriptions), let format = formats.first {
            let code = CMFormatDescriptionGetMediaSubType(format)
            let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
            let codec = String(bytes: bytes, encoding: .ascii) ?? String(code)
            fields["videoCodec"] = codec
            let ext = CMFormatDescriptionGetExtensions(format) as? Fields ?? [:]
            let transfer = text(ext[kCMFormatDescriptionExtension_TransferFunction as String])
            fields["transferFunction"] = transfer
            fields["colorSpace"] = text(ext[kCMFormatDescriptionExtension_ColorPrimaries as String])
            fields["yCbCrMatrix"] = text(ext[kCMFormatDescriptionExtension_YCbCrMatrix as String])
            fields["bitDepth"] = ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int
            let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? Fields
            if ["dvhe", "dvh1", "dva1", "dvav"].contains(codec) || atoms?["dvcC"] != nil || atoms?["dvvC"] != nil {
                fields["hdrFormat"] = "Dolby Vision"
            } else if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                fields["hdrFormat"] = "HLG"
            } else if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                fields["hdrFormat"] = "PQ"
            }
        } else {
            fields["omissions"] = ["video": "formatUnavailable"]
        }
        if let characteristics = (try? await track.load(.mediaCharacteristics)) {
            fields["videoHDR"] = fields["hdrFormat"] != nil || characteristics.contains(.containsHDRVideo)
        }
        guard includePrivate, !Task.isCancelled else { return fields }
        if let items = (try? await av.load(.commonMetadata)) {
            for item in items {
                if item.commonKey == .commonKeyMake {
                    fields["make"] = text(try? await item.load(.stringValue))
                } else if item.commonKey == .commonKeyModel {
                    fields["model"] = text(try? await item.load(.stringValue))
                }
            }
        }
        if let item = (try? await av.load(.creationDate)) {
            if let stamp = (try? await item.load(.dateValue)) {
                fields["capturedAt"] = ISO8601DateFormatter().string(from: stamp)
            } else {
                fields["capturedAt"] = text(try? await item.load(.stringValue))
            }
        }
        return fields
    }
}
