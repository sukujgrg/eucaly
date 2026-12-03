import Foundation

/// Local content capabilities belong to eucaly, independently of any transport.
nonisolated enum OutputContentClassifier {
    enum Mode { case lyrics, media }
    static func mode(for slide: Slide) -> Mode {
        switch slide.content {
        case .lyrics:
            return .lyrics
        case .video, .pdf, .image, .capturedWindow:
            return .media
        }
    }
    static func supportsNetworkOutput(_ slide: Slide) -> Bool {
        switch slide.content {
        case .lyrics, .video, .pdf, .image:
            return true
        case .capturedWindow:
            return false
        }
    }
}
