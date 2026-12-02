import Foundation
import AppKit
import Combine
import CryptoKit

nonisolated enum ThumbnailCacheSizing {
    static func quantizedSize(from size: CGSize) -> CGSize {
        CGSize(
            width: CGFloat(max(1, Int(size.width.rounded()))),
            height: CGFloat(max(1, Int(size.height.rounded())))
        )
    }

    static func sizePart(from size: CGSize) -> String {
        let quantized = quantizedSize(from: size)
        return "\(Int(quantized.width))x\(Int(quantized.height))"
    }
}

@MainActor
class CacheManager: ObservableObject {
    static let shared = CacheManager()

    // MARK: - Configuration

    private let maxMemoryCacheSize = 200 // thumbnails
    private let maxDiskCacheSize = 1_000 // thumbnails
    private let cacheValidityDays = 30 // Auto-cleanup after 30 days
    private let maxDiskCacheSizeMB = 100 // Max 100MB on disk
    private let maxQueuedDiskWriteCount = 64
    private let maxQueuedDiskIOCount = 64

    // MARK: - Cache Storage

    // Memory caches (cleared on app quit)
    private let memoryImageCache = NSCache<NSString, NSImage>()
    private var memoryCacheKeys = Set<String>()

    // Disk cache directory
    private let diskIOQueue: OperationQueue
    private nonisolated let diskCacheURL: URL
    private var cacheGeneration: UInt64 = 0
    var currentGeneration: UInt64 { cacheGeneration }

    private struct MaintenanceTask {
        let token: UUID
        let task: Task<Void, Never>
    }

    // File modification tracking
    private var fileModificationDates: [String: Date] = [:]
    private var modificationDatesSaveTask: MaintenanceTask?
    private var cleanupTask: MaintenanceTask?

    // MARK: - Initialization

