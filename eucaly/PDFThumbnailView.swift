import SwiftUI
import AppKit
import CoreGraphics

struct PDFThumbnailView: View {
    let url: URL
    let pageIndex: Int
    let size: CGSize
    @State private var displayState: ThumbnailDisplayState = .loading
    @State private var thumbnailTask: Task<Void, Never>?
    @State private var loadGeneration = UUID()

    private let busyRetryDelayNanoseconds: UInt64 = 250_000_000
    private var requestSize: CGSize {
        ThumbnailCacheSizing.quantizedSize(from: size)
    }

    var body: some View {
        Group {
            switch displayState {
            case .loaded(let thumbnail):
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(thumbnail.size, contentMode: .fit)
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            case .failed:
                PDFPagePlaceholderView(pageIndex: pageIndex, size: size)
            case .loading:
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.08))
                    ProgressView()
                        .controlSize(.small)
                }
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .onAppear {
            scheduleThumbnailLoad()
        }
        .onDisappear {
            thumbnailTask?.cancel()
            thumbnailTask = nil
        }
        .onChange(of: url) {
            resetAndLoad()
        }
        .onChange(of: pageIndex) {
            resetAndLoad()
        }
        .onChange(of: requestSize) {
            // Resize the existing image until the debounced render is ready.
            // Source and page changes still clear it through resetAndLoad().
            scheduleThumbnailLoad()
        }
    }

    private func resetAndLoad() {
        displayState = .loading
        scheduleThumbnailLoad()
    }

    private func scheduleThumbnailLoad() {
        thumbnailTask?.cancel()
        let generation = UUID()
        loadGeneration = generation
        thumbnailTask = Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, loadGeneration == generation else { return }
            await loadThumbnail(generation: generation)
        }
    }

    private func loadThumbnail(generation: UUID) async {
        guard loadGeneration == generation else { return }
        let thumbnailSize = requestSize

        if let cached = await CacheManager.shared.getCachedThumbnailAsync(
            for: url,
            type: .pdf,
            pageIndex: pageIndex,
            size: thumbnailSize
        ) {
            guard !Task.isCancelled, loadGeneration == generation else { return }
            displayState = .loaded(cached)
            return
        }

        var revisionMismatchRetries = 0
        while !Task.isCancelled, loadGeneration == generation {
            let outcome = await PDFThumbnailCoordinator.shared.thumbnail(
                for: url,
                pageIndex: pageIndex,
                size: thumbnailSize
            )

            guard !Task.isCancelled, loadGeneration == generation else { return }

            switch outcome {
            case .rendered(let image, let pngData, let revision):
                let currentRevision = await PDFSourceRevision.currentAsync(for: url)
                guard !Task.isCancelled, loadGeneration == generation else { return }
                guard currentRevision == revision else {
                    revisionMismatchRetries += 1
                    guard revisionMismatchRetries <= ThumbnailDisplayState.maximumSourceChangedRetries else {
                        displayState = .failed
                        return
                    }
                    try? await Task.sleep(nanoseconds: busyRetryDelayNanoseconds)
                    continue
                }
                // Without a source date the cache would synchronously stat the file
                // on the main actor, and could not establish thumbnail freshness.
                if let modificationDate = revision.modificationDate {
                    CacheManager.shared.cacheThumbnail(
                        image,
                        pngData: pngData,
                        for: url,
                        type: .pdf,
                        pageIndex: pageIndex,
                        size: thumbnailSize,
                        sourceModificationDate: modificationDate
                    )
                }
                displayState = .loaded(image)
                return
            case .busy:
                try? await Task.sleep(nanoseconds: busyRetryDelayNanoseconds)
            case .failed:
                displayState = .failed
                return
            }
        }
    }
}
