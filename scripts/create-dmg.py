#!/usr/bin/env python3
"""Create a minimalist, compressed APFS DMG using only built-in macOS tools."""
from __future__ import annotations

import argparse
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
BACKGROUND_GENERATOR = SCRIPTS_DIR / "generate-dmg-background.swift"

# Window & icon geometry for the minimalist 602x320 DMG layout.
WINDOW_X = 400
WINDOW_Y = 200
WINDOW_WIDTH = 602
WINDOW_HEIGHT = 350  # 320px content + 30px titlebar
ICON_SIZE = 128
TEXT_SIZE = 16
APP_POSITION = (150, 155)
APPLICATIONS_POSITION = (430, 150)
APPLICATIONS_LINK_NAME = " "

FINDER_LAYOUT_SCRIPT = """\
on run argv
    set mountPoint to item 1 of argv
    set appName to item 2 of argv
    set appsLinkName to item 3 of argv
    set bgName to item 4 of argv
    set winLeft to (item 5 of argv) as integer
    set winTop to (item 6 of argv) as integer
    set winRight to (item 7 of argv) as integer
    set winBottom to (item 8 of argv) as integer
    set iconSz to (item 9 of argv) as integer
    set textSz to (item 10 of argv) as integer
    set appX to (item 11 of argv) as integer
    set appY to (item 12 of argv) as integer
    set appsX to (item 13 of argv) as integer
    set appsY to (item 14 of argv) as integer

    set volAlias to POSIX file mountPoint as alias
    tell application "Finder"
        tell disk (name of volAlias)
            open
            delay 1
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set the bounds of container window to {winLeft, winTop, winRight, winBottom}
            set viewOptions to the icon view options of container window
            set arrangement of viewOptions to not arranged
            set icon size of viewOptions to iconSz
            set text size of viewOptions to textSz
            set background picture of viewOptions to file (".background:" & bgName)
            set position of item appName of container window to {appX, appY}
            set position of item appsLinkName of container window to {appsX, appsY}
            update without registering applications
            delay 2
            close
        end tell
    end tell
end run
"""


def run(*args, capture=False, quiet=False):
    result = subprocess.run(
        [str(arg) for arg in args],
        text=True,
        stdout=subprocess.PIPE if (capture or quiet) else None,
        stderr=subprocess.PIPE if quiet else None,
    )
    if result.returncode != 0:
        if quiet:
            if result.stdout:
                sys.stdout.write(result.stdout)
            if result.stderr:
                sys.stderr.write(result.stderr)
        raise subprocess.CalledProcessError(result.returncode, result.args)
    return result.stdout if capture else None


def find_app_icns(app_path: Path) -> Path | None:
    resources = app_path / "Contents/Resources"
    if not resources.is_dir():
        return None
    info_path = app_path / "Contents/Info.plist"
    if info_path.is_file():
        info = plistlib.loads(info_path.read_bytes())
        icon_name = info.get("CFBundleIconFile")
        if icon_name:
            candidate = resources / (icon_name if icon_name.endswith(".icns") else f"{icon_name}.icns")
            if candidate.is_file():
                return candidate
    matches = sorted(resources.glob("*.icns"))
    return matches[0] if matches else None


def find_setfile() -> str | None:
    direct = shutil.which("SetFile")
    if direct:
        return direct
    probe = subprocess.run(["xcrun", "-f", "SetFile"], text=True, capture_output=True)
    return probe.stdout.strip() if probe.returncode == 0 and probe.stdout.strip() else None


def attach_dmg(dmg_path: Path) -> tuple[str, Path]:
    raw = subprocess.check_output(
        ["diskutil", "image", "attach", "--plist", str(dmg_path)]
    )
    info = plistlib.loads(raw)
    device = None
    mount_point = None
    for entity in info.get("system-entities", []):
        if device is None and entity.get("dev-entry"):
            device = entity["dev-entry"]
        if entity.get("mount-point"):
            mount_point = Path(entity["mount-point"])
    if not device or not mount_point:
        raise RuntimeError(f"Failed to determine mount point for {dmg_path}")
    return device, mount_point


def detach_dmg(device: str) -> None:
    for attempt in range(5):
        result = subprocess.run(["diskutil", "eject", device], text=True, capture_output=True)
        if result.returncode == 0:
            return
        time.sleep(1.0 + attempt * 0.5)
    subprocess.run(["diskutil", "eject", "-force", device], check=True)


def wait_for_ds_store(mount_point: Path, timeout: float = 15.0) -> None:
    ds_store = mount_point / ".DS_Store"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if ds_store.is_file() and ds_store.stat().st_size > 0:
            data = ds_store.read_bytes()
            if b"backgroundImageAlias" in data:
                return
        time.sleep(0.25)
    raise RuntimeError(f"Finder did not flush background layout to {ds_store} within {timeout:.0f}s.")


