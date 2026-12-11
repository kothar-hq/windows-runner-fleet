"""The compose files keep a fleet safe, and Test-FleetCompose keeps its test isolated from the running fleet.

The files take every owner-specific value from the environment the module sets (PLT-0002), so these checks read the
YAML and the module's source without docker. They came from zippy1981/windows-nano-demos' tests/test_compose.py; the
checks of that repository's own fleet.psd1 and wrapper scripts stayed there.
"""

from __future__ import annotations

import ipaddress
import re
from pathlib import Path
from typing import Any

import pytest
import yaml

ROOT = Path(__file__).resolve().parent.parent
COMPOSE_DIR = ROOT / "compose"
WORKFLOWS_DIR = ROOT / ".github" / "workflows"
PIPE = r"\\.\pipe\docker_engine"
# OP-0002: the runner image's job-started hook reads the host's free space through a named volume, mounted read-only
DISK_PROBE = {"type": "volume", "source": "disk-probe", "target": r"C:\fleet-disk-probe", "read_only": True}
RUNNERS = [f"runner{i}" for i in range(1, 6)]
COMPOSE_FILES = ["compose.yaml", "compose.runners.yaml", "compose.ci.yaml", "compose.nocache.yaml"]


class _ComposeLoader(yaml.SafeLoader):
    """SafeLoader that also reads Compose's !override and !reset merge tags as plain values."""


def _plain(loader: yaml.SafeLoader, suffix: str, node: yaml.Node) -> Any:
    if isinstance(node, yaml.SequenceNode):
        value: Any = loader.construct_sequence(node, deep=True)
    elif isinstance(node, yaml.MappingNode):
        value = loader.construct_mapping(node, deep=True)
    else:
        value = loader.construct_scalar(node)
    return {"!reset": value} if suffix == "reset" else value


_ComposeLoader.add_multi_constructor("!", _plain)


def load_compose(name: str) -> dict[str, Any]:
    return yaml.load((COMPOSE_DIR / name).read_text(encoding="utf-8"), Loader=_ComposeLoader)


def default(value: str) -> str:
    """The value Compose uses when the variable is unset: ${VAR:-default} -> default."""
    return re.sub(r"\$\{\w+:-([^}]*)\}", r"\1", value)


def required(variable: str) -> str:
    """The start of a Compose reference that fails when the variable is unset."""
    return f"${{{variable}:?"


FLEET = load_compose("compose.yaml")
CI = load_compose("compose.ci.yaml")
NOCACHE = load_compose("compose.nocache.yaml")
SERVICES = FLEET["services"]
CACHE = SERVICES["artifact-cache"]
NETWORK = FLEET["networks"]["fleet"]
CACHE_IP = ipaddress.ip_address(default(CACHE["networks"]["fleet"]["ipv4_address"]))
SUBNET = ipaddress.ip_network(default(NETWORK["ipam"]["config"][0]["subnet"]))


# --- compose.yaml ---


def test_fleet_has_the_cache_and_five_runners() -> None:
    assert sorted(SERVICES) == sorted(["artifact-cache", *RUNNERS])


@pytest.mark.parametrize("variable", ["FLEET_PROJECT", "RUNNER_IMAGE", "RUNNER_REPO", "FLEET_NETWORK"])
def test_fleet_requires_the_owner_specific_settings(variable: str) -> None:
    text = (COMPOSE_DIR / "compose.yaml").read_text(encoding="utf-8")
    assert required(variable) in text, f"{variable} must be required, so a raw compose up never guesses an owner"
    assert not re.search(rf"\$\{{{variable}:-", text), f"{variable} must have no default"


@pytest.mark.parametrize("file", COMPOSE_FILES)
def test_compose_files_name_no_owner(file: str) -> None:
    text = (COMPOSE_DIR / file).read_text(encoding="utf-8")
    assert not re.search(r"zippy1981|windows-nano|DEARING", text), "owner-specific values belong in the config file"


