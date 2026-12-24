#!/usr/bin/env python3
"""Opt-in real-track test. Run through heavy-job.py; uses a temporary app, never installed Tuneglass."""
import argparse
import os
import pathlib
import plistlib
import shutil
import signal
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--allow-host-test", action="store_true", required=True,
                    help="Explicit permission for a muted playback test on this computer")
parser.add_argument("track_id", type=int, help="Track from a library you authorized this test to access")
parser.add_argument("duration_ms", type=int)
args = parser.parse_args()
if args.track_id <= 0 or args.duration_ms <= 31500:
    parser.error("Provide a positive track ID and duration greater than 31500 ms")

root = pathlib.Path(__file__).resolve().parent.parent
build = root / "build"
build.mkdir(exist_ok=True)
work = pathlib.Path(tempfile.mkdtemp(prefix="widget-live-", dir=build))
log_path = build / (work.name + ".log")
app = work / "WidgetLiveTests.app"
exe = app / "Contents/MacOS/WidgetLiveTests"
proc = None
old_mute = None

def applescript(code):
    return subprocess.run(["osascript", "-e", code], check=True, capture_output=True,
                          text=True, timeout=8).stdout.strip()

try:
    exe.parent.mkdir(parents=True)
    sources = [str(p) for p in sorted((root / "Sources").glob("*.swift")) if p.name != "App.swift"]
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                    "-target", "arm64-apple-macosx26.0", "-Onone", *sources,
                    str(root / "Tests/SCWidgetLiveTests.swift"), "-o", str(exe)], check=True)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleExecutable": "WidgetLiveTests",
        "CFBundleIdentifier": "com.moritz.tuneglass.widget-live-tests",
        "CFBundlePackageType": "APPL",
    }))
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
    old_mute = applescript("output muted of (get volume settings)")
    if old_mute not in ("true", "false"):
        raise RuntimeError("Cannot safely record mute state")
    applescript("set volume output muted true")
    if applescript("output muted of (get volume settings)") != "true":
        raise RuntimeError("Cannot verify OS mute")
    env = dict(os.environ, TUNEGLASS_LIVE_WIDGET="1", TUNEGLASS_TEST_MUTE="1",
               TUNEGLASS_FIXTURE="1", TUNEGLASS_SC_TOKEN="dummy")
    with (work / "stderr.log").open("w") as err:
        proc = subprocess.Popen([str(exe), str(args.track_id), str(args.duration_ms), str(log_path)],
                                env=env, stdout=subprocess.DEVNULL, stderr=err, start_new_session=True)
        try:
            rc = proc.wait(timeout=125)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=4)
            raise RuntimeError("Live test exceeded deadline")
    text = log_path.read_text() if log_path.exists() else ""
    print(text)
    if rc != 0 or "\nPASS " not in text:
        raise RuntimeError("Live playback did not pass; do not install this build")
    print("Evidence:", log_path)
finally:
    if proc is not None and proc.poll() is None:
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=4)
    if old_mute in ("true", "false"):
        applescript("set volume output muted " + old_mute)
        print("Restored original output-muted state:", old_mute)
    shutil.rmtree(work)
