import BackgroundTasks
import Photos
import UIKit
import os

@MainActor
final class GalleryIndexBackground: NSObject {
    static let shared = GalleryIndexBackground()

    private let log = Logger(subsystem: "XingheBridge", category: "GalleryIndex")
    private let identifier = (Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers")
        as? [String])?.first { $0.hasSuffix(".gallery-index") }
    private var needsProcessing = false
    private var workRevision = 0
    private var registered = false
    private var checkingRequest = false
    private var requestGeneration = 0
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private var usedGrace = false
    private var processingTask: BGProcessingTask?
    private var pendingPause: Task<Void, Never>?

    /// Must register the launch handler before didFinishLaunching returns, including on a cold background launch.
    func register() {
        if let identifier {
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                guard let task = task as? BGProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                MainActor.assumeIsolated { self.start(task) }
            }
            if !registered { log.error("Index task registration failed") }
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(leavingForeground), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(leavingForeground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    func setNeedsProcessing(_ pending: Bool) {
        workRevision += 1
        needsProcessing = pending
        if pending {
            ensureRequest()
            if UIApplication.shared.applicationState == .background { beginGraceIfNeeded() }
        } else {
            // A later photo edit starts a new batch, even if the device stayed locked.
            usedGrace = false
            requestGeneration += 1
            checkingRequest = false
            if registered, let identifier {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            }
            endGrace()
        }
    }

    @objc private func leavingForeground() {
        guard needsProcessing else { return }
        beginGraceIfNeeded()
        ensureRequest()
    }

    @objc private func becameActive() {
        pendingPause?.cancel()
        usedGrace = false
        endGrace()
        guard HuaweiGalleryServer.shared.running else { return }
        Task { await HuaweiGalleryServer.shared.refreshForegroundIndex() }
    }

    func canWaitForRetry(after delay: TimeInterval) -> Bool {
        let app = UIApplication.shared
        if app.applicationState == .active { return true }
        // Use short retries inside a grant. Leave minute-long backoffs to the scheduler.
        guard delay <= 15 else { return false }
        if processingTask != nil { return true }
        return grace != .invalid && app.backgroundTimeRemaining > delay + 1
    }

    // A cloud-only photo can keep a previous batch partial. A genuinely new asset or
    // version gets a chance to finish even if the overall pending flag never changed.
    func foundNewPendingAssets() {
        guard needsProcessing, UIApplication.shared.applicationState == .background,
              grace == .invalid, processingTask == nil else { return }
        usedGrace = false
        beginGraceIfNeeded()
    }

    // Keep a single system request across foreground sessions. Replacing it on every
    // photo callback can keep moving its earliest start into the future.
    private func ensureRequest() {
        guard needsProcessing, registered, let identifier, !checkingRequest else { return }
        checkingRequest = true
        let generation = requestGeneration
        Task {
            let requests = await BGTaskScheduler.shared.pendingTaskRequests()
            guard generation == requestGeneration else { return }
            checkingRequest = false
            guard needsProcessing, !requests.contains(where: { $0.identifier == identifier }) else { return }
            submit(identifier, retry: false)
        }
    }

    private func submit(_ identifier: String, retry: Bool) {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        if retry { request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60) }
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log.error("Index task submission failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func beginGraceIfNeeded() {
        guard needsProcessing, !usedGrace, grace == .invalid, processingTask == nil else { return }
        usedGrace = true
        grace = UIApplication.shared.beginBackgroundTask(withName: "Finish photo indexing") { [weak self] in
            guard let self else { return }
            self.log.notice("index_window_expired source=background_grace")
            self.endGrace()
            self.pauseIfOutOfTime()
        }
        let id = grace
        guard id != .invalid else {
            log.notice("index_window_unavailable source=background_grace")
            return
        }
        pendingPause?.cancel()
        log.notice("index_window_started source=background_grace")
        Task {
            guard grace == id, processingTask == nil else { return }
            _ = await HuaweiGalleryServer.shared.runScheduledIndexing()
            if grace == id { endGrace() }
        }
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        let id = grace
        grace = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    @discardableResult
    private func pauseIfOutOfTime() -> Task<Void, Never> {
        pendingPause?.cancel()
        let pause = Task {
            guard !Task.isCancelled, UIApplication.shared.applicationState != .active,
                  processingTask == nil, grace == .invalid else { return }
            await HuaweiGalleryServer.shared.expireScheduledIndexing()
        }
        pendingPause = pause
        return pause
    }

    private func start(_ task: BGProcessingTask) {
        guard processingTask == nil else {
            task.setTaskCompleted(success: false)
            return
        }
        requestGeneration += 1
        checkingRequest = false
        processingTask = task
        pendingPause?.cancel()
        log.notice("index_window_started source=bg_processing")
        needsProcessing = true
        endGrace()
        // Register a successor while the OS is granting us time. A completed index cancels it.
        let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if permission == .authorized || permission == .limited, let identifier {
            submit(identifier, retry: true)
        }
        task.expirationHandler = { [weak self, weak task] in
            Task { @MainActor in
                guard let self, let task, self.processingTask === task else { return }
                self.log.notice("index_window_expired source=bg_processing")
                self.processingTask = nil
                if UIApplication.shared.applicationState != .active, self.grace == .invalid {
                    await self.pauseIfOutOfTime().value
                }
                task.setTaskCompleted(success: false)
            }
        }
        Task {
            guard processingTask === task else { return }
            let completed = await HuaweiGalleryServer.shared.runScheduledIndexing()
            guard processingTask === task else { return }
            if completed {
                // An already reconciled index may finish without publishing a state change.
                // Don't cancel a request issued for a change arriving while we await the actor.
                let revision = workRevision
                let outstanding = await HuaweiGalleryServer.shared.hasPendingIndexWork()
                guard processingTask === task else { return }
                if !outstanding, revision == workRevision { setNeedsProcessing(false) }
            }
            processingTask = nil
            task.setTaskCompleted(success: completed)
        }
    }
}
