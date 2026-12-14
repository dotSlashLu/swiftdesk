#!/usr/bin/env python3
"""Integration test: real helper, signature checks and status ACKs.

No keyboard events are posted and the lock state is never changed.
The --launchd mode loads and removes a temporary Aqua LaunchAgent.
Run from a graphical login session after building:
    python3 scripts/test-login-helper.py [path/to/swiftdesk-core]
    python3 scripts/test-login-helper.py --launchd [path/to/swiftdesk-core]
"""
import argparse
import json
import os
import re
import pathlib
import plistlib
import socket
import shutil
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent


def check_launchd(core):
    """Exercise the actual Aqua launch context, including its TCC attribution."""
    domain = "gui/%s" % os.getuid()
    label = "com.swiftdesk.loginhelper.test.%s" % os.getpid()
    installer = ROOT / "scripts/install-login-helper.sh"
    with tempfile.TemporaryDirectory(prefix="sd-input-launchd-", dir="/tmp") as staging:
        staging = pathlib.Path(staging)
        cfg = plistlib.loads(subprocess.check_output(["bash", str(installer), "--print-plist"]))
        cfg.update({"Label": label, "ProgramArguments": [str(core), "--login-helper"],
                    "KeepAlive": False, "StandardOutPath": str(staging / "stdout.log"),
                    "StandardErrorPath": str(staging / "stderr.log")})
        plist = staging / "helper.plist"
        plist.write_bytes(plistlib.dumps(cfg))
        subprocess.run(["/bin/launchctl", "bootstrap", domain, str(plist)], check=True)
        path = None
        try:
            report = None
            for _ in range(20):
                result = subprocess.run([str(core), "--login-helper-diagnose"],
                                        capture_output=True, text=True, timeout=8)
                report = json.loads(result.stdout)
                if report.get("helper"):
                    break
                time.sleep(0.15)
            job = subprocess.check_output(["/bin/launchctl", "print", domain + "/" + label], text=True)
            pid = re.search(r"^\s*pid = (\d+)\s*$", job, re.MULTILINE)
            assert report and report.get("helper"), report
            helper = report["helper"]
            assert pid and helper["status"]["pid"] == int(pid.group(1)), "connected to another helper"
            assert helper["events_posted"] == 0
            assert helper["status"]["graphical"] and helper["status"]["on_console"]
            assert helper["status"]["session"] == report["injector"]["session"]
            path = pathlib.Path(report["socket"])
            print(json.dumps({"launchd_domain": domain, "helper": helper["status"],
                              "events_posted": helper["events_posted"], "ready": report["ready"]}, indent=2))
            assert report["ready"], "LaunchAgent is reachable but lacks input permission"
            print("PASS: authenticated Aqua LaunchAgent and input permission preflight")
        finally:
            subprocess.run(["/bin/launchctl", "bootout", domain + "/" + label], check=True)
        if path is not None:
            for _ in range(20):
                if not path.exists():
                    break
                time.sleep(0.05)
            assert not path.exists(), "LaunchAgent did not remove its socket"
    print("PASS: temporary launchd job unloaded; no input was posted")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("core", nargs="?", default=ROOT / "core/target/debug/swiftdesk-core")
    parser.add_argument("--launchd", action="store_true", help="test a temporary Aqua LaunchAgent instead of a child process")
    args = parser.parse_args()
    core = pathlib.Path(args.core).resolve()
    if args.launchd:
        check_launchd(core)
        return
    installer = ROOT / "scripts/install-login-helper.sh"
    subprocess.run(["bash", "-n", str(installer)], check=True)
    plist = plistlib.loads(subprocess.check_output(["bash", str(installer), "--print-plist"]))
    assert plist["ProgramArguments"] == ["/Library/PrivilegedHelperTools/com.swiftdesk.loginhelper", "--login-helper"]
    assert plist["LimitLoadToSessionType"] == ["LoginWindow", "Aqua"]
    assert "UserName" not in plist  # Aqua agents run as the session owner.
    print("PASS: installer syntax and launchd property list")

    with tempfile.TemporaryFile() as log, tempfile.TemporaryDirectory(prefix="sd-input-copy-", dir="/tmp") as staging:
        # Exercise relocation and renaming of the signed core. The temporary
        # child's TCC permissions do not establish the installed agent's grant.
        installed_copy = pathlib.Path(staging) / "com.swiftdesk.loginhelper"
        shutil.copy2(core, installed_copy)
        subprocess.run(["codesign", "--verify", "--strict", str(installed_copy)], check=True)
        helper = subprocess.Popen([str(installed_copy), "--login-helper"], stdout=log, stderr=log)
        path = None
        try:
            report = None
            for _ in range(40):
                if helper.poll() is not None:
                    log.seek(0)
                    raise RuntimeError("helper exited: " + log.read().decode(errors="replace"))
                result = subprocess.run([str(core), "--login-helper-diagnose"],
                                        capture_output=True, text=True, timeout=5)
                report = json.loads(result.stdout)
                if report.get("helper"):
                    break
                time.sleep(0.1)
            assert report and report.get("helper"), report
            status = report["helper"]["status"]
            assert status["pid"] == helper.pid, "another helper already serves this session"
            assert report["helper"]["events_posted"] == 0
            assert report["event_construction_ok"]
            assert status["graphical"] and status["on_console"]
            assert status["session"] == report["injector"]["session"]
            assert report["ready"] == status["post_event_access"]
            path = pathlib.Path(report["socket"])
            inode = path.stat().st_ino
            print("PASS: relocated signed helper and core handshake; zero input events")
            print("test helper:", json.dumps(status, sort_keys=True))

            # Python is a different executable. Even a harmless status request
            # must be rejected before parsing any input on a privileged bridge.
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
                peer.settimeout(2)
                peer.connect(str(path))
                try:
                    peer.sendall(b'{"version":1,"id":1,"type":"status"}\n')
                    rejected = peer.recv(1) == b""
                except (ConnectionResetError, BrokenPipeError):
                    rejected = True
                assert rejected, "foreign executable was accepted"
            print("PASS: foreign executable rejected")

            duplicate = subprocess.run([str(installed_copy), "--login-helper"],
                                       capture_output=True, text=True, timeout=5)
            assert duplicate.returncode != 0, "duplicate helper unexpectedly started"
            assert path.stat().st_ino == inode, "duplicate helper replaced live socket"
            for _ in range(12):
                result = subprocess.run([str(core), "--login-helper-diagnose"],
                                        capture_output=True, text=True, timeout=5)
                report = json.loads(result.stdout)
                assert report.get("helper"), report
                assert report["helper"]["events_posted"] == 0
            print("PASS: duplicate startup preserves the active socket")
            print("PASS: 12 subsequent status handshakes remain reliable")
        finally:
            if helper.poll() is None:
                helper.terminate()
                helper.wait(timeout=5)
        if path is not None:
            assert not path.exists(), "helper left its socket behind after SIGTERM"
            print("PASS: graceful shutdown removes its socket")
    print("PASS: no keyboard input or lock-state changes were requested")


if __name__ == "__main__":
    main()
