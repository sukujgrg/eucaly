#!/usr/bin/env python3
"""Executable stand-ins for agent-guide rules that grep or a unit test can decide.

The guide may explain why. These checks decide whether the tree still matches.
"""

from pathlib import Path
import re


ROOT = Path(__file__).resolve().parent.parent


def fail(errors):
    raise SystemExit("FAIL: agent contracts\n" + "\n".join(errors))


def brace_body(source, open_index):
    depth = 0
    for index in range(open_index, len(source)):
        char = source[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[open_index:index + 1]
    return None


def swift_body(source, signature):
    match = re.search(rf"\bfunc {re.escape(signature)}", source)
    if not match:
        return None
    start = source.find("{", match.end())
    if start < 0:
        return None
    return brace_body(source, start)


def swift_functions(source):
    found = []
    for match in re.finditer(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^;{]*>)?\s*\(", source):
        start = source.find("{", match.end())
        if start < 0:
            continue
        body = brace_body(source, start)
        if body is not None:
            found.append((match.group(1), body))
    return found


# Copying Preview into Current is allowed only on the explicit load command.
# A Bool or helper in any other file still matches these symbols.
PROMOTION_SITES = {
    "loadPreviewToCurrent": {
        "eucaly/ContentView.swift": {"handleLoadPreviewToCurrent", "canLoadPreviewToCurrent"},
        "eucaly/Output/WorkspaceControlPlane.swift": None,
    },
    "setCurrentDocument(": {
        "eucaly/PresentationFlowController.swift": None,
        "eucaly/Output/WorkspaceControlPlane.swift": None,
    },
    "setCurrentSlides(": {
        "eucaly/PresentationFlowController.swift": None,
    },
    ".setSlides(": {
        "eucaly/PresentationWindowController.swift": None,
    },
    "presentLocal(": {
        "eucaly/PresentationWindowController.swift": None,
        "eucaly/Output/WorkspaceControlPlane.swift": None,
        "eucaly/Output/OutputCoordinator.swift": None,
    },
}


def declaration_spans(source):
    spans = []
    patterns = (
        r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^;{]*>)?\s*\(",
        r"\bvar\s+([A-Za-z_][A-Za-z0-9_]*)\s*:[^{=\n]*\{",
    )
    for pattern in patterns:
        for match in re.finditer(pattern, source):
            start = source.find("{", match.end() - 1)
            if start < 0:
                continue
            body = brace_body(source, start)
            if body is None:
                continue
            spans.append((match.group(1), start, start + len(body)))
    return spans


def promotion_site_errors(app_sources):
    errors = []
    files = {path.relative_to(ROOT).as_posix(): path.read_text() for path in app_sources}
    for symbol, allowed in PROMOTION_SITES.items():
        for relative, source in files.items():
            start = 0
            while True:
                index = source.find(symbol, start)
                if index < 0:
                    break
                start = index + len(symbol)
                permit = allowed.get(relative)
                if permit is None and relative in allowed:
                    continue
                if permit is None:
                    errors.append(f"{relative}: {symbol} is outside the explicit load path")
                    continue
                spans = declaration_spans(source)
                if not any(name in permit and begin <= index < end for name, begin, end in spans):
                    errors.append(f"{relative}: {symbol} is outside the explicit load path")
    return errors


def without_debug(source):
    kept = []
    debug = 0
    for line in source.splitlines():
        stripped = line.strip()
        if debug == 0 and stripped.startswith("#if DEBUG"):
            debug = 1
            continue
        if debug:
            if stripped.startswith("#if"):
                debug += 1
            elif stripped.startswith("#endif"):
                debug -= 1
            continue
        kept.append(line)
    return "\n".join(kept)


def incoming_receiver_errors():
    errors = []
    roots = (ROOT / "eucaly", ROOT / "eucalyNetworkHelper")
    markers = ("recv_create", "NDIlib_recv_instance", "receive_create", "omt_receive_t")
    for folder in roots:
        for path in folder.rglob("*"):
            if path.suffix not in {".swift", ".c", ".h"}:
                continue
            released = without_debug(path.read_text(errors="replace"))
            if any(marker in released for marker in markers):
                errors.append(f"{path.relative_to(ROOT)}: release code must not receive NDI or OMT")
    return errors


def program_phase_writer_errors(app_sources):
    assignment = re.compile(r"phase\s*=\s*\.(?:standby|backgroundOnly|presenting)\b")
    errors = []
    for path in app_sources:
        relative = path.relative_to(ROOT).as_posix()
        if relative == "eucaly/Output/OutputWorkspace.swift":
            continue
        if assignment.search(path.read_text()):
            errors.append(f"{relative}: program phase has one writer, OutputWorkspace")
    return errors


def display_retarget_errors(source, path):
    errors = []
    for name, body in swift_functions(source):
        if "displays.first" in body and name != "resolve":
            errors.append(f"{path}: {name} selects a monitor outside resolve()")
        if "displays.filter" in body and name not in {"problem", "canRename"}:
            errors.append(f"{path}: {name} filters monitors outside the identity check")
        if re.search(r"identity\s*!=", body):
            errors.append(f"{path}: {name} matches a monitor by rejecting an identity")
    return errors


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

    errors.extend(promotion_site_errors(app_sources))
    errors.extend(incoming_receiver_errors())
    errors.extend(program_phase_writer_errors(app_sources))
    display_source = (ROOT / "eucaly/ProjectionDisplayManager.swift").read_text()
    errors.extend(display_retarget_errors(
        display_source,
        "eucaly/ProjectionDisplayManager.swift",
    ))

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
