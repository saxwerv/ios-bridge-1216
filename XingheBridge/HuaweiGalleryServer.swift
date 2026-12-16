import Foundation
import AVFoundation
import Combine
import Network
import Photos
import UniformTypeIdentifiers
import UIKit
import SwiftUI
import Darwin
import os

/// 分布式图库-华为图库服务：本机监听 18080 端口，供华为系统图库浏览相册与照片。
final class HuaweiGalleryServer: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    static let shared = HuaweiGalleryServer()

    @Published private(set) var running: Bool = false
    @Published private(set) var status: String = "未启动"
    @Published private(set) var photoCount: Int = 0
    @Published private(set) var albumCount: Int = 0
    @Published private(set) var authStatus: String = "未授权"
    @Published private(set) var localIP: String = "-"
    @Published private(set) var port: UInt16 = 18080
    @Published private(set) var lastRequest: String = ""
    @Published private(set) var portReleased: Bool = true
    @Published private(set) var metadataShare: GalleryMetadataSession?
    @Published private(set) var localScan: GalleryMetadataSession?
    @Published private(set) var metadataStatus = ""
    private var scanTask: Task<Void, Never>?
    private var shareExpiry: Task<Void, Never>?

    let token: String = "xhbr2026"

    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "Gallery")
    private let lock = NSLock()
    private let contentIndex = GalleryContentIndex()
    private let screenshotOffers = GalleryScreenshotOffers()
    @MainActor private var observingIndexChanges = false
    private let queue = DispatchQueue(label: "com.example.xinghebridge.gallery")
    private let maxHeaderBytes = 32 * 1024
    private let chunkSize = 64 * 1024
    /// 上传体积上限 40 MB
    private let maxUploadBytes = 40 * 1024 * 1024

    private var listener: NWListener?
    private var libraryChanges: GalleryLibraryChanges?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var ipTask: Task<Void, Never>?
    private var starting = false

    // MARK: - 公开 API

    /// 请求相册权限 + 统计数量 + 自动启动 HTTP 服务
    func bootstrap() async {
        _ = await startFeature()
    }

    /// 由 ModuleManager 调用：先请求权限，再启动 18080，并等待 ready。
    func startFeature() async -> Bool {
        let auth = await requestPhotoAuthorization()
        let text = Self.authText(auth)
        setState { self.authStatus = text }
        logger.notice("[XHBR] bootstrap auth=\(text, privacy: .public)")

        await refreshCounts()

        guard auth == .authorized || auth == .limited else {
            await refreshForegroundIndex()
            setState { self.status = "未授权：请在设置中允许访问照片" }
            return false
        }
        if auth == .limited {
            setState { self.status = "仅部分照片，请在设置里改为完全访问" }
        }
        await start()
        for _ in 0..<50 {
            if running { return true }
            if status.hasPrefix("启动失败") || status.hasPrefix("服务异常") {
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return running
    }

    /// 启动 HTTP 服务（已授权的情况下）
    func start() async {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let text = Self.authText(auth)
        setState { self.authStatus = text }
        guard await updateIndexObservation() else {
            await contentIndex.invalidate()
            setState { self.status = "未授权：请先允许访问照片" }
            logger.notice("[XHBR] start skipped auth=\(text, privacy: .public)")
            return
        }

        await contentIndex.startIfNeeded()
        lock.lock()
        let busy = (listener != nil) || starting
        if !busy {
            starting = true
        }
        lock.unlock()
        if busy {
            return
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            lock.lock()
            starting = false
            lock.unlock()
            setState { self.status = "端口无效" }
            logger.error("[XHBR] start failed: invalid port")
            return
        }

        do {
            // 监听所有网卡，允许复用端口，兼容个人热点
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.includePeerToPeer = true

            let newListener = try NWListener(using: params, on: nwPort)
            setState {
                self.portReleased = false
            }
            let changes = GalleryLibraryChanges(screenshotOffers: screenshotOffers)
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self = self, let newListener = newListener else { return }
                switch state {
                case .ready:
                    self.lock.lock()
                    self.starting = false
                    self.lock.unlock()
                    let ip = self.currentIPAddress()
                    self.setState {
                        self.running = true
                        self.portReleased = false
                        self.localIP = ip
                        self.status = Self.runningText()
                    }
                    self.startIPLoop()
                    self.logger.notice("[XHBR] gallery listen port=\(Int(self.port)) ip=\(ip, privacy: .public)")
                case .failed(let error):
                    self.lock.lock()
                    guard self.listener === newListener else {
                        self.lock.unlock()
                        return
                    }
                    self.starting = false
                    self.listener = nil
                    self.libraryChanges = nil
                    self.lock.unlock()
                    changes.stop()
                    self.stopIPLoop()
                    self.setState {
                        self.running = false
                        self.portReleased = true
                        self.status = "服务异常：\(error.localizedDescription)"
                    }
                    self.logger.error("[XHBR] listener failed \(String(describing: error), privacy: .public)")
                case .cancelled:
                    self.lock.lock()
                    self.starting = false
                    self.lock.unlock()
                    self.stopIPLoop()
                    self.setState {
                        self.running = false
                        self.portReleased = true
                    }
                    self.logger.notice("[XHBR] listener cancelled")
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }

            lock.lock()
            listener = newListener
            libraryChanges = changes
            lock.unlock()

            await changes.refreshScreenshotOffers()
            lock.lock()
            guard listener === newListener else {
                lock.unlock()
                return
            }
            newListener.start(queue: queue)
            lock.unlock()
            let ip = currentIPAddress()
            setState { self.localIP = ip }
            logger.notice("[XHBR] gallery starting port=\(Int(nwPort.rawValue)) ip=\(ip, privacy: .public)")
        } catch {
            lock.lock()
            starting = false
            lock.unlock()
            setState {
                self.status = "启动失败：\(error.localizedDescription)"
                self.portReleased = true
            }
            logger.error("[XHBR] gallery start failed \(String(describing: error), privacy: .public)")
        }
    }

    func stop() {
        Task { @MainActor in
            self.setMetadataSharing(false)
            self.cancelLocalScan()
        }
        lock.lock()
        let current = listener
        let changes = libraryChanges
        listener = nil
        libraryChanges = nil
        starting = false
        let open = Array(connections.values)
        connections.removeAll()
        lock.unlock()

        current?.newConnectionHandler = nil
        setState {
            self.portReleased = false
        }
        current?.cancel()
        changes?.stop()
        for connection in open {
            connection.cancel()
        }

        stopIPLoop()
        setState {
            self.running = false
            self.status = "已停止"
            if current == nil {
                self.portReleased = true
            }
        }
        logger.notice("[XHBR] gallery stopped")
    }

    func stopAndWait() async {
        stop()
        await expireScheduledIndexing()
        await MainActor.run {
            GalleryIndexBackground.shared.setNeedsProcessing(false)
        }
        for _ in 0..<60 {
            if portReleased { return }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        setState {
            self.status = "端口 18080 释放超时，请重试"
        }
    }

    // The index observes Photos independently of the LAN listener. A background
    // processing launch may reconcile the local catalog without presenting UI.
    @MainActor private func updateIndexObservation() -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let authorized = status == .authorized || status == .limited
        if authorized != observingIndexChanges {
            if authorized {
                PHPhotoLibrary.shared().register(self)
            } else {
                PHPhotoLibrary.shared().unregisterChangeObserver(self)
            }
            observingIndexChanges = authorized
        }
        return authorized
    }

    func refreshForegroundIndex() async {
        _ = await updateIndexObservation()
        await contentIndex.invalidate()
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { await contentIndex.invalidate() }
    }

    func runScheduledIndexing() async -> Bool {
        guard await updateIndexObservation() else {
            await contentIndex.invalidate()
            return true
        }
        return await contentIndex.runToCompletion()
    }

    func expireScheduledIndexing() async {
        await contentIndex.stop()
    }

    func hasPendingIndexWork() async -> Bool {
        await contentIndex.hasPendingWork()
    }

    /// 重新统计照片/相册数量
    func refreshCounts() async {
        let snapshot = countSnapshot()
        setState {
            self.photoCount = snapshot.photos
            self.albumCount = snapshot.albums
        }
        logger.notice("[XHBR] counts photos=\(snapshot.photos) albums=\(snapshot.albums)")
    }

    /// 当前 Wi-Fi / 热点的 IPv4 地址，取不到返回 "-"
    func currentIPAddress() -> String {
        var firstCandidate: String?
        var wifiCandidate: String?
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let head = pointer else {
            return "-"
        }
        defer { freeifaddrs(pointer) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let entry = current.pointee
            if let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let length = socklen_t(address.pointee.sa_len)
                if getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    var name = ""
                    if let namePointer = entry.ifa_name {
                        name = String(cString: namePointer)
                    }
                    // 跳过回环与自分配地址
                    if !ip.isEmpty, ip != "127.0.0.1", !ip.hasPrefix("169.254.") {
                        if name == "en0" {
                            return ip
                        }
                        if wifiCandidate == nil, name.hasPrefix("en") || name.hasPrefix("bridge") {
                            wifiCandidate = ip
                        }
                        if firstCandidate == nil {
                            firstCandidate = ip
                        }
                    }
                }
            }
            cursor = entry.ifa_next
        }
        return wifiCandidate ?? firstCandidate ?? "-"
    }

    // MARK: - 权限与统计

    private func requestPhotoAuthorization() async -> PHAuthorizationStatus {
        return await withCheckedContinuation { (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func authText(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .authorized:
            return "完全访问"
        case .limited:
            return "仅部分照片"
        case .denied:
            return "已拒绝"
        case .restricted:
            return "受限"
        case .notDetermined:
            return "未决定"
        @unknown default:
            return "未知"
        }
    }

    private static func runningText() -> String {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
            return "运行中 · 仅部分照片，请在设置里改为完全访问"
        }
        return "运行中"
    }

    /// 照片总数 + 非空相册数
    private func countSnapshot() -> (photos: Int, albums: Int) {
        let photos = PHAsset.fetchAssets(with: nil).count
        var albums = 0

        let smart = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
        for index in 0..<smart.count {
            let collection = smart.object(at: index)
            if PHAsset.fetchAssets(in: collection, options: nil).count > 0 {
                albums += 1
            }
        }

        let user = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        for index in 0..<user.count {
            let collection = user.object(at: index)
            if PHAsset.fetchAssets(in: collection, options: nil).count > 0 {
                albums += 1
            }
        }
        return (photos, albums)
    }

    /// 每 5 秒刷新一次 IP，停止服务后自动退出
    private func startIPLoop() {
        stopIPLoop()
        let task = Task { [weak self] in
            while true {
                guard let self = self else { return }
                if Task.isCancelled { return }
                let ip = self.currentIPAddress()
                self.setState {
                    if self.localIP != ip {
                        self.localIP = ip
                    }
                }
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    return
                }
            }
        }
        lock.lock()
        ipTask = task
        lock.unlock()
    }

    private func stopIPLoop() {
        lock.lock()
        let task = ipTask
        ipTask = nil
        lock.unlock()
        task?.cancel()
    }

    /// @Published 统一在主线程写入
    private func setState(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    // MARK: - 连接

    private func handle(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.remove(connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
        logger.notice("[XHBR] connection accepted")

        Task { [weak self] in
            guard let self = self else { return }
            await self.serve(connection)
        }
    }

    private func remove(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        lock.lock()
        connections.removeValue(forKey: id)
        let changes = libraryChanges
        lock.unlock()
        changes?.unsubscribe(id)
    }

    private func serve(_ connection: NWConnection) async {
        defer {
            remove(connection)
            connection.cancel()
        }

        let head: Data
        do {
            head = try await readHead(connection)
        } catch {
            logger.error("[XHBR] read failed \(String(describing: error), privacy: .public)")
            return
        }

        // head 里 `\r\n\r\n` 之后可能已经带上了 body 的前一段，先切开再解析
        guard let headerEnd = head.range(of: Data("\r\n\r\n".utf8)) else {
            _ = await sendJSON(connection, code: 400, object: ["ok": false, "error": "bad request"])
            logger.error("[XHBR] bad request missing header terminator")
            return
        }
        let headerData = Data(head[..<headerEnd.lowerBound])
        let initialBody = Data(head[headerEnd.upperBound...])

        var request: GalleryRequest
        do {
            request = try parseRequest(headerData, initialBody: initialBody)
        } catch {
            _ = await sendJSON(connection, code: 400, object: ["ok": false, "error": "bad request"])
            logger.error("[XHBR] bad request \(String(describing: error), privacy: .public)")
            return
        }

        let code: Int
        if request.method == "POST" && request.route == "/v1/upload" {
            // 上传要先收满 body 再处理
            code = await handleUpload(&request, connection: connection)
        } else {
            code = await respond(request, connection: connection)
        }
        logger.notice("[XHBR] http \(request.displayPath, privacy: .public) -> \(code)")
        setState { self.lastRequest = "\(request.method) \(request.displayPath) -> \(code)" }
        await finish(connection)
        // 留一点时间让 FIN 发出，避免立即 cancel 触发 RST
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    /// 读取请求头，直到 \r\n\r\n 或超过 32KB
    private func readHead(_ connection: NWConnection) async throws -> Data {
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            receiveHead(connection, buffer: Data(), continuation: continuation)
        }
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data, continuation: CheckedContinuation<Data, Error>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                continuation.resume(throwing: GalleryError.server("server released"))
                return
            }
            var combined = buffer
            if let data = data, !data.isEmpty {
                combined.append(data)
            }
            if combined.range(of: Data("\r\n\r\n".utf8)) != nil {
                continuation.resume(returning: combined)
                return
            }
            if combined.count > self.maxHeaderBytes {
                continuation.resume(throwing: GalleryError.badRequest("header too large"))
                return
            }
            if let error = error {
                continuation.resume(throwing: error)
                return
            }
            if isComplete {
                continuation.resume(throwing: GalleryError.badRequest("connection closed"))
                return
            }
            self.receiveHead(connection, buffer: combined, continuation: continuation)
        }
    }

    /// 解析请求头；`initialBody` 是 head 中 `\r\n\r\n` 之后已经读到的 body 字节（GET 为空）
    private func parseRequest(_ head: Data, initialBody: Data = Data()) throws -> GalleryRequest {
        guard let text = String(data: head, encoding: .utf8) else {
            throw GalleryError.badRequest("bad encoding")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw GalleryError.badRequest("empty request")
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            throw GalleryError.badRequest("bad request line")
        }

        let method = parts[0].uppercased()
        var target = String(parts[1])

        // 兼容 http://host:port/path 形式的绝对地址
        if let schemeRange = target.range(of: "://") {
            let rest = target[schemeRange.upperBound...]
            if let slash = rest.firstIndex(of: "/") {
                target = String(rest[slash...])
            } else {
                target = "/"
            }
        }

        var route = target
        var queryText = ""
        if let question = target.firstIndex(of: "?") {
            route = String(target[..<question])
            queryText = String(target[target.index(after: question)...])
        }
        if route.isEmpty {
            route = "/"
        }

        var query: [String: String] = [:]
        for pair in queryText.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = kv.first else { continue }
            let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
            let rawValue = kv.count > 1 ? String(kv[1]) : ""
            let value = rawValue.removingPercentEncoding ?? rawValue
            if !key.isEmpty {
                query[key] = value
            }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = value
            }
        }

        return GalleryRequest(
            method: method,
            displayPath: ["/v1/search", "/v1/metadata"].contains(route) ? route : target,
            route: route,
            query: query,
            headers: headers,
            body: initialBody
        )
    }

    // MARK: - 路由

    private func respond(_ request: GalleryRequest, connection: NWConnection) async -> Int {
        guard request.query["t"] == token else {
            logger.notice("[XHBR] unauthorized \(request.route, privacy: .public)")
            return await sendJSON(connection, code: 401, object: ["ok": false, "error": "unauthorized"])
        }
        guard request.method == "GET" else {
            return await sendJSON(connection, code: 405, object: ["ok": false, "error": "method not allowed"])
        }

        do {
            switch request.route {
            case "/v1/ping":
                return await handlePing(connection)
            case "/v1/revision":
                guard let revision = currentLibraryChanges()?.revision else {
                    return await sendJSON(connection, code: 503, object: ["ok": false])
                }
                return await sendJSON(connection, code: 200, object: ["ok": true, "revision": revision])
            case "/v1/events":
                return await handleEvents(connection)
            case "/v1/screenshot-offers":
                guard currentLibraryChanges() != nil else {
                    return await sendJSON(connection, code: 503, object: ["ok": false])
                }
                do {
                    let snapshot = try await screenshotOffers.available()
                    return await sendJSON(connection, code: 200, object: [
                        "ok": true, "deviceId": snapshot.deviceId, "offers": snapshot.offers.map(\.json)
                    ])
                } catch GalleryScreenshotOffers.AccessError.denied {
                    return await sendJSON(connection, code: 403, object: ["ok": false, "error": "照片访问权限不足"])
                }
            case "/v1/albums":
                return await handleAlbums(connection)
            case "/v1/metadata":
                return try await handleMetadata(connection, query: request.query)
            case "/v1/assets":
                return try await handleAssets(connection, query: request.query)
            case "/v1/search":
                return await handleSearch(connection, query: request.query)
            case "/v1/thumb":
                return try await handleThumb(connection, query: request.query)
            case "/v1/preview":
                return try await handlePreview(connection, query: request.query)
            case "/v1/orig":
                return try await handleOrig(connection, query: request.query, range: request.headers["range"])
            default:
                return await sendJSON(connection, code: 404, object: ["ok": false, "error": "not found"])
            }
        } catch {
            let message = error.localizedDescription
            logger.error("[XHBR] error \(request.route, privacy: .public) \(message, privacy: .public)")
            return await sendJSON(connection, code: 500, object: ["ok": false, "error": message])
        }
    }

    private func currentLibraryChanges() -> GalleryLibraryChanges? {
        lock.lock()
        defer { lock.unlock() }
        return libraryChanges
    }

    func metadataRevision() -> String? { currentLibraryChanges()?.revision }

    @MainActor func setMetadataSharing(_ enabled: Bool) {
        shareExpiry?.cancel()
        metadataShare = nil
        guard enabled && running else { return }
        cancelLocalScan()
        metadataShare = GalleryMetadataSession()
        metadataStatus = "已开启，等待鸿蒙扫码"
        shareExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 1_800_000_000_000) } catch { return }
            self?.metadataShare = nil
        }
    }

    @MainActor func metadataActive(_ session: GalleryMetadataSession, local: Bool) -> Bool {
        running && (local ? localScan : metadataShare) === session
    }

    @MainActor func metadataProgress(_ session: GalleryMetadataSession, local: Bool, status: String) {
        if metadataActive(session, local: local) { metadataStatus = status }
    }

    @MainActor func cancelLocalScan() {
        scanTask?.cancel()
        scanTask = nil
        if localScan != nil { metadataStatus = "已取消本机统计" }
        localScan = nil
    }

    @MainActor func countMetadata() {
        guard running, localScan == nil, metadataShare == nil else { return }
        let session = GalleryMetadataSession()
        localScan = session
        metadataStatus = "正在统计本机可访问的媒体…"
        scanTask = Task { @MainActor in
            defer {
                if self.localScan === session {
                    self.localScan = nil
                    self.scanTask = nil
                }
            }
            do {
                var offset = 0, revision = ""
                while !Task.isCancelled {
                    let page = try await session.next(server: self, offset: offset, revision: revision, local: true)
                    if page.nextOffset == page.total { break }
                    offset = page.nextOffset
                    revision = page.revision
                }
            } catch {
                if self.localScan === session {
                    self.metadataStatus = "图库、权限或服务已变化，统计未完成，请重试"
                }
            }
        }
    }

    private func handleMetadata(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        do {
            guard let session = await MainActor.run(body: { self.metadataShare }) else { throw MetadataFailure.denied }
            let (sealed, version) = try await session.response(server: self, query: query)
            guard await metadataActive(session, local: false) else { throw MetadataFailure.denied }
            guard metadataRevision() == version else { throw MetadataFailure.stale }
            try await sendHead(connection, code: 200, headers: [
                "Content-Type": "application/octet-stream", "Content-Length": String(sealed.count)
            ])
            try await sendBody(connection, sealed)
            return 200
        } catch let error as MetadataFailure {
            return await sendJSON(connection, code: error.rawValue, object: ["ok": false])
        }
    }

    private func handleEvents(_ connection: NWConnection) async -> Int {
        let id = ObjectIdentifier(connection)
        guard let changes = currentLibraryChanges(), let stream = changes.subscribe(id) else {
            return await sendJSON(connection, code: 503, object: ["ok": false])
        }
        defer { changes.unsubscribe(id) }

        do {
            // HTTP/1.1 close-delimited response. Leave the body open until the subscription ends.
            try await sendHead(connection, code: 200, headers: ["Content-Type": "text/event-stream; charset=utf-8"])
            await changes.refreshScreenshotOffers()
            let heartbeat = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                    changes.repeatCurrentRevision(for: id)
                }
            }
            defer { heartbeat.cancel() }

            var lastRevision: String?
            var lastOfferRevision: UInt64 = 0
            for await state in stream {
                var frame = ""
                if state.revision != lastRevision {
                    frame += "event: revision\nid: \(state.revision)\ndata: \(state.revision)\n\n"
                    lastRevision = state.revision
                }
                if state.offerRevision > lastOfferRevision {
                    frame += "event: screenshotOffer\ndata: \(state.offerRevision)\n\n"
                    lastOfferRevision = state.offerRevision
                }
                if frame.isEmpty { frame = ": heartbeat\n\n" }
                try await sendBody(connection, Data(frame.utf8))
            }
        } catch {
            logger.debug("[XHBR] event stream closed: \(error.localizedDescription, privacy: .public)")
        }
        return 200
    }

    private func handlePing(_ connection: NWConnection) async -> Int {
        let snapshot = countSnapshot()
        setState {
            self.photoCount = snapshot.photos
            self.albumCount = snapshot.albums
        }
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "app": "xinghebridge",
            "version": 2,
            "supportsLibraryRevision": true,
            "supportsLibraryEvents": true,
            "supportsContentSearch": true,
            "supportsMetadataSync": true,
            "photos": snapshot.photos,
            "albums": snapshot.albums
        ])
    }

    private func handleAlbums(_ connection: NWConnection) async -> Int {
        let items = albumItems()
        logger.notice("[XHBR] albums total=\(items.count)")
        return await sendJSON(connection, code: 200, object: ["ok": true, "albums": items])
    }

    func albumItems() -> [[String: Any]] {
        var items: [[String: Any]] = []
        items.append([
            "id": "__all__",
            "name": "全部照片",
            "count": PHAsset.fetchAssets(with: nil).count,
            "cover": firstAssetIdentifier(collection: nil)
        ])

        appendMediaAlbum(id: "__images__", name: "图片", type: .image, into: &items)
        appendMediaAlbum(id: "__videos__", name: "视频", type: .video, into: &items)

        var smartEntries: [AlbumEntry] = []
        let smart = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
        for index in 0..<smart.count {
            appendEntry(smart.object(at: index), into: &smartEntries)
        }
        smartEntries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var userEntries: [AlbumEntry] = []
        let user = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        for index in 0..<user.count {
            appendEntry(user.object(at: index), into: &userEntries)
        }
        userEntries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        for entry in smartEntries + userEntries {
            items.append([
                "id": entry.id,
                "name": entry.name,
                "count": entry.count,
                "cover": entry.cover
            ])
        }

        return items
    }

    /// 合成相册：按媒体类型过滤（图片 / 视频）
    private func appendMediaAlbum(id: String, name: String, type: PHAssetMediaType, into items: inout [[String: Any]]) {
        let predicate = NSPredicate(format: "mediaType == %d", type.rawValue)

        let countOptions = PHFetchOptions()
        countOptions.predicate = predicate
        let count = PHAsset.fetchAssets(with: countOptions).count
        guard count > 0 else { return }

        let coverOptions = PHFetchOptions()
        coverOptions.predicate = predicate
        coverOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        coverOptions.fetchLimit = 1
        let cover = PHAsset.fetchAssets(with: coverOptions).firstObject?.localIdentifier ?? ""

        items.append([
            "id": id,
            "name": name,
            "count": count,
            "cover": cover
        ])
    }

    private func appendEntry(_ collection: PHAssetCollection, into list: inout [AlbumEntry]) {
        let count = PHAsset.fetchAssets(in: collection, options: nil).count
        guard count > 0 else { return }
        list.append(AlbumEntry(
            id: collection.localIdentifier,
            name: collection.localizedTitle ?? "未命名",
            count: count,
            cover: firstAssetIdentifier(collection: collection)
        ))
    }

    /// 相册封面：取最新一张的 localIdentifier，只拉 1 条
    private func firstAssetIdentifier(collection: PHAssetCollection?) -> String {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1

        let result: PHFetchResult<PHAsset>
        if let collection = collection {
            result = PHAsset.fetchAssets(in: collection, options: options)
        } else {
            result = PHAsset.fetchAssets(with: options)
        }
        return result.firstObject?.localIdentifier ?? ""
    }

    private func handleAssets(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let albumId = query["album"] ?? "__all__"
        let offset = max(0, Int(query["offset"] ?? "") ?? 0)
        let limit = min(200, max(1, Int(query["limit"] ?? "") ?? 60))

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        // PHFetchOptions 没有 fetchOffset，用 fetchLimit 取到 offset+limit 再自己跳过前 offset 条
        options.fetchLimit = offset + limit

        var total = 0
        let result: PHFetchResult<PHAsset>
        if let mediaType = Self.mediaType(forSyntheticAlbum: albumId) {
            let predicate = NSPredicate(format: "mediaType == %d", mediaType.rawValue)
            let countOptions = PHFetchOptions()
            countOptions.predicate = predicate
            total = PHAsset.fetchAssets(with: countOptions).count
            options.predicate = predicate
            result = PHAsset.fetchAssets(with: options)
        } else if albumId.isEmpty || albumId == "__all__" {
            total = PHAsset.fetchAssets(with: nil).count
            result = PHAsset.fetchAssets(with: options)
        } else {
            let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumId], options: nil)
            guard let collection = collections.firstObject else {
                return await sendJSON(connection, code: 404, object: ["ok": false, "error": "album not found"])
            }
            total = PHAsset.fetchAssets(in: collection, options: nil).count
            result = PHAsset.fetchAssets(in: collection, options: options)
        }

        var assets: [[String: Any]] = []
        let startIndex = min(offset, result.count)
        let endIndex = min(offset + limit, result.count)
        assets.reserveCapacity(max(0, endIndex - startIndex))
        for index in startIndex..<endIndex {
            let asset = result.object(at: index)
            let isVideo = asset.mediaType == .video
            let millis = Int64((asset.creationDate?.timeIntervalSince1970 ?? 0) * 1000)
            let name = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? ""
            assets.append([
                "id": asset.localIdentifier,
                "w": asset.pixelWidth,
                "h": asset.pixelHeight,
                "video": isVideo,
                "dur": isVideo ? asset.duration : 0.0,
                "date": millis,
                "name": name
            ])
        }

        logger.notice("[XHBR] assets album=\(albumId, privacy: .public) offset=\(offset) count=\(assets.count)")
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "total": total,
            "offset": offset,
            "assets": assets
        ])
    }

    private func handleSearch(_ connection: NWConnection, query: [String: String]) async -> Int {
        let keyword = (query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(300, max(1, Int(query["limit"] ?? "") ?? 120))

        let search = GallerySearchQuery(keyword)
        guard !search.isEmpty else {
            return await sendJSON(connection, code: 200, object: [
                "ok": true, "total": 0, "keyword": keyword, "assets": []
            ])
        }

        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else {
            await contentIndex.invalidate()
            return await sendJSON(connection, code: 403, object: ["ok": false, "error": "请在 iPhone 上允许星河桥访问照片"])
        }

        let options = Self.searchOptions(search)
        var response: [String: Any] = ["ok": true, "keyword": keyword]
        var matches: [String: PHAsset] = [:]
        if search.term.isEmpty {
            options.fetchLimit = limit
            let result = PHAsset.fetchAssets(with: options)
            result.enumerateObjects { asset, _, _ in matches[asset.localIdentifier] = asset }
        } else {
            // The content index covers still images. Re-fetch through PhotoKit to apply
            // the current authorization scope and the same filters as filename matches.
            if search.mediaType != "video" {
                let snapshot = await contentIndex.search(search.term)
                response["indexState"] = snapshot.state
                response["indexed"] = snapshot.indexed
                response["indexTotal"] = snapshot.total
                if !snapshot.ids.isEmpty {
                    options.fetchLimit = limit
                    let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(snapshot.ids), options: options)
                    result.enumerateObjects { asset, _, _ in matches[asset.localIdentifier] = asset }
                }
            }
            // Keep the original filename fallback available even while Vision is indexing.
            options.fetchLimit = 4000
            let recent = PHAsset.fetchAssets(with: options)
            var filenameHits = 0
            for i in 0..<recent.count {
                let asset = recent.object(at: i)
                let found = autoreleasepool {
                    PHAssetResource.assetResources(for: asset).first?.originalFilename
                        .localizedCaseInsensitiveContains(search.term) == true
                }
                if found {
                    matches[asset.localIdentifier] = asset
                    filenameHits += 1
                    if filenameHits == limit { break }
                }
            }
        }

        let newest = matches.values.sorted {
            if $0.creationDate == $1.creationDate { return $0.localIdentifier < $1.localIdentifier }
            return ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast)
        }.prefix(limit)
        response["assets"] = newest.map(Self.assetJSON)
        response["total"] = newest.count
        return await sendJSON(connection, code: 200, object: response)
    }

    private static func searchOptions(_ search: GallerySearchQuery) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var filters: [NSPredicate] = []
        if let interval = search.dateInterval {
            filters.append(NSPredicate(format: "creationDate >= %@ AND creationDate < %@",
                                       interval.start as NSDate, interval.end as NSDate))
        }
        if let type = search.mediaType {
            let media: PHAssetMediaType = type == "video" ? .video : .image
            filters.append(NSPredicate(format: "mediaType == %d", media.rawValue))
        }
        if search.screenshots {
            filters.append(NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoScreenshot.rawValue))
        }
        if search.favorites {
            filters.append(NSPredicate(format: "isFavorite == YES"))
        }
        if !filters.isEmpty { options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters) }
        return options
    }

    static func assetJSON(_ asset: PHAsset) -> [String: Any] {
        let isVideo = asset.mediaType == .video
        let millis = Int64((asset.creationDate?.timeIntervalSince1970 ?? 0) * 1000)
        let name = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? ""
        return [
            "id": asset.localIdentifier,
            "w": asset.pixelWidth,
            "h": asset.pixelHeight,
            "video": isVideo,
            "dur": isVideo ? asset.duration : 0.0,
            "date": millis,
            "name": name
        ]
    }

    private static func mediaType(forSyntheticAlbum albumId: String) -> PHAssetMediaType? {
        switch albumId {
        case "__images__":
            return .image
        case "__videos__":
            return .video
        default:
            return nil
        }
    }

    /// 返回可直接播放的视频文件：优先导出成 MP4（ArkUI 的 Video 对 .mov 兼容性差），失败则回退原始文件。
    private func videoFile(asset: PHAsset, resource: PHAssetResource) async throws -> URL {
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("xhbr-video-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: nil)
        let base = sanitizedFileName(asset.localIdentifier)
        let mp4URL = cacheDir.appendingPathComponent("\(base).mp4")

        if FileManager.default.fileExists(atPath: mp4URL.path) {
            return mp4URL
        }

        if let exported = try? await exportMP4(asset: asset, to: mp4URL) {
            logger.notice("[XHBR] video exported mp4 \(exported.lastPathComponent, privacy: .public)")
            return exported
        }

        // 回退：把原始资源写到临时文件
        let ext = (resource.originalFilename as NSString).pathExtension
        let fileName = ext.isEmpty ? base : "\(base).\(ext)"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xhbr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        let fileURL = dir.appendingPathComponent(fileName)
        try await writeResource(resource, to: fileURL)
        logger.notice("[XHBR] video fallback original \(fileName, privacy: .public)")
        return fileURL
    }

    private func exportMP4(asset: PHAsset, to url: URL) async throws -> URL {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current

        let avAsset: AVAsset = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AVAsset, Error>) in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                if let avAsset = avAsset {
                    continuation.resume(returning: avAsset)
                } else {
                    let message = (info?[PHImageErrorKey] as? NSError)?.localizedDescription ?? "av asset unavailable"
                    continuation.resume(throwing: GalleryError.server(message))
                }
            }
        }

        try? FileManager.default.removeItem(at: url)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            guard let session = AVAssetExportSession(asset: avAsset, presetName: AVAssetExportPresetPassthrough) else {
                continuation.resume(throwing: GalleryError.server("export session unavailable"))
                return
            }
            session.outputURL = url
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = true
            session.exportAsynchronously {
                if session.status == .completed {
                    continuation.resume()
                } else {
                    let message = session.error?.localizedDescription ?? "export failed status=\(session.status.rawValue)"
                    continuation.resume(throwing: GalleryError.server(message))
                }
            }
        }
        return url
    }

    private func handleThumb(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        guard let id = query["id"], !id.isEmpty else {
            return await sendJSON(connection, code: 400, object: ["ok": false, "error": "missing id"])
        }
        let size = min(512, max(16, Int(query["size"] ?? "") ?? 256))
        guard let asset = fetchAsset(with: id) else {
            return await sendJSON(connection, code: 404, object: ["ok": false, "error": "asset not found"])
        }

        let startedAt = Date()
        let image = try await requestThumbnail(asset: asset, size: size)
        logger.notice("[XHBR] thumb ready in \(Int(Date().timeIntervalSince(startedAt) * 1000))ms")
        guard let data = image.jpegData(compressionQuality: 0.82) else {
            throw GalleryError.server("jpeg encode failed")
        }
        try await sendHead(connection, code: 200, headers: [
            "Content-Type": "image/jpeg",
            "Content-Length": "\(data.count)"
        ])
        try await sendBody(connection, data)
        return 200
    }

    /// 预览图：按最长边缩放后统一转成「方向已归正」的 JPEG。
    /// 直接用原始 HEIC 时 ArkUI 不认 EXIF 方向，会出现放大后图片倒转的问题。
    private func handlePreview(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        guard let id = query["id"], !id.isEmpty else {
            return await sendJSON(connection, code: 400, object: ["ok": false, "error": "missing id"])
        }
        guard let asset = fetchAsset(with: id) else {
            return await sendJSON(connection, code: 404, object: ["ok": false, "error": "asset not found"])
        }
        if asset.mediaType == .video {
            return try await serveVideo(connection, asset: asset, range: nil)
        }
        let maxSide = min(4096, max(512, Int(query["max"] ?? "") ?? 2048))
        let startedAt = Date()
        let image = try await requestPreviewImage(asset: asset, maxSide: maxSide)
        let costMS = Int(Date().timeIntervalSince(startedAt) * 1000)
        logger.notice("[XHBR] preview image ready in \(costMS)ms size=\(image.size.width)x\(image.size.height)")
        guard let data = image.jpegData(compressionQuality: 0.9) else {
            throw GalleryError.server("jpeg encode failed")
        }
        try await sendHead(connection, code: 200, headers: [
            "Content-Type": "image/jpeg",
            "Content-Length": "\(data.count)"
        ])
        try await sendBody(connection, data)
        return 200
    }

    private func handleOrig(_ connection: NWConnection, query: [String: String], range: String?) async throws -> Int {
        guard let id = query["id"], !id.isEmpty else {
            return await sendJSON(connection, code: 400, object: ["ok": false, "error": "missing id"])
        }
        guard let asset = fetchAsset(with: id) else {
            return await sendJSON(connection, code: 404, object: ["ok": false, "error": "asset not found"])
        }
        if asset.mediaType == .video {
            return try await serveVideo(connection, asset: asset, range: range)
        }
        return try await servePhoto(connection, asset: asset, range: range)
    }

    private func fetchAsset(with identifier: String) -> PHAsset? {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
        return result.firstObject
    }

    // MARK: - 原图与视频

    private func servePhoto(_ connection: NWConnection, asset: PHAsset, range: String?) async throws -> Int {
        let (data, uti) = try await requestImageData(asset: asset)
        // .current may be rendered in a different format from the original resource.
        let mime = uti.flatMap { UTType($0)?.preferredMIMEType } ?? "application/octet-stream"
        return try await sendData(connection, data: data, contentType: mime, range: range)
    }

    private func serveVideo(_ connection: NWConnection, asset: PHAsset, range: String?) async throws -> Int {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .video })
            ?? resources.first(where: { $0.type == .fullSizeVideo })
            ?? resources.first else {
            throw GalleryError.server("video resource missing")
        }

        let fileURL = try await videoFile(asset: asset, resource: resource)
        let contentType = fileURL.pathExtension.lowercased() == "mp4"
            ? "video/mp4"
            : Self.videoContentType(resource.uniformTypeIdentifier)

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let total = (attributes[.size] as? NSNumber)?.int64Value ?? 0

        var start: Int64 = 0
        var end: Int64 = total - 1
        var partial = false
        if let range = range, let parsed = parseRange(range, total: total) {
            start = parsed.start
            end = parsed.end
            partial = true
        }
        let length = max(0, end - start + 1)

        var headers: [String: String] = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Content-Length": "\(length)"
        ]
        if partial {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        try await sendHead(connection, code: partial ? 206 : 200, headers: headers)
        if length > 0 {
            try await streamFile(fileURL, from: start, length: length, to: connection)
        }
        return partial ? 206 : 200
    }

    private func sendData(_ connection: NWConnection, data: Data, contentType: String, range: String?) async throws -> Int {
        let total = Int64(data.count)
        var start: Int64 = 0
        var end: Int64 = total - 1
        var partial = false
        if let range = range, let parsed = parseRange(range, total: total) {
            start = parsed.start
            end = parsed.end
            partial = true
        }
        let length = max(0, end - start + 1)

        var headers: [String: String] = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Content-Length": "\(length)"
        ]
        if partial {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        try await sendHead(connection, code: partial ? 206 : 200, headers: headers)
        if length > 0 {
            let lower = Int(start)
            let upper = Int(end) + 1
            guard lower >= 0, upper <= data.count, lower < upper else {
                return partial ? 206 : 200
            }
            try await sendBody(connection, data.subdata(in: lower..<upper))
        }
        return partial ? 206 : 200
    }

    /// 按 64KB 分块写文件，避免整段读入内存
    private func streamFile(_ url: URL, from offset: Int64, length: Int64, to connection: NWConnection) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if offset > 0 {
            try handle.seek(toOffset: UInt64(offset))
        }
        var remaining = length
        while remaining > 0 {
            let want = Int(min(Int64(chunkSize), remaining))
            let data = try handle.read(upToCount: want) ?? Data()
            if data.isEmpty {
                break
            }
            try await sendBody(connection, data)
            remaining -= Int64(data.count)
        }
    }

    private func parseRange(_ header: String, total: Int64) -> (start: Int64, end: Int64)? {
        let trimmed = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard total > 0, trimmed.hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst("bytes=".count))
        guard let first = spec.split(separator: ",").first else { return nil }
        let parts = first.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)

        if startText.isEmpty {
            // bytes=-N 表示最后 N 字节
            guard let n = Int64(endText), n > 0 else { return nil }
            return (max(0, total - n), total - 1)
        }
        guard let start = Int64(startText), start >= 0, start < total else { return nil }
        var end = total - 1
        if !endText.isEmpty {
            guard let value = Int64(endText) else { return nil }
            end = min(value, total - 1)
        }
        guard end >= start else { return nil }
        return (start, end)
    }

    private func sanitizedFileName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var result = ""
        for scalar in raw.unicodeScalars {
            if allowed.contains(scalar) {
                result.unicodeScalars.append(scalar)
            } else {
                result.append("_")
            }
        }
        return result.isEmpty ? "asset" : String(result.prefix(120))
    }

    private static func videoContentType(_ uti: String) -> String {
        switch uti.lowercased() {
        case "com.apple.quicktime-movie":
            return "video/quicktime"
        case "public.mpeg-4":
            return "video/mp4"
        default:
            return "application/octet-stream"
        }
    }

    // MARK: - PhotoKit 异步桥接

    private func requestThumbnail(asset: PHAsset, size: Int) async throws -> UIImage {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.version = .current

        let target = CGSize(width: CGFloat(size), height: CGFloat(size))
        let gate = OnceFlag()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UIImage, Error>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                if gate.claim() {
                    self.logger.error("[XHBR] thumb timeout after 60s")
                    continuation.resume(throwing: GalleryError.server("iCloud 加载超时"))
                }
            }
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: target,
                contentMode: .aspectFill,
                options: options
            ) { image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                self.logger.notice("[XHBR] thumb callback degraded=\(degraded) hasImage=\(image != nil)")
                if degraded { return }
                guard gate.claim() else { return }
                if let error = info?[PHImageErrorKey] as? NSError {
                    continuation.resume(throwing: error)
                    return
                }
                if info?[PHImageCancelledKey] != nil {
                    continuation.resume(throwing: GalleryError.server("image request cancelled"))
                    return
                }
                if let image = image {
                    continuation.resume(returning: Self.renderUp(image))
                } else {
                    continuation.resume(throwing: GalleryError.server("image unavailable"))
                }
            }
        }
    }

    /// 按最长边缩放取图，并把方向烘焙进像素（imageOrientation = .up）
    private func requestPreviewImage(asset: PHAsset, maxSide: Int) async throws -> UIImage {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.version = .current

        let width = CGFloat(asset.pixelWidth)
        let height = CGFloat(asset.pixelHeight)
        let longest = max(width, height)
        let scale = longest > 0 ? min(1.0, CGFloat(maxSide) / longest) : 1.0
        let target = CGSize(
            width: max(1, (width * scale).rounded()),
            height: max(1, (height * scale).rounded())
        )

        let gate = OnceFlag()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UIImage, Error>) in
            // 兜底：iCloud 下载最慢 60 秒，超时就结束，避免请求一直挂着
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                if gate.claim() {
                    self.logger.error("[XHBR] preview timeout after 60s")
                    continuation.resume(throwing: GalleryError.server("iCloud 加载超时"))
                }
            }
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: target,
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                self.logger.notice("[XHBR] preview callback degraded=\(degraded) hasImage=\(image != nil)")
                // 降级回调只是占位图（iCloud 还没下载完），必须等最终那张
                if degraded { return }
                guard gate.claim() else { return }
                if let error = info?[PHImageErrorKey] as? NSError {
                    continuation.resume(throwing: error)
                    return
                }
                if info?[PHImageCancelledKey] != nil {
                    continuation.resume(throwing: GalleryError.server("preview cancelled"))
                    return
                }
                if let image = image {
                    continuation.resume(returning: Self.renderUp(image))
                } else {
                    continuation.resume(throwing: GalleryError.server("preview unavailable"))
                }
            }
        }
    }

    /// 把 UIImage 的 EXIF 方向烘焙进像素，输出恒为 .up
    private static func renderUp(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up {
            return image
        }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    private func requestImageData(asset: PHAsset) async throws -> (Data, String?) {
        let options = PHImageRequestOptions()
        options.version = .current
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .none

        let gate = OnceFlag()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, String?), Error>) in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, info in
                let info = info ?? [:]
                if let error = info[PHImageErrorKey] as? NSError {
                    if gate.claim() {
                        continuation.resume(throwing: error)
                    }
                    return
                }
                if info[PHImageCancelledKey] != nil {
                    if gate.claim() {
                        continuation.resume(throwing: GalleryError.server("image request cancelled"))
                    }
                    return
                }
                if let data = data, !data.isEmpty {
                    if gate.claim() {
                        continuation.resume(returning: (data, uti))
                    }
                    return
                }
                let degraded = (info[PHImageResultIsDegradedKey] as? Bool) ?? false
                if !degraded {
                    if gate.claim() {
                        continuation.resume(throwing: GalleryError.server("image data unavailable"))
                    }
                }
            }
        }
    }

    private func writeResource(_ resource: PHAssetResource, to url: URL) async throws {
        let gate = OnceFlag()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: nil) { error in
                guard gate.claim() else { return }
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - 上传

    /// POST /v1/upload：校验协议头 → 收满 body → 存进系统相册，响应直接写回连接
    private func handleUpload(_ request: inout GalleryRequest, connection: NWConnection) async -> Int {
        guard request.query["t"] == token else {
            logger.notice("[XHBR] upload unauthorized")
            return await sendJSON(connection, code: 401, object: ["ok": false, "error": "unauthorized"])
        }

        // 不支持 chunked：华为端会带 Content-Length
        if let encoding = request.headers["transfer-encoding"], encoding.lowercased().contains("chunked") {
            logger.notice("[XHBR] upload rejected chunked")
            return await sendJSON(connection, code: 400, object: ["ok": false, "error": "chunked encoding not supported"])
        }

        guard let lengthText = request.headers["content-length"],
              let total = Int(lengthText.trimmingCharacters(in: .whitespaces)),
              total > 0 else {
            logger.notice("[XHBR] upload rejected content-length")
            return await sendJSON(connection, code: 400, object: ["ok": false, "error": "invalid content-length"])
        }
        if total > maxUploadBytes {
            // 直接断开，不再收 body
            logger.notice("[XHBR] upload too large bytes=\(total) limit=\(self.maxUploadBytes)")
            return await sendJSON(connection, code: 413, object: ["ok": false, "error": "payload too large"])
        }

        let name = Self.uploadFileName(request.query["name"] ?? "")
        guard !name.isEmpty else {
            logger.notice("[XHBR] upload rejected name")
            return await sendJSON(connection, code: 400, object: ["ok": false, "error": "missing name"])
        }
        let contentType = request.headers["content-type"] ?? ""
        guard Self.acceptsUploadContentType(request.headers["content-type"]) else {
            logger.notice("[XHBR] upload rejected content-type=\(contentType, privacy: .public)")
            return await sendJSON(connection, code: 400, object: ["ok": false, "error": "unsupported content-type"])
        }

        // 有些客户端会等 100 Continue 再发 body，先回一个空行避免互相等待
        if let expect = request.headers["expect"], expect.lowercased().contains("100-continue") {
            try? await sendBody(connection, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }

        // head 里已经带到的部分也算进 body
        var body = request.body
        if body.count > total {
            body = Data(body.prefix(total))
        }
        if body.count < total {
            do {
                body = try await readBody(connection, initial: body, total: total)
            } catch {
                // body 没收全，连接已不可用，直接断开
                logger.error("[XHBR] upload read failed name=\(name, privacy: .public) \(String(describing: error), privacy: .public)")
                return 400
            }
        }
        guard body.count == total else {
            logger.error("[XHBR] upload incomplete name=\(name, privacy: .public) got=\(body.count) want=\(total)")
            return 400
        }
        request.body = body

        let data = body
        let creationDate = Self.uploadCreationDate(request.query["mtime"])
        var placeholderID: String?
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let gate = OnceFlag()
                PHPhotoLibrary.shared().performChanges({
                    let req = PHAssetCreationRequest.forAsset()
                    let opts = PHAssetResourceCreationOptions()
                    opts.originalFilename = name
                    req.addResource(with: .photo, data: data, options: opts)
                    if let creationDate = creationDate {
                        req.creationDate = creationDate
                    }
                    placeholderID = req.placeholderForCreatedAsset?.localIdentifier
                }, completionHandler: { success, error in
                    guard gate.claim() else { return }
                    if success {
                        continuation.resume()
                    } else if let error = error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(throwing: GalleryError.server("save failed"))
                    }
                })
            }
        } catch {
            let message = error.localizedDescription
            logger.error("[XHBR] upload save failed name=\(name, privacy: .public) \(message, privacy: .public)")
            return await sendJSON(connection, code: 500, object: ["ok": false, "error": message])
        }

        guard let identifier = placeholderID else {
            logger.error("[XHBR] upload missing identifier name=\(name, privacy: .public)")
            return await sendJSON(connection, code: 500, object: ["ok": false, "error": "save failed"])
        }

        logger.notice("[XHBR] upload name=\(name, privacy: .public) bytes=\(data.count) -> ok")
        Task { [weak self] in
            await self?.refreshCounts()
        }
        return await sendJSON(connection, code: 200, object: ["ok": true, "id": identifier, "name": name])
    }

    /// 补读 body：`initial` 是 head 里已经带到的字节，一直读到 `total` 为止
    private func readBody(_ connection: NWConnection, initial: Data, total: Int) async throws -> Data {
        var body = initial
        while body.count < total {
            let remaining = total - body.count
            let part: Data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: min(64 * 1024, remaining)) { data, _, isComplete, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                    } else if let data = data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: GalleryError.badRequest("body incomplete"))
                    } else {
                        continuation.resume(throwing: GalleryError.badRequest("body stalled"))
                    }
                }
            }
            body.append(part)
        }
        return body
    }

    /// 清理上传文件名：去掉路径分隔符与控制字符，保留扩展名
    private static func uploadFileName(_ raw: String) -> String {
        var cleaned = ""
        for scalar in raw.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" {
                cleaned.append("_")
            } else if CharacterSet.controlCharacters.contains(scalar) {
                continue
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        guard !cleaned.isEmpty else { return "" }
        if cleaned.count > 120 {
            let ns = cleaned as NSString
            let ext = ns.pathExtension
            let base = ns.deletingPathExtension
            if ext.isEmpty {
                cleaned = String(base.prefix(120))
            } else {
                let keep = max(1, 120 - ext.count - 1)
                cleaned = String(base.prefix(keep)) + "." + ext
            }
        }
        return cleaned
    }

    /// 只接受图片或二进制流；没带 Content-Type 时按二进制处理
    private static func acceptsUploadContentType(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return true
        }
        let base = raw.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        switch base {
        case "image/jpeg", "image/jpg", "image/png", "image/heic", "image/heif", "application/octet-stream":
            return true
        default:
            return false
        }
    }

    /// mtime 是毫秒时间戳，可选；非法值忽略
    private static func uploadCreationDate(_ raw: String?) -> Date? {
        guard let raw = raw, let milliseconds = Double(raw), milliseconds > 0 else {
            return nil
        }
        let date = Date(timeIntervalSince1970: milliseconds / 1000)
        // 明显不合理的日期交给相册自己决定
        guard date.timeIntervalSince1970 > 0, date <= Date().addingTimeInterval(86_400) else {
            return nil
        }
        return date
    }

    // MARK: - HTTP 输出

    private func sendJSON(_ connection: NWConnection, code: Int, object: [String: Any]) async -> Int {
        do {
            let body = try JSONSerialization.data(withJSONObject: object, options: [])
            try await sendHead(connection, code: code, headers: [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Length": "\(body.count)"
            ])
            try await sendBody(connection, body)
        } catch {
            logger.error("[XHBR] send json failed \(String(describing: error), privacy: .public)")
        }
        return code
    }

    private func sendHead(_ connection: NWConnection, code: Int, headers: [String: String]) async throws {
        var merged = headers
        merged["Connection"] = "close"
        merged["Access-Control-Allow-Origin"] = "*"
        merged["Cache-Control"] = "no-store"

        var text = "HTTP/1.1 \(code) \(Self.reason(code))\r\n"
        for (key, value) in merged.sorted(by: { $0.key < $1.key }) {
            text += "\(key): \(value)\r\n"
        }
        text += "\r\n"
        try await sendBody(connection, Data(text.utf8))
    }

    private func sendBody(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// 发送 FIN，让客户端正常读完再关连接
    private func finish(_ connection: NWConnection) async {
        let gate = OnceFlag()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                if gate.claim() {
                    continuation.resume()
                }
            })
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if gate.claim() {
                    continuation.resume()
                }
            }
        }
    }

    private static func reason(_ code: Int) -> String {
        switch code {
        case 200:
            return "OK"
        case 206:
            return "Partial Content"
        case 400:
            return "Bad Request"
        case 401:
            return "Unauthorized"
        case 403:
            return "Forbidden"
        case 404:
            return "Not Found"
        case 405:
            return "Method Not Allowed"
        case 409:
            return "Conflict"
        case 429:
            return "Too Many Requests"
        case 413:
            return "Payload Too Large"
        case 416:
            return "Range Not Satisfiable"
        case 500:
            return "Internal Server Error"
        case 503:
            return "Service Unavailable"
        default:
            return "OK"
        }
    }
}