def create_dmg(app_path: Path, output_path: Path, volname: str, sign_identity: str | None = None,
               background_path: Path | None = None) -> None:
    app_path = app_path.resolve()
    output_path = output_path.resolve()
    if not app_path.is_dir() or app_path.suffix != ".app":
        raise ValueError(f"Expected an .app bundle directory: {app_path}")
    for tool in ("diskutil", "ditto", "osascript"):
        if not shutil.which(tool):
            raise RuntimeError(f"Missing required macOS tool: {tool}")
    if sign_identity and not shutil.which("codesign"):
        raise RuntimeError("Missing required macOS tool: codesign")
    existing_mount = Path("/Volumes") / volname
    if existing_mount.exists():
        raise RuntimeError(
            f"Volume '{existing_mount}' is already mounted. "
            f'Eject it first (diskutil eject "{existing_mount}") and retry.'
        )

    output_path.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="eucaly-dmg-") as tmp:
        tmp_dir = Path(tmp)
        stage = tmp_dir / "stage"
        stage.mkdir()

        # 1. Stage app bundle, single-space /Applications symlink, background, and volume icon.
        run("ditto", app_path, stage / app_path.name)
        (stage / APPLICATIONS_LINK_NAME).symlink_to("/Applications")

        bg_dir = stage / ".background"
        bg_dir.mkdir()
        if background_path is not None:
            bg_src = background_path.resolve()
            if not bg_src.is_file():
                raise FileNotFoundError(f"Background image not found: {bg_src}")
            bg_name = f"background{bg_src.suffix or '.png'}"
            shutil.copy2(bg_src, bg_dir / bg_name)
        else:
            bg_name = "background.tiff"
            run("swift", BACKGROUND_GENERATOR, "--output", bg_dir / bg_name, quiet=True)

        icns = find_app_icns(app_path)

        # 2. Build read-write APFS disk image.
        rw_dmg = tmp_dir / "rw.dmg"
        run(
            "diskutil", "image", "create", "from",
            "--format", "RAW",
            "--volumeName", volname,
            stage,
            rw_dmg,
            quiet=True,
        )

        # 3. Mount read-write image and apply Finder icon layout.
        device, mount_point = attach_dmg(rw_dmg)
        try:
            layout_script = tmp_dir / "layout.applescript"
            layout_script.write_text(FINDER_LAYOUT_SCRIPT)
            run(
                "osascript",
                layout_script,
                str(mount_point),
                app_path.name,
                APPLICATIONS_LINK_NAME,
                bg_name,
                str(WINDOW_X),
                str(WINDOW_Y),
                str(WINDOW_X + WINDOW_WIDTH),
                str(WINDOW_Y + WINDOW_HEIGHT),
                str(ICON_SIZE),
                str(TEXT_SIZE),
                str(APP_POSITION[0]),
                str(APP_POSITION[1]),
                str(APPLICATIONS_POSITION[0]),
                str(APPLICATIONS_POSITION[1]),
            )
            wait_for_ds_store(mount_point)
            # Lock .DS_Store read-only so Finder's unmount hook cannot overwrite
            # the flushed icon-view background layout during diskutil eject.
            os.chmod(mount_point / ".DS_Store", 0o444)

            # Apply the custom volume icon after Finder layout so Finder does not
            # strip .VolumeIcon.icns or clear the volume's custom-icon bit.
            if icns is not None:
                shutil.copy2(icns, mount_point / ".VolumeIcon.icns")
                setfile = find_setfile()
                if setfile:
                    run(setfile, "-a", "C", mount_point)

            for hidden in (".background", ".DS_Store", ".VolumeIcon.icns"):
                target = mount_point / hidden
                if target.exists():
                    subprocess.run(["chflags", "hidden", str(target)], check=False)
            subprocess.run(["sync"], check=False)
        finally:
            detach_dmg(device)

        # 4. Compress to read-only LZMA (ULMO) DMG and atomically place at output_path.
        staged_output = output_path.with_name(f".{output_path.name}.tmp-{os.getpid()}.dmg")
        try:
            run("diskutil", "image", "create", "from", "--format", "ULMO", rw_dmg, staged_output, quiet=True)
            if sign_identity:
                run("codesign", "--force", "--sign", sign_identity, "--timestamp", staged_output)
                run("codesign", "--verify", "--strict", staged_output)
            staged_output.replace(output_path)
            print(f"Created {output_path}", flush=True)
        finally:
            if staged_output.exists():
                staged_output.unlink()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True, help="Path to the .app bundle")
    parser.add_argument("--output", type=Path, required=True, help="Destination .dmg path")
    parser.add_argument("--volname", help="Mounted volume name (default: app bundle name)")
    parser.add_argument("--sign", dest="sign_identity", help="Optional codesign identity for the final DMG")
    parser.add_argument("--background", type=Path, help="Optional custom background image")
    args = parser.parse_args()
    volname = args.volname or args.app.stem
    create_dmg(
        app_path=args.app,
        output_path=args.output,
        volname=volname,
        sign_identity=args.sign_identity,
        background_path=args.background,
    )


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
