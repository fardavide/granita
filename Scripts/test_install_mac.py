import importlib.util
from pathlib import Path
import shutil
import sys
from types import ModuleType

import pytest


def load_installer() -> ModuleType:
    script = Path(__file__).with_name("install-mac.py")
    spec = importlib.util.spec_from_file_location("granita_install_mac", script)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def write_bundle(bundle: Path, version: str) -> None:
    bundle.mkdir(parents=True)
    (bundle / "version").write_text(version)


class FakeMac:
    def __init__(
        self: "FakeMac",
        built_version: str,
        health_failure: Exception | None,
        installed_bundle: Path,
    ) -> None:
        self.built_version = built_version
        self.health_failure = health_failure
        self.launched: list[str] = []
        self.listener_failure: Exception | None = None
        self.running = {installed_bundle}
        self.stopped: set[Path] = set()

    def build(self: "FakeMac", project: Path) -> None:
        candidate = project / ".build/mac/Build/Products/Debug/Granita.app"
        write_bundle(candidate, self.built_version)
        self.running.add(candidate)

    def check_listener(self: "FakeMac", bundles: tuple[Path, ...]) -> None:
        if not bundles and self.launched and self.listener_failure is not None:
            raise self.listener_failure

    def copy_bundle(self: "FakeMac", source: Path, destination: Path) -> None:
        shutil.copytree(source, destination)

    def is_running(self: "FakeMac", bundle: Path) -> bool:
        return bundle in self.running

    def launch_and_verify(self: "FakeMac", bundle: Path, version: str) -> None:
        assert self.verify_bundle(bundle) == version
        self.launched.append(version)
        self.running.add(bundle)
        if self.health_failure is not None and version == self.built_version:
            raise self.health_failure

    def stop(self: "FakeMac", bundles: tuple[Path, ...]) -> None:
        self.stopped.update(self.running.intersection(bundles))
        self.running.difference_update(bundles)

    def verify_bundle(self: "FakeMac", bundle: Path) -> str:
        return (bundle / "version").read_text()


class TestInstall:
    def test_when_a_foreign_listener_blocks_relaunch_then_restores_the_bundle(
        self: "TestInstall",
        tmp_path: Path,
    ) -> None:
        # given
        installer = load_installer()
        scenario = self.Scenario(
            tmp_path,
            health_failure=installer.InstallError("New app failed health check"),
        )
        scenario.mac.listener_failure = installer.InstallError("Unexpected listener on TCP port 8737")

        # when
        with pytest.raises(installer.InstallError, match="Unexpected listener"):
            installer.install(scenario.project, scenario.destination, scenario.backup, scenario.mac)

        # then
        assert scenario.mac.verify_bundle(scenario.destination) == "0.26.4"
        assert scenario.mac.launched == ["0.26.5"]

    def test_when_new_app_fails_health_check_then_restores_and_restarts_old_app(
        self: "TestInstall",
        tmp_path: Path,
    ) -> None:
        # given
        installer = load_installer()
        scenario = self.Scenario(
            tmp_path,
            health_failure=installer.InstallError("New app failed health check"),
        )

        # when
        with pytest.raises(installer.InstallError, match="health check"):
            installer.install(scenario.project, scenario.destination, scenario.backup, scenario.mac)

        # then
        assert scenario.mac.verify_bundle(scenario.destination) == "0.26.4"
        assert scenario.mac.verify_bundle(scenario.backup) == "0.26.4"
        assert scenario.mac.launched == ["0.26.5", "0.26.4"]
        assert scenario.mac.running == {scenario.destination}

    def test_when_new_app_passes_health_check_then_installs_it_and_keeps_old_bundle_backup(
        self: "TestInstall",
        tmp_path: Path,
    ) -> None:
        # given
        installer = load_installer()
        scenario = self.Scenario(tmp_path)

        # when
        installer.install(scenario.project, scenario.destination, scenario.backup, scenario.mac)

        # then
        assert scenario.mac.verify_bundle(scenario.destination) == "0.26.5"
        assert scenario.mac.verify_bundle(scenario.backup) == "0.26.4"
        assert scenario.mac.launched == ["0.26.5"]
        assert scenario.mac.running == {scenario.destination}

    def test_when_build_version_differs_from_project_then_leaves_old_app_running(
        self: "TestInstall",
        tmp_path: Path,
    ) -> None:
        # given
        installer = load_installer()
        scenario = self.Scenario(tmp_path, built_version="0.26.6")

        # when
        with pytest.raises(installer.InstallError):
            installer.install(scenario.project, scenario.destination, scenario.backup, scenario.mac)

        # then
        assert scenario.mac.verify_bundle(scenario.destination) == "0.26.4"
        assert scenario.mac.is_running(scenario.destination)
        assert scenario.destination not in scenario.mac.stopped

    class Scenario:
        def __init__(
            self: "TestInstall.Scenario",
            directory: Path,
            *,
            built_version: str = "0.26.5",
            health_failure: Exception | None = None,
        ) -> None:
            self.backup = directory / "Granita-backup.app"
            self.destination = directory / "Applications" / "Granita.app"
            self.project = directory / "project"
            self.project.mkdir()
            (self.project / "project.yml").write_text(
                "settingGroups:\n  shared:\n    MARKETING_VERSION: 0.26.5\n"
            )
            write_bundle(self.destination, "0.26.4")
            self.mac = FakeMac(built_version, health_failure, self.destination)