@pytest.mark.parametrize("runner", RUNNERS)
class TestRunner:
    def test_uses_process_isolation_and_the_docker_pipe(self, runner: str) -> None:
        service = SERVICES[runner]
        assert service["isolation"] == "process", "the docker pipe can only be mounted with process isolation"
        pipes = [v for v in service["volumes"] if v["type"] == "npipe"]
        assert [(default(v["source"]), v["target"]) for v in pipes] == [(PIPE, PIPE)]

    def test_has_no_bind_mounts(self, runner: str) -> None:
        binds = [v for v in SERVICES[runner]["volumes"] if v.get("type") not in ("npipe", "volume")]
        assert not binds, f"{runner} must not bind-mount host folders: {binds}"

    def test_restarts_and_waits_for_a_healthy_cache(self, runner: str) -> None:
        service = SERVICES[runner]
        assert service["restart"] == "unless-stopped"
        assert service["depends_on"] == {"artifact-cache": {"condition": "service_healthy"}}
        assert service["networks"] == ["fleet"]

    def test_token_comes_from_the_environment(self, runner: str) -> None:
        token = SERVICES[runner]["environment"]["RUNNER_TOKEN"]
        assert re.fullmatch(r"\$\{RUNNER_TOKEN(:-)?\}", token), f"{runner} has a literal registration token"

    def test_gets_the_cache_address(self, runner: str) -> None:
        env = SERVICES[runner]["environment"]
        assert ipaddress.ip_address(default(env["ARTIFACT_CACHE_IP"])) == CACHE_IP
        assert env["ARTIFACT_CACHE_NETWORK"] == NETWORK["name"]

    def test_name_comes_from_the_module(self, runner: str) -> None:
        number = runner.removeprefix("runner")
        assert SERVICES[runner]["environment"]["RUNNER_NAME"].startswith(required(f"RUNNER_NAME_{number}"))

    def test_can_join_a_runner_group(self, runner: str) -> None:
        assert SERVICES[runner]["environment"]["RUNNER_GROUP"] == "${RUNNER_GROUP:-}"


def test_cache_has_a_fixed_address_inside_the_fleet_subnet() -> None:
    assert NETWORK["driver"] == "nat"
    assert CACHE_IP in SUBNET
    assert ipaddress.ip_address(default(NETWORK["ipam"]["config"][0]["gateway"])) in SUBNET
    assert "artifact-cache" in CACHE["networks"]["fleet"]["aliases"]


def test_cache_has_a_healthcheck_on_healthz() -> None:
    assert "http://localhost:8080/healthz" in CACHE["healthcheck"]["test"]


@pytest.mark.parametrize("target", [r"C:\cache", r"C:\caddy-data"])
def test_cache_keeps_its_folders_on_the_host(target: str) -> None:
    (mount,) = [v for v in CACHE["volumes"] if v["target"] == target]
    assert mount["type"] == "bind"
    assert mount["source"].startswith("${CACHE_ROOT:-")


@pytest.mark.parametrize("runner", RUNNERS)
def test_nocache_override_drops_every_runners_cache_dependency(runner: str) -> None:
    assert NOCACHE["services"][runner]["depends_on"] == {"!reset": {}}


def test_nocache_override_only_touches_runners() -> None:
    assert sorted(NOCACHE["services"]) == RUNNERS


# --- compose.ci.yaml and Test-FleetCompose ---


@pytest.mark.parametrize("service", sorted(CI["services"]))
def test_ci_overrides_never_restart(service: str) -> None:
    assert CI["services"][service]["restart"] == "no"


def test_ci_cache_uses_throwaway_volumes_not_host_folders() -> None:
    volumes = CI["services"]["artifact-cache"]["volumes"]
    assert {v["target"] for v in volumes} == {r"C:\cache", r"C:\caddy-data"}
    assert all(v["type"] == "volume" for v in volumes)
    assert "!override" in (COMPOSE_DIR / "compose.ci.yaml").read_text(encoding="utf-8"), "replace, don't merge"


def test_ci_runner_checks_connectivity_instead_of_registering() -> None:
    command = " ".join(CI["services"]["runner1"]["entrypoint"])
    assert "start.ps1" not in command
    assert "docker version" in command
    assert "runner check passed" in command


MODULE = (ROOT / "RunnerFleet.psm1").read_text(encoding="utf-8")


