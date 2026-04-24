//  URLAnalyzer.swift
//  LegitURL
//
//  Created by Chief Hakka on 07/03/2025.
//

import Foundation

struct AnalysisContext {
    let queue: URLQueue

    init(queue: URLQueue = .shared) {
        self.queue = queue
    }

    var offlineCount: Int {
        queue.offlineQueue.count
    }

    var lastOnlineResponseCode: Int? {
        queue.onlineQueue.last?.serverResponseCode
    }

    func offlineURL(at index: Int) -> URLInfo {
        queue.offlineQueue[index]
    }

    func appendOfflineURL(_ urlInfo: URLInfo) {
        queue.offlineQueue.append(urlInfo)
    }

    func replaceOfflineURL(_ urlInfo: URLInfo, at index: Int) {
        queue.offlineQueue[index] = urlInfo
    }

    func markOfflineAnalysisComplete(at index: Int) {
        queue.offlineQueue[index].processed = true
    }

    func markOnlineFetchStarted(at index: Int) {
        queue.offlineQueue[index].processingNow = true
    }

    func markOnlineAnalysisComplete(at index: Int) {
        queue.offlineQueue[index].processedOnline = true
    }

    func markOnlineFetchFailed(for urlInfo: URLInfo) {
        guard let index = offlineIndex(for: urlInfo.id) else { return }
        var updated = queue.offlineQueue[index]
        updated.processedOnline = true
        updated.processingNow = false
        queue.offlineQueue[index] = updated
    }

    func firstUnprocessedOfflineIndex() -> Int? {
        queue.offlineQueue.firstIndex { !$0.processed }
    }

    func firstPendingOnlineIndex() -> Int? {
        queue.offlineQueue.firstIndex { !$0.processedOnline && !$0.processingNow }
    }

    func offlineIndex(for id: UUID) -> Int? {
        queue.offlineQueue.firstIndex { $0.id == id }
    }

    func ensureOnlinePlaceholder(for urlInfo: URLInfo) {
        if !queue.onlineQueue.contains(where: { $0.id == urlInfo.id }) {
            queue.onlineQueue.append(OnlineURLInfo(from: urlInfo))
        }
    }

    func upsertOnlineInfo(_ onlineInfo: OnlineURLInfo) {
        if let onlineIndex = queue.onlineQueue.firstIndex(where: { $0.id == onlineInfo.id }) {
            queue.onlineQueue[onlineIndex] = onlineInfo
        } else {
            queue.onlineQueue.append(onlineInfo)
        }
    }

    func addWarning(to urlID: UUID, warning: SecurityWarning) {
        queue.addWarning(to: urlID, warning: warning)
    }

    func alreadyQueued(coreURL url: String) -> Bool {
        queue.offlineQueue.contains {
            $0.components.coreURL?.lowercased() == url.lowercased()
        }
    }

    func recordMaxHopFailure(maxHop: Int) {
        queue.legitScore.score -= 100
        queue.internalErrorMessages.append("Last is not a 200 code, after \(maxHop) redirects")
    }
}

struct AnalysisEngine {
    private static let MAX_HOP = 7
    private static let liveContext = AnalysisContext()
    private static var analysisStartTime: Date?

    public static var hasManuallyStopped: Bool = false
    public static var hasFinalized: Bool = false

    // MARK: - Public Entry Point
    public static func analyze(urlString: String) async {
        #if DEBUG
        self.analysisStartTime = Date()
        #endif
        AnalysisStateReset.reset()
        //        load user singletn + statics
        UserHeuristicsCache.load()

        let context = liveContext
        let extractedInfo = extractComponents(from: urlString)

        if extractedInfo.warnings.contains(where: { $0.severity == .critical }) {
            context.appendOfflineURL(extractedInfo)
            Finalyzer.finalizeAnalysis()
            return
        }
        context.appendOfflineURL(extractedInfo)

        if shouldStopAnalysis(atIndex: 0, context: context) { return }

        await advanceOfflineQueue(context: context)
    }

    // MARK: - Offline Queue Processing

    private static func advanceOfflineQueue(context: AnalysisContext) async {
        guard !hasManuallyStopped else {
            return
        }

        // Queue-extension guard. Redirect/meta-refresh targets may add work, decoded PQF/Lamai URLs do not.
        guard context.offlineCount < MAX_HOP else {
            if !hasFinalized {
                if context.lastOnlineResponseCode != 200 {
                    context.recordMaxHopFailure(maxHop: MAX_HOP)
                }
                finalizeIfNeeded()
            }
            return
        }

        // Keep draining offline analysis first. Online fetch starts only after every queued URL has offline findings.
        guard let currentIndex = context.firstUnprocessedOfflineIndex() else {
            if hasManuallyStopped {
                return
            }
            await advanceOnlineQueue(context: context)
            return
        }

        if runOfflineAnalysis(at: currentIndex, context: context) {
            await advanceOfflineQueue(context: context)
        }
    }

