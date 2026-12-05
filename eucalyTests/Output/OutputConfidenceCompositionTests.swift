import XCTest
@testable import eucaly

final class OutputConfidenceCompositionTests: XCTestCase {
    func testNetworkDestinationDoesNotUseConfidenceComposition() throws {
        let confidence = try XCTUnwrap(OutputProfile.builtIns.first { $0.kind == .confidence })
        let audience = try XCTUnwrap(OutputProfile.builtIns.first { $0.kind == .audience })
        XCTAssertTrue(OutputConfidenceContent.usesNativeMonitorComposition(profile: confidence, isNetworkDestination: false))
        XCTAssertFalse(OutputConfidenceContent.usesNativeMonitorComposition(profile: confidence, isNetworkDestination: true))
        XCTAssertFalse(OutputConfidenceContent.usesNativeMonitorComposition(profile: audience, isNetworkDestination: false))
    }

    func testCurrentStaysAboveNextAndEmptyConfidenceIsIdle() throws {
        let profile = try XCTUnwrap(OutputProfile.builtIns.first { $0.kind == .confidence })
        let current = OutputTextContent(kind: .lyrics, components: [OutputTextComponent(role: .primary, text: "Now")])
        let next = OutputTextContent(kind: .lyrics, components: [OutputTextComponent(role: .primary, text: "Then")])
        var snapshot = OutputContentSnapshot(source: nil, current: current, next: next, visible: true)
        let composed = OutputConfidenceContent(snapshot: snapshot, profile: profile)
        XCTAssertEqual(composed.current.components.first?.text, "Now")
        XCTAssertEqual(composed.next?.components.first?.text, "Then")
        XCTAssertFalse(composed.isIdle)

        let geometry = OutputConfidenceGeometry(size: CGSize(width: 1920, height: 1080), hasNext: true)
        XCTAssertGreaterThan(geometry.currentSize.height, 0)
        XCTAssertGreaterThan(geometry.nextSize.height, 0)
        XCTAssertGreaterThan(geometry.currentSize.height, geometry.nextSize.height)

        let full = OutputConfidenceGeometry(size: CGSize(width: 1920, height: 1080), hasNext: false)
        XCTAssertEqual(full.nextSize, .zero)
        XCTAssertEqual(full.currentSize.height, full.height)

        snapshot.next = OutputTextContent(kind: .lyrics, components: [OutputTextComponent(role: .primary, text: "  ")])
        XCTAssertNil(OutputConfidenceContent(snapshot: snapshot, profile: profile).next)

        snapshot = OutputContentSnapshot(source: nil, visible: false)
        XCTAssertTrue(OutputConfidenceContent(snapshot: snapshot, profile: profile).isIdle)
    }
}
