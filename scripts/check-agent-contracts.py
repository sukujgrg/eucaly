#!/usr/bin/env python3
"""Executable stand-ins for agent-guide rules that grep or a unit test can decide.

The guide may explain why. These checks decide whether the tree still matches.
"""

from pathlib import Path
import re


ROOT = Path(__file__).resolve().parent.parent


def fail(errors):
    raise SystemExit("FAIL: agent contracts\n" + "\n".join(errors))


def swift_body(source, signature):
    match = re.search(rf"\bfunc {re.escape(signature)}", source)
    if not match:
        return None
    start = source.find("{", match.end())
    if start < 0:
        return None
    depth = 0
    for index in range(start, len(source)):
        char = source[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    return None


def main():
    errors = []
    version = (ROOT / "VERSION").read_text().strip()
    if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", version):
        errors.append("VERSION must be the only marketing version, as X.Y or X.Y.Z")

    project = (ROOT / "eucaly.xcodeproj/project.pbxproj").read_text()
    marketing = re.findall(r"MARKETING_VERSION = ([^;]+);", project)
    if marketing != ["1.0", "1.0"]:
        errors.append(f"pbxproj MARKETING_VERSION is a placeholder, found {marketing}")
    archs = set(re.findall(r"ARCHS = ([^;]+);", project))
    if archs != {"arm64"}:
        errors.append(f"app targets are arm64 only, found {sorted(archs)}")
    deployment = set(re.findall(r"MACOSX_DEPLOYMENT_TARGET = ([^;]+);", project))
    if deployment != {"26.0"}:
        errors.append(f"macOS deployment target must stay 26.0, found {sorted(deployment)}")

    app_sources = list((ROOT / "eucaly").rglob("*.swift"))
    for path in app_sources:
        if "NSScreen.screens[" in path.read_text():
            errors.append(f"{path.relative_to(ROOT)}: display selection must not index NSScreen.screens")

    picker = (ROOT / "eucaly/WindowCapturePicker.swift").read_text()
    if "picker.maximumStreamCount = 1" not in picker:
        errors.append("window capture keeps a single shared stream")

    parser = (ROOT / "eucaly/LyricsParser.swift").read_text()
    if "@MainActor" in parser or not parser.startswith("import Foundation\n\nnonisolated enum LyricsParser"):
        errors.append("LyricsParser stays a nonisolated parser with no MainActor")

    workspace = (ROOT / "eucaly/Output/OutputWorkspace.swift").read_text()
    if "static let creationLimit = 4" not in workspace:
        errors.append("workspace creation limit stays 4")

    content = (ROOT / "eucaly/ContentView.swift").read_text()
    for name in ("loadSelectedFiles(", "loadWindowPreview(for ", "applyPreviewDocumentLoad("):
        body = swift_body(content, name)
        if body is None:
            errors.append(f"ContentView.{name} missing")
            continue
        if re.search(r"loadPreviewToCurrent|setCurrentSlides|setCurrentDocument|\.show\(|LiveTake|takePreviewLive", body):
            errors.append(f"ContentView.{name} updates Preview only")
    for path in app_sources:
        code = path.read_text()
        if re.search(r"\b(?:fallbackMonitor|takePreviewLive|OneClickLiveTake)\b", code):
            errors.append(f"{path.relative_to(ROOT)}: selection must not take Current live or retarget a monitor")

    flow_tests = (ROOT / "eucalyTests/PresentationFlowTests.swift").read_text()
    if "func testReplacingPreviewLeavesCurrentUntouched(" not in flow_tests:
        errors.append("preview replacement must have a test that Current stays put")

    display_tests = (ROOT / "eucalyTests/ProjectionDisplayTests.swift").read_text()
    body = swift_body(
        display_tests,
        "testActiveProjectionStopsWhenSelectedMonitorDisappearsEvenWithAnotherAvailable(",
    )
    if body is None or "XCTAssertEqual(manager.target, actual.target" not in body:
        errors.append("a disappeared monitor keeps its assignment instead of retargeting")
    elif "otherScreen" in body or "screens[1]" in body:
        errors.append("display-loss test must not retarget to another screen")

    if errors:
        fail(errors)
    print("PASS: version, architecture, capture, parser, workspace limit")
    print("PASS: sidebar selection stays on Preview")
    print("PASS: display loss keeps the assigned monitor")


if __name__ == "__main__":
    main()