def _function(name: str) -> str:
    """The source of one function in the RunnerFleet module."""
    match = re.search(
        rf"^function {re.escape(name)} \{{.*?(?=^function |^Export-ModuleMember)", MODULE, re.MULTILINE | re.DOTALL
    )
    assert match, f"RunnerFleet.psm1 has no function {name}"
    return match.group(0)


def _ps_default(function: str, name: str) -> str:
    match = re.search(rf"\[string\]\${name}\s*=\s*'([^']+)'", _function(function))
    assert match, f"{function} has no default for -{name}"
    return match.group(1)


COMPOSE_TEST_FUNCTION = "Test-FleetCompose"
CLEANUP_FUNCTIONS = ["Remove-FleetTestProject", "Remove-StaleFleetTestProject"]


def test_ci_starts_only_runner1() -> None:
    assert set(CI["services"]) == {"artifact-cache", "runner1"}
    script = _function(COMPOSE_TEST_FUNCTION)
    for other in RUNNERS[1:]:
        assert other not in script


def test_ci_test_uses_a_different_subnet_from_the_default_fleet() -> None:
    subnet = ipaddress.ip_network(_ps_default(COMPOSE_TEST_FUNCTION, "Subnet"))
    assert not subnet.overlaps(SUBNET), "a CI run must not collide with a running fleet's network"
    assert ipaddress.ip_address(_ps_default(COMPOSE_TEST_FUNCTION, "CacheIp")) in subnet
    assert ipaddress.ip_address(_ps_default(COMPOSE_TEST_FUNCTION, "Gateway")) in subnet


def test_ci_test_removes_stale_projects_before_starting() -> None:
    body = _function(COMPOSE_TEST_FUNCTION).split("\n    try {", 1)[0]
    assert "\n    Remove-StaleFleetTestProject " in body, "remove a cancelled run's leftovers before starting"


def test_ci_test_has_a_cleanup_only_mode_for_test_projects() -> None:
    text = _function(COMPOSE_TEST_FUNCTION)
    assert "[switch]$CleanupOnly" in text
    assert "[ValidatePattern('^ci-compose-')]" in text, "-Project must be a test project"


@pytest.mark.parametrize("function", CLEANUP_FUNCTIONS)
def test_ci_test_cleanup_only_touches_test_projects(function: str) -> None:
    assert "$script:TestProjectPrefix = 'ci-compose-'" in MODULE
    assert "StartsWith($script:TestProjectPrefix)" in _function(function), f"{function} must check the prefix"
    assert not default(NETWORK["name"]).startswith("ci-compose-"), "a fleet's network must never match the prefix"
    assert "prune" not in _function(function), "never prune on a shared host"


def test_compose_binary_is_pinned_by_version_and_sha256() -> None:
    assert re.search(r"\$script:ComposeVersion = 'v\d+\.\d+\.\d+'", MODULE)
    assert re.search(r"\$script:ComposeSha256 = '[0-9a-f]{64}'", MODULE)


# --- The end-to-end job in ci.yml: like windows-nano-demos' Compose files workflow, it cleans up when cancelled ---

E2E_STEPS = yaml.safe_load((WORKFLOWS_DIR / "ci.yml").read_text(encoding="utf-8"))["jobs"]["compose-e2e"]["steps"]


def _e2e_runs(flag: str | None = None) -> list[dict[str, Any]]:
    steps = [s for s in E2E_STEPS if COMPOSE_TEST_FUNCTION in s.get("run", "")]
    return [s for s in steps if flag is None or flag in s["run"]]


def test_e2e_cleans_up_even_when_cancelled() -> None:
    (cleanup,) = _e2e_runs("-CleanupOnly")
    assert "always()" in cleanup.get("if", ""), "the cleanup step must run on failure and cancellation"
    assert E2E_STEPS.index(cleanup) == len(E2E_STEPS) - 1, "clean up after the test, as the last step"


def test_e2e_project_names_differ_between_attempts() -> None:
    projects = {s["env"]["PROJECT"] for s in _e2e_runs()}
    assert projects == {"ci-compose-${{ github.run_id }}-${{ github.run_attempt }}"}