    private static func runOfflineAnalysis(at index: Int, context: AnalysisContext) -> Bool {
        var urlInfo = context.offlineURL(at: index)
        guard hasManuallyStopped == false else { return false }

        // Check for early exit conditions before processing
        //        if shouldStopAnalysis(atIndex: index) { return false }

        // Run offline analysis: Host analysis
        HostAnalyser.analyze(urlObject: &urlInfo)
        context.replaceOfflineURL(urlInfo, at: index)
        //        if shouldStopAnalysis(atIndex: index) { return false }

        // Run PQF analysis. Decoded URL enqueueing is intentionally not active here yet:
        // redirect and meta-refresh URLs are the only URLs that can extend the queue.
        let _ = PQFAnalyzer.analyze(urlInfo: &urlInfo)
        context.replaceOfflineURL(urlInfo, at: index)
        if shouldStopAnalysis(atIndex: index, context: context) { return false }

        //TODO: Logic should be somehting like, store it, then compare to a redirect from the onlineInfo. If they're the same -> analyze. Otherwise, warn user, and bail this one ? It is hard to tell from offline, what the server reaction will be...
        // Handle loopback/redirect URLs
//        if let newURL = newURL {
//            var infoMessage: String? = ""
//            let (cleanURL, _) = sanitizeAndValidate(newURL, &infoMessage)
//            if let cleanedURL = cleanURL {
//                let newExtractedInfo = extractComponents(from: cleanedURL)
//                URLQueue.shared.offlineQueue.append(newExtractedInfo)
//            }
//        }

        // Mark this URLInfo as processed
        context.markOfflineAnalysisComplete(at: index)
        return true
    }

    // MARK: - Online Queue Processing

    private static func advanceOnlineQueue(context: AnalysisContext) async {
        //        let remaining = URLQueue.shared.offlineQueue.filter { !$0.processedOnline && !$0.processingNow }
        //        print("Remaining URLs: \(remaining.map { $0.components.fullURL ?? "unknown" })")

        guard let currentIndex = context.firstPendingOnlineIndex() else {
            finalizeIfNeeded()
            return
        }

        if shouldStopAnalysis(atIndex: currentIndex, context: context) { return }

        let currentURLInfo = context.offlineURL(at: currentIndex)
        context.markOnlineFetchStarted(at: currentIndex)
        //        print(" Starting online analysis for URL:", currentURLInfo.components.fullURL ?? "unknown")

        context.ensureOnlinePlaceholder(for: currentURLInfo)

        do {
            let getSendTime = Date()
            #if DEBUG
            print("----> Analysis> Get Sent to \(currentURLInfo.components.fullURL ?? "unknown")")
            #endif

            let onlineInfo = try await HTTPGetCoordinator.extractAsync(urlInfo: currentURLInfo)

            #if DEBUG
            let htmlReceiveTime = Date()
            let duration2 = htmlReceiveTime.timeIntervalSince(getSendTime)
            print("----> Analysis> HttpGet time: \(String(format: "%.2f", duration2 * 1000)) ms")
            print("----> Analysis> Http Respond received starting analysis of the body.")
            #endif
            //            print("Finished GET extract for:", currentURLInfo.components.fullURL ?? "unknown")

            guard let index = context.offlineIndex(for: currentURLInfo.id) else {
                //                print("ould not find URLInfo to attach onlineInfo")
                return
            }

            let updatedURLInfo = context.offlineURL(at: index)

            //  Sync the latest onlineInfo into the onlineQueue:
            // - If this URL was already added to the onlineQueue, update its entry.
            // - If it's the first time we're processing this URL online, append it.
            // This ensures onlineQueue always contains the latest async GET results
            // without duplication or outdated versions.
            context.upsertOnlineInfo(onlineInfo)

            context.replaceOfflineURL(updatedURLInfo, at: index)

            let (OnlineAnalysisURLInfo, url) = await HTTPRespAnalyzer.analyze(urlInfo: updatedURLInfo)
            context.replaceOfflineURL(OnlineAnalysisURLInfo, at: index)
            //            print("Online analysis complete for:", OnlineAnalysisURLInfo.components.fullURL ?? "unknown")
            context.markOnlineAnalysisComplete(at: index)

            #if DEBUG
            let duration = Date().timeIntervalSince(htmlReceiveTime)
            if let html = onlineInfo.rawBody {
                let byteCount = html.count
                let sizeInKB = Double(byteCount) / 1024
                let sizeInMB = sizeInKB / 1024
                let scriptExtracted = OnlineAnalysisURLInfo.onlineInfo?.script4daUI.count
                let inline = OnlineAnalysisURLInfo.onlineInfo?.script4daUI.filter { $0.isInline }.count
                let totalInlineScriptSize = OnlineAnalysisURLInfo.onlineInfo?.script4daUI
                    .filter { $0.isInline }
                    .map { $0.size }
                    .reduce(0, +)
                let ext = onlineInfo.script4daUI.filter { !$0.isInline }.count
                print("----> Extracted and analyzed Scripts: \(scriptExtracted ?? 0)", "==>Inline: \(inline ?? 0) total: \(totalInlineScriptSize ?? 0) bytes,\n==>External \(ext)")
                print("----> Analysis> Extracted and analyzed Cookies: \(OnlineAnalysisURLInfo.onlineInfo?.cookiesForUI.count ?? 0)")
                print("----> Analysis> HTML body size: \(String(format: "%.2f", sizeInMB)) MB")

                print("----> Analysis> HTML analysis duration: \(String(format: "%.2f", duration * 1000)) ms")
            }
            #endif

            // Check if any critical finding where found
            if shouldStopAnalysis(atIndex: index, context: context) {
                return
            }
            if let metaRefresh = url {
                await enqueueDiscoveredURL(from: currentURLInfo, discoveredURL: metaRefresh, kind: .metaRefresh, context: context)
            }
            if let finalRedirect = OnlineAnalysisURLInfo.onlineInfo?.finalRedirectURL, url == nil {
                await enqueueDiscoveredURL(from: currentURLInfo, discoveredURL: finalRedirect, kind: .httpRedirect, context: context)
            }

        } catch {
            //            print(" GET request failed for:", currentURLInfo.components.fullURL ?? "unknown")
            let warning = SecurityWarning(
                message: error.localizedDescription + "\nAnalysis is incomplete.",
                severity: .fetchError,
                penalty: PenaltySystem.Penalty.critical,
                url: currentURLInfo.components.coreURL ?? "",
                source: .getError,
                bitFlags: WarningFlags.FETCH_FAILED_TO_CONNECT
            )
            context.addWarning(to: currentURLInfo.id, warning: warning)
            markOnlineFetchFailed(for: currentURLInfo, context: context)
        }

        if !hasFinalized {
            //            print(" Re-entering processOnlineQueue more work...")
            await advanceOnlineQueue(context: context)
        }
    }

