import Foundation
import CoreGraphics

nonisolated enum SectionKind: String, CaseIterable, Identifiable, Sendable {
    case intro = "Intro"
    case verse = "Verse"
    case chorus = "Chorus"
    case preChorus = "Pre-Chorus"
    case postChorus = "Post-Chorus"
    case bridge = "Bridge"
    case instrumental = "Instrumental"
    case vamp = "Vamp"
    case coda = "Coda"
    case ending = "Ending"
    case outro = "Outro"
    case tag = "Tag"

    var id: String { rawValue }
}

nonisolated enum LyricsSectionCatalog {
    struct HeaderMatch {
        let kind: SectionKind
        let label: String
        let isMeaning: Bool
    }

    enum CompanionKind: String, CaseIterable {
        case meaning = "Meaning"
        case translation = "Translation"
        case transliteration = "Transliteration"
    }

    private static let aliases: [(String, SectionKind)] = [
        ("intro", .intro),
        ("verse", .verse),
        ("vers", .verse),
        ("strophe", .verse),
        ("chorus", .chorus),
        ("refrain", .chorus),
        ("hook", .chorus),
        ("pre-chorus", .preChorus),
        ("pre chorus", .preChorus),
        ("prechorus", .preChorus),
        ("pre", .preChorus),
        ("post-chorus", .postChorus),
        ("bridge", .bridge),
        ("instrumental", .instrumental),
        ("vamp", .vamp),
        ("coda", .coda),
        ("ending", .ending),
        ("outro", .outro),
        ("tag", .tag)
    ]

    static func parseHeader(_ line: String) -> HeaderMatch? {
        let trimmed = normalizedHeaderLine(line)
        guard !trimmed.isEmpty else { return nil }

        let tokens = trimmed
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        guard let firstToken = tokens.first else { return nil }

        let first = normalizedHeaderToken(firstToken)

        if first == "meaning", tokens.count == 1 {
            return HeaderMatch(kind: .tag, label: "Meaning", isMeaning: true)
        }

        let twoWordKey: String? = {
            guard tokens.count > 1 else { return nil }
            let second = normalizedHeaderToken(tokens[1])
            guard Int(second) == nil else { return nil }
            return "\(first) \(second)"
        }()

        let key = twoWordKey ?? first
        guard let kind = sectionKind(for: key) else { return nil }

        var label = kind.rawValue
        let numberTokenIndex = twoWordKey == nil ? 1 : 2
        guard tokens.count == numberTokenIndex || tokens.count == numberTokenIndex + 1 else { return nil }
        if tokens.indices.contains(numberTokenIndex) {
            let numberToken = normalizedHeaderToken(tokens[numberTokenIndex])
            guard !numberToken.isEmpty, numberToken.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            label += " \(numberToken)"
        }

        return HeaderMatch(kind: kind, label: label, isMeaning: false)
    }

    static func isHeader(_ line: String) -> Bool {
        parseHeader(line) != nil
    }

    static func isHeading(_ line: String) -> Bool {
        isHeader(line) || parseCompanionHeader(line) != nil
    }

    static func canonicalHeaderLine(_ line: String) -> String? {
        guard let match = parseHeader(line) else { return nil }
        return match.label
    }

    static func parseCompanionHeader(_ line: String) -> CompanionKind? {
        switch normalizedHeaderLine(line).lowercased() {
        case "meaning":
            return .meaning
        case "translation", "transalation":
            return .translation
        case "transliteration":
            return .transliteration
        default:
            return nil
        }
    }

    static func canonicalCompanionHeaderLine(_ line: String) -> String? {
        parseCompanionHeader(line)?.rawValue
    }

    private static func normalizedHeaderToken(_ token: String) -> String {
        token
            .trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            .lowercased()
    }

    private static func normalizedHeaderLine(_ line: String) -> String {
        var trimmed = LyricsTextSyntax.markerText(line)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.first == "[", trimmed.last == "]" {
            trimmed.removeFirst()
            trimmed.removeLast()
            trimmed = trimmed
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: ":"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return trimmed
    }

    private static func sectionKind(for key: String) -> SectionKind? {
        for (alias, kind) in aliases where key == alias {
            return kind
        }
        return nil
    }
}

nonisolated struct SlideLine: Identifiable, Hashable, Sendable {
    let id = UUID()
    let kind: SectionKind
    let languageTag: String
    let text: String

    var title: String {
        languageTag.isEmpty ? "\(kind.rawValue)" : "\(kind.rawValue) \(languageTag)"
    }
}

nonisolated enum SlideContent: Equatable, Sendable {
    case lyrics([SlideLine])
    case video(URL)
    case pdf(url: URL, pageIndex: Int)
    case image(URL)
    case capturedWindow(CGWindowID)

    var mediaKind: Slide.MediaKind {
        switch self {
        case .lyrics: return .lyrics
        case .video: return .video
        case .pdf: return .pdf
        case .image: return .image
        case .capturedWindow: return .capturedWindow
        }
    }

    var fileURL: URL? {
        switch self {
        case .video(let url), .pdf(let url, _), .image(let url):
            return url
        case .lyrics, .capturedWindow:
            return nil
        }
    }
}

nonisolated struct Slide: Identifiable, Equatable, Sendable {
    enum MediaKind: String, Codable, Equatable, Hashable, Sendable {
        case lyrics
        case video
        case pdf
        case image
        case capturedWindow
    }

    let id: UUID
    let index: Int
    let content: SlideContent
    let label: String?

    var title: String { label ?? "Slide \(index)" }
    var mediaKind: MediaKind { content.mediaKind }
    var fileURL: URL? { content.fileURL }

    var lines: [SlideLine] {
        if case .lyrics(let lines) = content { return lines }
        return []
    }

    var videoURL: URL? {
        if case .video(let url) = content { return url }
        return nil
    }

    var pdfURL: URL? {
        if case .pdf(let url, _) = content { return url }
        return nil
    }

    var pdfPageIndex: Int? {
        if case .pdf(_, let pageIndex) = content { return pageIndex }
        return nil
    }

    var imageURL: URL? {
        if case .image(let url) = content { return url }
        return nil
    }

    var captureWindowID: CGWindowID? {
        if case .capturedWindow(let windowID) = content { return windowID }
        return nil
    }

    init(
        id: UUID = UUID(),
        index: Int,
        content: SlideContent,
        label: String? = nil
    ) {
        self.id = id
        self.index = index
        self.content = content
        self.label = label
    }
}

nonisolated struct LyricsDocument: Sendable {
    var slides: [Slide]
    var metadata: [String: String] = [:]
}