# --- Runners for other repositories (compose.runners.yaml, Start-RepoRunner) ---

REPO_RUNNERS = load_compose("compose.runners.yaml")
REPO_SERVICES = REPO_RUNNERS["services"]


def test_repo_runners_file_starts_only_runners() -> None:
    assert sorted(REPO_SERVICES) == RUNNERS, "the cache belongs to the fleet; this file must not start another one"


def test_repo_runners_join_the_fleet_network() -> None:
    network = REPO_RUNNERS["networks"]["fleet"]
    assert network["external"] is True, "join the fleet's network, never create a second one on its subnet"
    assert network["name"] == NETWORK["name"]


@pytest.mark.parametrize(
    "variable", ["FLEET_PROJECT", "RUNNER_REPO", "RUNNER_NAME_PREFIX", "RUNNER_IMAGE", "FLEET_NETWORK"]
)
def test_repo_runners_require_their_settings(variable: str) -> None:
    text = (COMPOSE_DIR / "compose.runners.yaml").read_text(encoding="utf-8")
    assert required(variable) in text, f"{variable} must be required, so the runners never default to the fleet's"


@pytest.mark.parametrize("runner", RUNNERS)
class TestRepoRunner:
    def test_uses_process_isolation_and_the_docker_pipe(self, runner: str) -> None:
        service = REPO_SERVICES[runner]
        assert service["isolation"] == "process"
        pipes = [v for v in service["volumes"] if v["type"] == "npipe"]
        assert [(default(v["source"]), v["target"]) for v in pipes] == [(PIPE, PIPE)]

    def test_has_no_bind_mounts(self, runner: str) -> None:
        binds = [v for v in REPO_SERVICES[runner]["volumes"] if v.get("type") not in ("npipe", "volume")]
        assert not binds, f"{runner} must not bind-mount host folders: {binds}"

    def test_token_comes_from_the_environment(self, runner: str) -> None:
        token = REPO_SERVICES[runner]["environment"]["RUNNER_TOKEN"]
        assert re.fullmatch(r"\$\{RUNNER_TOKEN(:-)?\}", token)

    def test_gets_the_fleet_cache_address(self, runner: str) -> None:
        env = REPO_SERVICES[runner]["environment"]
        assert ipaddress.ip_address(default(env["ARTIFACT_CACHE_IP"])) == CACHE_IP
        assert env["ARTIFACT_CACHE_NETWORK"] == NETWORK["name"]

    def test_name_is_the_prefix_and_its_number(self, runner: str) -> None:
        name = REPO_SERVICES[runner]["environment"]["RUNNER_NAME"]
        assert name.startswith(required("RUNNER_NAME_PREFIX")) and name.endswith("}" + runner.removeprefix("runner"))


# --- Set-RunnerCount scales runner services only, and drains through Stop-ActionRunner ---


@pytest.mark.parametrize("file", ["compose.yaml", "compose.runners.yaml"])
def test_set_runner_count_matches_every_runner_service_and_nothing_else(file: str) -> None:
    match = re.search(r"\$service -match '([^']+)'", _function("Set-RunnerCount"))
    assert match, "Set-RunnerCount selects services by a pattern"
    for service in load_compose(file)["services"]:
        assert bool(re.match(match.group(1), service)) == service.startswith("runner"), f"{file}: {service}"


def test_set_runner_count_stops_through_the_draining_stop_function() -> None:
    assert "Stop-ActionRunner " in _function("Set-RunnerCount")
    assert "docker stop" not in _function("Set-RunnerCount"), "stop runners only after they finish their jobs"


@pytest.mark.parametrize("function", ["Set-RunnerCount", "Stop-ActionRunner"])
def test_scaling_and_stopping_keep_to_the_configured_prefix(function: str) -> None:
    assert "Prefix" in _function(function), "never touch containers outside the configured prefix"


# --- The disk-space guard (OP-0002) ---

RUNNER_FILES = ["compose.yaml", "compose.runners.yaml"]