    // MARK: - Utility Functions

    private enum DiscoveredURLKind {
        case httpRedirect
        case metaRefresh
    }

    private static func markOnlineFetchFailed(for urlInfo: URLInfo, context: AnalysisContext) {
        context.markOnlineFetchFailed(for: urlInfo)
    }

    private static func sanitizeAndValidate(_ urlString: String, _ infoMessage: inout String?) -> (String?, String?) {
        return CommonTools.sanitizeInputURL(urlString)
    }

    public static func extractComponents(from url: String) -> URLInfo {
        return URLComponentExtractor.extract(url: url)
    }

    public static func shouldStopAnalysis(atIndex index: Int) -> Bool {
        shouldStopAnalysis(atIndex: index, context: liveContext)
    }

    private static func shouldStopAnalysis(atIndex index: Int, context: AnalysisContext) -> Bool {
        let urlInfo = context.offlineURL(at: index)

        if urlInfo.warnings.contains(where: { $0.severity == .critical }) {
            context.markOfflineAnalysisComplete(at: index)
            Finalyzer.finalizeAnalysis()
            hasManuallyStopped = true
            return true

        } else if urlInfo.warnings.contains(where: { $0.severity == .fetchError }) {
            context.markOfflineAnalysisComplete(at: index)
            Finalyzer.finalizeAnalysis()
            hasManuallyStopped = true
            return true
        } /*else if urlInfo.onlineInfo?.serverResponseCode == 200 {*/
        //            return true
        //        }
        return false
    }

    private static func enqueueDiscoveredURL(from currentURLInfo: URLInfo, discoveredURL: String, kind _: DiscoveredURLKind, context: AnalysisContext) async {
        // Only HTTP redirects and HTML meta-refresh targets currently extend the queue.
        // PQF/Lamai decoded URLs are analyzed as findings but deliberately not enqueued yet.
        // guard for race condition
        guard let originalURL = currentURLInfo.components.fullURL else { return }
        if discoveredURL.lowercased() == originalURL.lowercased() {
            return }
        let alreadyQueued = context.alreadyQueued(coreURL: discoveredURL)
        guard !alreadyQueued, context.offlineCount < MAX_HOP else { return }

        var dummy: String? = ""
        let (cleanedDiscoveredURL, _) = sanitizeAndValidate(discoveredURL, &dummy)
        guard let cleanedDiscoveredURL = cleanedDiscoveredURL else { return }

        let newURLInfo = extractComponents(from: cleanedDiscoveredURL)

        //        print("Adding \(kind) URL to offline queue:", cleanedDiscoveredURL)
        context.appendOfflineURL(newURLInfo)

        await advanceOfflineQueue(context: context)
    }

    private static func finalizeIfNeeded() {
        if !hasFinalized {
            hasFinalized = true
            //flush singleton
            UserHeuristicsCache.flush()
            #if DEBUG
            if let beforeFinalyzing = analysisStartTime {
                let duration = Date().timeIntervalSince(beforeFinalyzing)
                print("----> Analysis> Before finalizing: \(String(format: "%.3f", duration)) seconds")
            }
            #endif
            Finalyzer.finalizeAnalysis()
            #if DEBUG
            if let start = analysisStartTime {
                let duration = Date().timeIntervalSince(start)
                print("----> Analysis> End of the pipeline, after generating HTML report, JSON exports, sorting findings, calculating score, computing possible bitFlag\nDuration: \(String(format: "%.3f", duration)) seconds")
            }
            #endif
        }
    }
}
