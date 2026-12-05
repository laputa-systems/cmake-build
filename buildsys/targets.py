"""Target descriptions: the targets this repository builds, taken from buildlib."""

from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass
from types import MappingProxyType

from buildlib import targets as shared
from buildlib.targets import MACOS, UnsupportedTargetError

CPU_BASELINES: Mapping[str, str] = MappingProxyType({
    "x86_64-unknown-linux-musl": "x86-64-v3",
    "aarch64-unknown-linux-musl": "armv8-a+crypto",
    "aarch64-apple-darwin": "apple-m1",
})

# The fleet CPU floor: the compiler and rustc flags every target is built with.
CPU_CFLAGS: Mapping[str, tuple[str, ...]] = MappingProxyType({
    "x86_64-unknown-linux-musl": ("-march=x86-64-v3", "-madx", "-maes", "-mpclmul"),
    "aarch64-unknown-linux-musl": ("-march=armv8-a+crypto",),
    "aarch64-apple-darwin": ("-mcpu=apple-m1",),
})
CPU_RUSTFLAGS: Mapping[str, tuple[str, ...]] = MappingProxyType({
    "x86_64-unknown-linux-musl": ("-C", "target-cpu=x86-64-v3", "-C", "target-feature=+adx,+aes,+pclmulqdq"),
    "aarch64-unknown-linux-musl": ("-C", "target-feature=+aes,+sha2"),
    "aarch64-apple-darwin": ("-C", "target-cpu=apple-m1"),
})

LINUX_TRIPLES = ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
DARWIN_TRIPLE = "aarch64-apple-darwin"


@dataclass(frozen=True)
class Target:
    triple: str
    machine: str
    family: str
    executable_format: str
    cpu_baseline: str
    alpine_arch: str
    docker_platform: str
    musl_loader: str
    elf_machine: int
    cpu_cflags: tuple[str, ...]
    cpu_rustflags: tuple[str, ...]
    deployment_target: str = ""

    @property
    def is_macos(self) -> bool:
        return self.family == MACOS


def _adopt(item: shared.Target) -> Target:
    baseline = CPU_BASELINES.get(item.triple)
    if (baseline is None or item.docker_platform is None or item.alpine_arch is None
            or item.musl_loader is None or item.elf_machine is None):
        raise UnsupportedTargetError(f"target not implemented: {item.triple} (supported: {sorted(CPU_BASELINES)})")
    return Target(
        triple=item.triple,
        machine=item.machine,
        family=item.family,
        executable_format=item.executable_format,
        cpu_baseline=baseline,
        cpu_cflags=CPU_CFLAGS[item.triple],
        cpu_rustflags=CPU_RUSTFLAGS[item.triple],
        alpine_arch=item.alpine_arch,
        docker_platform=item.docker_platform,
        musl_loader=item.musl_loader,
        elf_machine=item.elf_machine,
    )


def _darwin() -> Target:
    return Target(
        triple=DARWIN_TRIPLE,
        machine="arm64",
        family=MACOS,
        executable_format="mach-o",
        cpu_baseline=CPU_BASELINES[DARWIN_TRIPLE],
        cpu_cflags=CPU_CFLAGS[DARWIN_TRIPLE],
        cpu_rustflags=CPU_RUSTFLAGS[DARWIN_TRIPLE],
        alpine_arch="",
        docker_platform="",
        musl_loader="",
        elf_machine=0,
        deployment_target="27.0",
    )


TARGETS: Mapping[str, Target] = MappingProxyType(
    {triple: _adopt(shared.target_for_triple(triple)) for triple in LINUX_TRIPLES}
    | {DARWIN_TRIPLE: _darwin()}
)


def target(triple: str) -> Target:
    try:
        return TARGETS[triple]
    except KeyError as error:
        raise UnsupportedTargetError(
            f"target not implemented: {triple} (supported: {sorted(TARGETS)})"
        ) from error


def native_target() -> Target:
    return target(shared.native_target().triple)