@pytest.mark.parametrize("file", RUNNER_FILES)
@pytest.mark.parametrize("runner", RUNNERS)
class TestDiskProbe:
    def test_mounts_the_probe_read_only(self, file: str, runner: str) -> None:
        volumes = load_compose(file)["services"][runner]["volumes"]
        assert DISK_PROBE in volumes, "the job-started hook reads the host's free space through it"
        others = [v for v in volumes if v.get("type") == "volume" and v != DISK_PROBE]
        assert not others, f"{runner} should mount no other volume: {others}"

    def test_gets_the_free_space_minimum(self, file: str, runner: str) -> None:
        env = load_compose(file)["services"][runner]["environment"]
        assert env["FLEET_MIN_FREE_GB"] == "${FLEET_MIN_FREE_GB:-20}"

    def test_gets_the_warning_level(self, file: str, runner: str) -> None:
        env = load_compose(file)["services"][runner]["environment"]
        assert env["FLEET_WARN_FREE_GB"] == "${FLEET_WARN_FREE_GB:-40}", "the same default as the image's hook (OP-0002)"

    def test_gets_runner_count_only_when_the_module_sets_it(self, file: str, runner: str) -> None:
        env = load_compose(file)["services"][runner]["environment"]
        # A null value: Compose takes it from the environment and leaves it out when unset, so one runner per container
        # (where the module sets nothing) renders the environment it always had. A ":-1" default would change it.
        assert "RUNNER_COUNT" in env and env["RUNNER_COUNT"] is None


@pytest.mark.parametrize("file", RUNNER_FILES)
def test_runner_files_pass_the_same_free_space_and_count_settings(file: str) -> None:
    envs = {name: load_compose(file)["services"][name]["environment"] for name in RUNNERS}
    for variable in ("FLEET_MIN_FREE_GB", "FLEET_WARN_FREE_GB", "RUNNER_COUNT"):
        assert len({repr(env.get(variable, "<missing>")) for env in envs.values()}) == 1, f"{file}: {variable} differs"


def test_ci_runner_reports_the_warning_level() -> None:
    command = " ".join(CI["services"]["runner1"]["entrypoint"])
    assert "FLEET_WARN_FREE_GB" in command


def test_module_gets_the_environment_variables_from_one_place() -> None:
    body = _function("Get-FleetComposeEnvironment")
    for variable in ("FLEET_WARN_FREE_GB", "RUNNER_COUNT"):
        assert variable in body, f"Get-FleetComposeEnvironment must set {variable} for the compose files"
    assert "-gt 1" in body, "RUNNER_COUNT is set only above one runner per container"


@pytest.mark.parametrize("file", RUNNER_FILES)
def test_probe_is_a_named_volume_of_the_project(file: str) -> None:
    assert load_compose(file)["volumes"]["disk-probe"] == {}, "a named volume, so it lives under Docker's data root"


def test_ci_runner_checks_the_disk_probe() -> None:
    command = " ".join(CI["services"]["runner1"]["entrypoint"])
    assert DISK_PROBE["target"] in command


@pytest.mark.parametrize("function", ["Start-RunnerFleet", "Start-RepoRunner", "Set-RunnerCount"])
def test_start_and_scale_functions_check_the_disk(function: str) -> None:
    text = _function(function)
    assert "Assert-FleetDiskSpace" in text
    assert "[switch]$SkipDiskCheck" in text


def _code(text: str) -> str:
    """PowerShell without its comment lines, and without the advice never to prune."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#")).replace(
        "never docker prune", ""
    )


# Removing an environment variable (the registration token) is fine; files, images and containers are not.
DELETES = r"docker\s+(\w+\s+)?prune|Remove-Item(?!\s+Env:)|docker\s+(rm|rmi)\b"


@pytest.mark.parametrize(
    "function",
    ["Test-FleetDiskSpace", "Assert-FleetDiskSpace", "Start-RunnerFleet", "Start-RepoRunner", "Set-RunnerCount"],
)
def test_disk_check_never_prunes_or_deletes(function: str) -> None:
    assert not re.search(DELETES, _code(_function(function))), f"{function} must only read"


def test_module_never_prunes() -> None:
    assert not re.search(r"docker\s+(\w+\s+)?prune", _code(MODULE)), "never prune on a shared host"
