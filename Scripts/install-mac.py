#!/usr/bin/env python3
"""Install and verify a local Apple Development-signed Granita build."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from types import FrameType
from typing import Protocol


INSTALLED_APP = Path("/Applications/Granita.app")
WORKTREE_APP = Path(".build/mac/Build/Products/Debug/Granita.app")
EXECUTABLE = Path("Contents/MacOS/Granita")
PORT = 8737


class InstallError(RuntimeError):
    pass


class MacOperations(Protocol):
    def build(self, project: Path) -> None: ...
    def check_listener(self, bundles: tuple[Path, ...]) -> None: ...
    def copy_bundle(self, source: Path, destination: Path) -> None: ...
    def is_running(self, bundle: Path) -> bool: ...
    def launch_and_verify(self, bundle: Path, version: str) -> None: ...
    def stop(self, bundles: tuple[Path, ...]) -> None: ...
    def verify_bundle(self, bundle: Path) -> str: ...


@dataclass(frozen=True)
class GranitaProcess:
    executable: Path
    pid: int
    started: str


class Mac:
    def build(self, project: Path) -> None:
        subprocess.run(["make", "run-mac"], cwd=project, check=True)

    def check_listener(self, bundles: tuple[Path, ...]) -> None:
        unexpected = self._listeners() - {p.pid for p in self._processes(bundles)}
        if unexpected:
            raise InstallError(f"TCP port {PORT} has an unexpected listener: {sorted(unexpected)}")

    def copy_bundle(self, source: Path, destination: Path) -> None:
        subprocess.run(["/usr/bin/ditto", source, destination], check=True)

    def is_running(self, bundle: Path) -> bool:
        return bool(self._processes((bundle,)))

    def launch_and_verify(self, bundle: Path, version: str) -> None:
        previous = set(self._processes((bundle,)))
        subprocess.run(["/usr/bin/open", "-n", bundle], check=True)
        deadline = time.monotonic() + 30
        last_error = f"No listener on TCP port {PORT}"
        while time.monotonic() < deadline:
            listeners = self._listeners()
            started = set(self._processes((bundle,))) - previous
            if listeners and (len(listeners) != 1 or not listeners <= {p.pid for p in started}):
                raise InstallError(f"TCP port {PORT} is not served by the newly launched {bundle}")
            if listeners:
                try:
                    actual = self._health_version()
                except (InstallError, json.JSONDecodeError, subprocess.SubprocessError) as error:
                    last_error = str(error)
                else:
                    if actual != version:
                        raise InstallError(f"Health check reported {actual}, expected {version}")
                    still_running = started & set(self._processes((bundle,)))
                    if listeners == self._listeners() and listeners <= {p.pid for p in still_running}:
                        print(f"Verified Granita {version} on TCP port {PORT} (PID {listeners.pop()}).")
                        return
                    last_error = "Listener changed while checking health"
            time.sleep(0.25)
        raise InstallError(f"Health check failed for Granita {version}: {last_error}")

    def stop(self, bundles: tuple[Path, ...]) -> None:
        initial = self._processes(bundles)
        for process in initial:
            self._signal(process, signal.SIGTERM)
        deadline = time.monotonic() + 10
        remaining = self._processes(bundles)
        while remaining and time.monotonic() < deadline:
            time.sleep(0.25)
            remaining = self._processes(bundles)
        for process in remaining:
            # A process can release its socket without exiting. Recheck its identity before KILL.
            if process not in initial:
                raise InstallError(f"Granita restarted during shutdown (PID {process.pid})")
            print(f"Granita PID {process.pid} is still running after SIGTERM. Sending SIGKILL.")
            self._signal(process, signal.SIGKILL)
        deadline = time.monotonic() + 5
        while self._processes(bundles):
            if time.monotonic() >= deadline:
                raise InstallError("Granita processes are still running after shutdown")
            time.sleep(0.25)

    def verify_bundle(self, bundle: Path) -> str:
        if bundle.is_symlink() or not (bundle / EXECUTABLE).is_file():
            raise InstallError(f"Invalid Granita bundle at {bundle}")
        info: object = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        if not isinstance(info, dict) or info.get("CFBundleIdentifier") != "dev.fardavide.granita.mac":
            raise InstallError(f"Unexpected bundle identifier at {bundle}")
        version: object = info.get("CFBundleShortVersionString")
        if not isinstance(version, str) or not version:
            raise InstallError(f"Bundle has no marketing version at {bundle}")
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", bundle], check=True)
        signature = subprocess.run(
            ["/usr/bin/codesign", "--display", "--verbose=4", bundle],
            capture_output=True, check=True, text=True,
        )
        if "TeamIdentifier=A7Q83J6LR4" not in signature.stderr.splitlines():
            raise InstallError(f"Bundle is not signed by Granita's Apple Developer team: {bundle}")
        return version

    def _health_version(self) -> str:
        response = subprocess.run(
            ["/usr/bin/curl", "-q", "--fail", "--silent", "--show-error", "--insecure",
             "--noproxy", "*", "--proto", "=https", "--max-time", "2",
             f"https://127.0.0.1:{PORT}/v1/health"],
            capture_output=True, text=True,
        )
        if response.returncode:
            raise InstallError(response.stderr.strip() or f"curl exited {response.returncode}")
        body: object = json.loads(response.stdout)
        version: object = body.get("serverVersion") if isinstance(body, dict) else None
        if not isinstance(version, str):
            raise InstallError("Health response has no serverVersion")
        return version

    def _listeners(self) -> set[int]:
        result = subprocess.run(
            ["/usr/sbin/lsof", "-nP", "-t", "-a", f"-iTCP:{PORT}", "-sTCP:LISTEN"],
            capture_output=True, text=True,
        )
        if result.returncode == 1 and not result.stdout and not result.stderr:
            return set()
        result.check_returncode()
        return {int(line) for line in result.stdout.splitlines()}

    def _processes(self, bundles: tuple[Path, ...]) -> list[GranitaProcess]:
        if not bundles:
            return []
        executables = {str(bundle / EXECUTABLE): bundle / EXECUTABLE for bundle in bundles}
        result = subprocess.run(
            ["/bin/ps", "-axo", "pid=,lstart=,comm="], capture_output=True, check=True, text=True,
        )
        processes = []
        for line in result.stdout.splitlines():
            fields = line.strip().split(maxsplit=6)
            if len(fields) == 7 and fields[6] in executables:
                processes.append(GranitaProcess(executables[fields[6]], int(fields[0]), " ".join(fields[1:6])))
        return processes

    def _signal(self, process: GranitaProcess, sent: signal.Signals) -> None:
        if process in self._processes((process.executable.parents[2],)):
            try:
                os.kill(process.pid, sent)
            except ProcessLookupError:
                return


def project_version(project: Path) -> str:
    manifest = (project / "project.yml").read_text()
    versions = re.findall(r"^    MARKETING_VERSION: (\d+\.\d+\.\d+)\s*$", manifest, re.MULTILINE)
    if len(versions) != 1:
        raise InstallError("Expected one shared MARKETING_VERSION in project.yml")
    return versions[0]


def install(
    project: Path,
    destination: Path,
    backup: Path,
    mac: MacOperations,
) -> None:
    expected = project_version(project)
    candidate = project / WORKTREE_APP
    bundles = (destination, candidate)
    if destination.is_symlink() or backup.exists() or backup.is_symlink():
        raise InstallError("Expected a regular destination and an unused backup path")
    previous_version = mac.verify_bundle(destination) if destination.exists() else None
    was_running = mac.is_running(destination)
    mac.check_listener(bundles)
    if previous_version is not None:
        mac.copy_bundle(destination, backup)
        if mac.verify_bundle(backup) != previous_version:
            raise InstallError("Backup version does not match the installed app")
        print(f"Verified backup of Granita {previous_version} at {backup}.")

    staging = Path(tempfile.mkdtemp(prefix=".granita-install-", dir=destination.parent))
    incoming = staging / "Incoming.app"
    displaced = staging / "Previous.app"
    cutover_started = False
    can_remove_staging = False
    try:
        if mac.is_running(candidate):
            mac.stop((candidate,))
        mac.build(project)
        if mac.verify_bundle(candidate) != expected:
            raise InstallError(f"Build version does not match project version {expected}")
        mac.copy_bundle(candidate, incoming)
        if mac.verify_bundle(incoming) != expected:
            raise InstallError(f"Staged build version does not match project version {expected}")
        mac.check_listener(bundles)

        cutover_started = True
        mac.stop(bundles)
        mac.check_listener(())
        if previous_version is not None:
            destination.rename(displaced)
        incoming.rename(destination)
        if mac.verify_bundle(destination) != expected:
            raise InstallError(f"Installed build version does not match project version {expected}")
        mac.launch_and_verify(destination, expected)
        can_remove_staging = True
    except (Exception, KeyboardInterrupt) as error:
        try:
            if cutover_started:
                mac.stop(bundles)
                # The staged bundle's absence records a completed rename even if a signal arrived.
                if not incoming.exists() and destination.exists():
                    destination.rename(staging / "Failed.app")
                if displaced.exists():
                    displaced.rename(destination)
                if previous_version is not None:
                    if mac.verify_bundle(destination) != previous_version:
                        raise InstallError("Restored bundle version does not match the previous app")
                    if was_running:
                        mac.check_listener(())
                        mac.launch_and_verify(destination, previous_version)
            else:
                mac.stop((candidate,))
            can_remove_staging = True
        except (Exception, KeyboardInterrupt) as rollback_error:
            raise InstallError(
                f"{error}. Recovery failed: {rollback_error}. Backup: {backup}. Staging: {staging}."
            ) from error
        detail = ""
        if cutover_started:
            detail = " Previous installation restored." if previous_version is not None else " Failed installation removed."
        raise InstallError(f"{(str(error) or 'Installation interrupted').rstrip('.')}.{detail}") from error
    finally:
        if can_remove_staging:
            try:
                shutil.rmtree(staging)
            except OSError as error:
                print(f"Could not remove staging directory {staging}: {error}", file=sys.stderr)


def interrupt(signum: int, frame: FrameType | None) -> None:
    raise KeyboardInterrupt


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Run from the checkout you want to install. The verified backup path is printed before restart.",
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", help="show the install plan (default)")
    mode.add_argument(
        "--apply",
        action="store_true",
        help="install the build and briefly interrupt active reviews and connections",
    )
    arguments = parser.parse_args()
    project = Path(__file__).resolve().parents[1]
    mac = Mac()
    try:
        if not arguments.apply:
            expected = project_version(project)
            previous = mac.verify_bundle(INSTALLED_APP) if INSTALLED_APP.exists() else "none"
            print(f"Installed version: {previous}. Worktree version: {expected}.")
            print("Would build with make run-mac and verify a backup of any previous app.")
            print(f"Would install at {INSTALLED_APP}, restart, and verify HTTPS health on port {PORT}.")
            print("Run with --apply to install and restart Granita.")
            return 0

        signal.signal(signal.SIGTERM, interrupt)
        lock_path = Path(tempfile.gettempdir()) / "granita-install.lock"
        with lock_path.open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise InstallError("Another Granita installation is running") from error
            backup = Path(tempfile.mkdtemp(prefix="granita-backup-")) / "Granita.app"
            install(project, INSTALLED_APP, backup, mac)
    except (InstallError, OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt) as error:
        print(str(error) or "Installation interrupted", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