// MARK: - 内部类型

/// One observer per listener. Tokens from a restarted listener always differ.
private final class GalleryLibraryChanges: NSObject, PHPhotoLibraryChangeObserver {
    struct StreamState {
        let revision: String
        let offerRevision: UInt64
    }

    private let stateLock = NSLock()
    private let screenshotOffers: GalleryScreenshotOffers
    private var token = UUID().uuidString
    private var offerRevision: UInt64 = 0
    private var subscribers: [ObjectIdentifier: AsyncStream<StreamState>.Continuation] = [:]
    private var stopped = false
    private var assets: PHFetchResult<PHAsset>?
    private var smartAlbums: PHFetchResult<PHAssetCollection>?
    private var userAlbums: PHFetchResult<PHAssetCollection>?

    init(screenshotOffers: GalleryScreenshotOffers) {
        self.screenshotOffers = screenshotOffers
        super.init()
        let library = PHPhotoLibrary.shared()
        library.register(self)
        stateLock.lock()
        assets = PHAsset.fetchAssets(with: nil)
        smartAlbums = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
        userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        stateLock.unlock()
        NotificationCenter.default.addObserver(self, selector: #selector(invalidate(_:)),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    var revision: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return token
    }

    // Both counters travel in each snapshot so bufferingNewest cannot drop an offer hint.
    private var streamState: StreamState { StreamState(revision: token, offerRevision: offerRevision) }

    func subscribe(_ id: ObjectIdentifier) -> AsyncStream<StreamState>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !stopped else { return nil }
        // Register and send the initial snapshot under the same lock as PhotoKit updates.
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            subscribers[id] = continuation
            continuation.yield(streamState)
        }
    }

    func unsubscribe(_ id: ObjectIdentifier) {
        stateLock.lock()
        let continuation = subscribers.removeValue(forKey: id)
        stateLock.unlock()
        continuation?.finish()
    }

    func repeatCurrentRevision(for id: ObjectIdentifier) {
        stateLock.lock()
        defer { stateLock.unlock() }
        subscribers[id]?.yield(streamState)
    }

    // Caller holds stateLock, so a heartbeat or new subscriber cannot publish an older revision.
    private func publishChangeLocked() {
        token = UUID().uuidString
        publishStateLocked()
    }

    private func publishStateLocked() {
        for continuation in subscribers.values {
            continuation.yield(streamState)
        }
    }

    private func publishOfferRevision(_ revision: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !stopped, revision > offerRevision else { return }
        offerRevision = revision
        publishStateLocked()
    }

    func refreshScreenshotOffers(change: PHChange? = nil) async {
        do {
            let snapshot = try await screenshotOffers.reconcile(change: change)
            publishOfferRevision(snapshot.revision)
        } catch GalleryScreenshotOffers.AccessError.denied {
            return
        } catch {
            Logger(subsystem: "com.example.xinghebridge", category: "Gallery")
                .error("Screenshot journal update failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func photoLibraryDidChange(_ change: PHChange) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let assets = assets, let details = change.changeDetails(for: assets) {
            self.assets = details.fetchResultAfterChanges
        }
        if let smartAlbums = smartAlbums, let details = change.changeDetails(for: smartAlbums) {
            self.smartAlbums = details.fetchResultAfterChanges
        }
        if let userAlbums = userAlbums, let details = change.changeDetails(for: userAlbums) {
            self.userAlbums = details.fetchResultAfterChanges
        }
        publishChangeLocked()
        Task { await refreshScreenshotOffers(change: change) }
    }

    @objc private func invalidate(_ notification: Notification) {
        stateLock.lock()
        publishChangeLocked()
        stateLock.unlock()
        Task { await refreshScreenshotOffers() }
    }

    func stop() {
        stateLock.lock()
        stopped = true
        let active = Array(subscribers.values)
        subscribers.removeAll()
        stateLock.unlock()
        for continuation in active { continuation.finish() }
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }
}

private struct GalleryRequest {
    let method: String
    /// Omit search text from the recent-request UI and log.
    let displayPath: String
    /// 不含 query 的路由
    let route: String
    let query: [String: String]
    let headers: [String: String]
    /// 请求体：head 里已带回的部分，上传时由 serve 收满
    var body: Data = Data()
}

private struct AlbumEntry {
    let id: String
    let name: String
    let count: Int
    let cover: String
}

private enum GalleryError: LocalizedError {
    case badRequest(String)
    case notFound(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .badRequest(let message):
            return message
        case .notFound(let message):
            return message
        case .server(let message):
            return message
        }
    }
}

/// 保证 continuation 只恢复一次
private final class OnceFlag {
    private let lock = NSLock()
    private var used = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if used {
            return false
        }
        used = true
        return true
    }
}
