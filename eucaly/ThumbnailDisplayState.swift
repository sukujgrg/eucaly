import AppKit

enum ThumbnailDisplayState {
    case loading
    case loaded(NSImage)
    case failed

    static let maximumSourceChangedRetries = 3
}