    init(diskCacheURL: URL? = nil, diskIOQueue: OperationQueue = OperationQueue()) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.diskCacheURL = diskCacheURL ?? caches.appendingPathComponent("eucaly/Thumbnails", isDirectory: true)
        self.diskIOQueue = diskIOQueue
        memoryImageCache.countLimit = maxMemoryCacheSize
        memoryImageCache.totalCostLimit = 96 * 1024 * 1024
        diskIOQueue.name = "eucaly.thumbnail-disk-io"
        diskIOQueue.qualityOfService = .utility
        diskIOQueue.maxConcurrentOperationCount = 1
        createCacheDirectory()
        loadFileModificationDates()
        cleanupOldCaches(debounce: false)
    }

    private func createCacheDirectory() {
        let url = diskCacheURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    // MARK: - Thumbnail Caching (Images, Videos, PDFs)

    /// Async variant that avoids disk decode work on the main actor.
    func getCachedThumbnailAsync(for url: URL, type: ThumbnailType, pageIndex: Int? = nil,
                                 size: CGSize? = nil, sourceRevision: ThumbnailSourceRevision? = nil) async -> NSImage? {
        let cacheKey = makeCacheKey(url: url, type: type, pageIndex: pageIndex, size: size, sourceRevision: sourceRevision)
        let generation = cacheGeneration
        let freshness = await thumbnailFreshness(url: url, cacheKey: cacheKey, sourceRevision: sourceRevision)
        guard generation == cacheGeneration else { return nil }

        switch freshness {
        case .modified:
            invalidateThumbnail(for: url, type: type, pageIndex: pageIndex, size: size, sourceRevision: sourceRevision)
            return nil
        case .unverifiable:
            return nil
        case .fresh:
            break
        }

        if let cached = memoryImageCache.object(forKey: cacheKey as NSString) {
            return cached
        }

        let fileURL = diskCacheURL.appendingPathComponent(cacheKey)
        guard diskIOQueue.operationCount < maxQueuedDiskIOCount else {
            return nil
        }

        let diskImage: NSImage? = await performOnDiskIOQueue {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            return NSImage(contentsOf: fileURL)
        }
        guard generation == cacheGeneration else { return nil }

        if let diskImage {
            cacheInMemory(image: diskImage, key: cacheKey)
        }
        return diskImage
    }

    /// Cache a thumbnail when PNG encoding has already been done off the main actor.
    func cacheThumbnail(
        _ image: NSImage,
        pngData: Data,
        for url: URL,
        type: ThumbnailType,
        pageIndex: Int? = nil,
        size: CGSize? = nil,
        sourceModificationDate: Date? = nil,
        sourceRevision: ThumbnailSourceRevision? = nil
    ) {
        let cacheKey = makeCacheKey(url: url, type: type, pageIndex: pageIndex, size: size, sourceRevision: sourceRevision)

        if let modDate = sourceRevision?.modificationDate ?? sourceModificationDate ?? fileModificationDate(url: url) {
            fileModificationDates[cacheKey] = modDate
            scheduleSaveFileModificationDates()
        }

        cacheInMemory(image: image, key: cacheKey)

        let url = diskCacheURL
        scheduleDiskWrite(cacheKey: cacheKey, pngData: pngData, diskURL: url)
        cleanupOldCaches(debounce: true)
    }

    /// Invalidate thumbnail when file changes
    func invalidateThumbnail(for url: URL, type: ThumbnailType, pageIndex: Int? = nil,
                             size: CGSize? = nil, sourceRevision: ThumbnailSourceRevision? = nil) {
        let cacheKey = makeCacheKey(url: url, type: type, pageIndex: pageIndex, size: size, sourceRevision: sourceRevision)
        memoryImageCache.removeObject(forKey: cacheKey as NSString)
        memoryCacheKeys.remove(cacheKey)
        fileModificationDates.removeValue(forKey: cacheKey)
        scheduleSaveFileModificationDates()

        let diskURL = diskCacheURL
        diskIOQueue.addOperation { [cacheKey] in
            try? FileManager.default.removeItem(at: diskURL.appendingPathComponent(cacheKey))
        }
    }

    // MARK: - Private Helpers

    enum ThumbnailType: String {
        case image, video, pdf
    }

    private func makeCacheKey(url: URL, type: ThumbnailType, pageIndex: Int?, size: CGSize?,
                              sourceRevision: ThumbnailSourceRevision?) -> String {
        let standardizedPath = url.standardizedFileURL.path
        let pagePart = pageIndex.map(String.init) ?? "-"
        let sizePart = size.map { ThumbnailCacheSizing.sizePart(from: $0) } ?? "auto"
        let rawKey: String
        if type == .pdf {
            rawKey = "pdf-aspect-v2|\(type.rawValue)|\(standardizedPath)|\(pagePart)|\(sizePart)"
        } else {
            rawKey = "\(type.rawValue)|\(standardizedPath)|\(pagePart)|\(sizePart)"
        }
        // Revision-aware media callers cannot reuse an old file's pixels after
        // an atomic replacement that preserves its date and length. Existing
        // PDF/general callers retain their original keys and date validation.
        let revisionKey = sourceRevision.map { "|media-source-v1|\($0.cacheKeyPart)" } ?? ""
        let digest = SHA256.hash(data: Data((rawKey + revisionKey).utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        return "\(type.rawValue)_\(hash).png"
    }

    private func cacheInMemory(image: NSImage, key: String) {
        memoryImageCache.setObject(image, forKey: key as NSString, cost: memoryCost(for: image))
        memoryCacheKeys.insert(key)
    }

    private func memoryCost(for image: NSImage) -> Int {
        let representationCost = image.representations.reduce(0) { total, representation in
            total + max(1, representation.pixelsWide) * max(1, representation.pixelsHigh) * 4
        }
        if representationCost > 0 {
            return representationCost
        }

        return max(1, Int(image.size.width.rounded(.up)))
            * max(1, Int(image.size.height.rounded(.up)))
            * 4
    }

    // MARK: - File Modification Tracking

    private func fileModificationDate(url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    private enum ThumbnailFreshness {
        case fresh
        case modified
        case unverifiable
    }

    private func thumbnailFreshness(url: URL, cacheKey: String,
                                    sourceRevision: ThumbnailSourceRevision?) async -> ThumbnailFreshness {
#if DEBUG
        if treatFreshnessAsUnverifiableForTests {
            return .unverifiable
        }
#endif
        guard let cachedDate = fileModificationDates[cacheKey] else {
            return .unverifiable
        }
        guard diskIOQueue.operationCount < maxQueuedDiskIOCount else {
            return .unverifiable
        }
        if let sourceRevision {
            let current = await performOnDiskIOQueue { ThumbnailSourceRevision.current(for: url) }
            guard let current, current == sourceRevision else { return .modified }
            return current.modificationDate == cachedDate ? .fresh : .modified
        }
        let path = url.path
        let currentDate: Date? = await performOnDiskIOQueue {
            try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        }
        guard let currentDate else { return .modified }
        return currentDate == cachedDate ? .fresh : .modified
    }

#if DEBUG
    var treatFreshnessAsUnverifiableForTests = false
    var didEnqueueDiskReadForTests: (() -> Void)?
    var cleanupTaskForTests: Task<Void, Never>? { cleanupTask?.task }
    var modificationDatesSaveTaskForTests: Task<Void, Never>? { modificationDatesSaveTask?.task }
    var hasActiveCleanupTaskForTests: Bool { cleanupTask != nil }
    var hasActiveModificationDatesSaveTaskForTests: Bool { modificationDatesSaveTask != nil }

    func waitForDiskIOForTests() async {
        await cleanupTask?.task.value
        await withCheckedContinuation { continuation in
            diskIOQueue.addBarrierBlock { continuation.resume() }
        }
    }
#endif

    private func loadFileModificationDates() {
        let url = diskCacheURL.appendingPathComponent("modification_dates.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data) else {
            return
        }
        fileModificationDates = decoded
    }

    private func scheduleSaveFileModificationDates() {
        modificationDatesSaveTask?.task.cancel()
        let token = UUID()
        let snapshot = fileModificationDates
        let outputURL = diskCacheURL.appendingPathComponent("modification_dates.json")
        let generation = cacheGeneration

        let task = Task { [weak self] in
            defer {
                if let self, self.modificationDatesSaveTask?.token == token {
                    self.modificationDatesSaveTask = nil
                }
            }
            try? await Task.sleep(nanoseconds: 300_000_000) // debounce bursts
            guard let self, !Task.isCancelled, generation == self.cacheGeneration else { return }
            self.diskIOQueue.addOperation {
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                try? data.write(to: outputURL, options: .atomic)
            }
        }
        modificationDatesSaveTask = MaintenanceTask(token: token, task: task)
    }

    // MARK: - Cleanup

    /// Clean up old caches on app launch
    private func cleanupOldCaches(debounce: Bool) {
        guard cleanupTask == nil else {
            return
        }

        let token = UUID()
        let url = diskCacheURL
        let days = cacheValidityDays
        let maxMB = maxDiskCacheSizeMB
        let maxFiles = maxDiskCacheSize
        let generation = cacheGeneration

        let task = Task { [weak self] in
            defer {
                if let self, self.cleanupTask?.token == token {
                    self.cleanupTask = nil
                }
            }
            if debounce {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
            }
            guard let self, !Task.isCancelled, generation == self.cacheGeneration else { return }

            let remainingCacheKeys: Set<String>? = if self.diskIOQueue.operationCount < self.maxQueuedDiskIOCount {
                await self.performOnDiskIOQueue {
                    Self.performCleanupSync(diskURL: url, days: days, maxMB: maxMB, maxFiles: maxFiles)
                }
            } else {
                nil
            }

            guard !Task.isCancelled, generation == self.cacheGeneration else { return }

            if let remainingCacheKeys {
                self.pruneModificationDates(keeping: remainingCacheKeys)
            }
        }
        cleanupTask = MaintenanceTask(token: token, task: task)
    }

    static nonisolated func performCleanupSync(diskURL: URL, days: Int, maxMB: Int, maxFiles: Int) -> Set<String>? {
        let fileManager = FileManager.default
        guard let allFiles = try? fileManager.contentsOfDirectory(
            at: diskURL,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey]
        ) else { return nil }

        let files = allFiles.filter { $0.lastPathComponent != "modification_dates.json" }

        let cutoffDate = Calendar.current.date(byAdding: .day, value: -days, to: Date())!
        var fileSizes: [URL: Int64] = [:]
        var fileDates: [URL: Date] = [:]
        var filesToDelete = Set<URL>()

        for file in files {
            guard let attrs = try? fileManager.attributesOfItem(atPath: file.path),
                  let size = attrs[.size] as? Int64 else {
                continue
            }
            let modifiedDate = attrs[.modificationDate] as? Date
            let creationDate = attrs[.creationDate] as? Date
            let effectiveDate = modifiedDate ?? creationDate ?? .distantPast

            fileSizes[file] = size
            fileDates[file] = effectiveDate

            // Delete files older than cutoff date
            if effectiveDate < cutoffDate {
                filesToDelete.insert(file)
            }
        }

        // Age, size and count are successive constraints on the same survivors.
        // Expired entries must not consume either budget a second time.
        let survivors = files.filter { !filesToDelete.contains($0) }.sorted {
            (fileDates[$0] ?? .distantPast) < (fileDates[$1] ?? .distantPast)
        }
        var survivorBytes = survivors.reduce(Int64(0)) { $0 + (fileSizes[$1] ?? 0) }
        var survivorCount = survivors.count
        let maxBytes = Int64(maxMB) * 1024 * 1024
        for file in survivors {
            guard survivorBytes > maxBytes || survivorCount > maxFiles else { break }
            filesToDelete.insert(file)
            survivorBytes -= fileSizes[file] ?? 0
            survivorCount -= 1
        }

        for file in filesToDelete {
            try? fileManager.removeItem(at: file)
        }

        return Set(files.filter { !filesToDelete.contains($0) }.map(\.lastPathComponent))
    }

    private func pruneModificationDates(keeping cacheKeys: Set<String>) {
        let originalCount = fileModificationDates.count
        fileModificationDates = fileModificationDates.filter { cacheKeys.contains($0.key) }
        if fileModificationDates.count != originalCount {
            scheduleSaveFileModificationDates()
        }
    }

    private func scheduleDiskWrite(cacheKey: String, pngData: Data, diskURL: URL) {
        guard diskIOQueue.operationCount < maxQueuedDiskWriteCount else {
            return
        }

        diskIOQueue.addOperation { [cacheKey, pngData] in
            let fileURL = diskURL.appendingPathComponent(cacheKey)
            try? pngData.write(to: fileURL)
        }
    }

    private func performOnDiskIOQueue<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            diskIOQueue.addOperation {
                continuation.resume(returning: work())
            }
#if DEBUG
            didEnqueueDiskReadForTests?()
#endif
        }
    }

    /// Manually clear all caches
    func clearAllCaches() {
        ProjectionImageLoader.shared.clearCache()
        cacheGeneration &+= 1
        modificationDatesSaveTask?.task.cancel()
        modificationDatesSaveTask = nil
        cleanupTask?.task.cancel()
        cleanupTask = nil
        // Clear memory
        memoryImageCache.removeAllObjects()
        memoryCacheKeys.removeAll()
        fileModificationDates.removeAll()

        // Clear disk
        let diskURL = diskCacheURL
        // Pending reads own checked continuations, so let them finish. The barrier
        // drains old writes before deletion and keeps new writes behind the clear.
        diskIOQueue.addBarrierBlock {
            try? FileManager.default.removeItem(at: diskURL)
            try? FileManager.default.createDirectory(at: diskURL, withIntermediateDirectories: true)
        }
    }

    /// Compact the in-memory tracker and read disk totals. Prefer `cacheStats()`
    /// from UI so directory enumeration stays off the main actor.
    func getCacheStats() -> CacheStats {
        let memoryThumbnails = compactedMemoryThumbnailCount()
        let disk = Self.diskThumbnailStats(at: diskCacheURL)
        return CacheStats(
            memoryThumbnails: memoryThumbnails,
            diskThumbnails: disk.count,
            diskSizeMB: disk.sizeMB
        )
    }

    /// Memory compaction stays on the main actor; disk walk uses `diskIOQueue`.
    func cacheStats() async -> CacheStats {
        let memoryThumbnails = compactedMemoryThumbnailCount()
        let diskURL = diskCacheURL
        return await withCheckedContinuation { continuation in
            diskIOQueue.addOperation {
                let disk = Self.diskThumbnailStats(at: diskURL)
                continuation.resume(returning: CacheStats(
                    memoryThumbnails: memoryThumbnails,
                    diskThumbnails: disk.count,
                    diskSizeMB: disk.sizeMB
                ))
            }
        }
    }

    private func compactedMemoryThumbnailCount() -> Int {
        memoryCacheKeys = memoryCacheKeys.filter { memoryImageCache.object(forKey: $0 as NSString) != nil }
        return memoryCacheKeys.count
    }

    nonisolated private static func diskThumbnailStats(at diskCacheURL: URL) -> (count: Int, sizeMB: Double) {
        let fileManager = FileManager.default
        let files = (try? fileManager.contentsOfDirectory(
            at: diskCacheURL,
            includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        let diskSize = files.reduce(Int64(0)) { total, file in
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                ?? (try? fileManager.attributesOfItem(atPath: file.path)[.size] as? Int64)
                ?? 0
            return total + size
        }
        return (files.count, Double(diskSize) / 1024.0 / 1024.0)
    }

    struct CacheStats {
        let memoryThumbnails: Int
        let diskThumbnails: Int
        let diskSizeMB: Double
    }
}
