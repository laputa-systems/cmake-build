"""Install and verify the owned Rust Expat producer that replaces CMake's bundled expat."""

from __future__ import annotations

import re
import shutil
import subprocess
from collections.abc import Mapping
from pathlib import Path

PRODUCER = "expat-parity"
SOURCE_INPUT = "expat-parity-source"
CRATE = "expat-capi"
ARCHIVE = "libexpat_capi.a"
HEADERS = ("expat.h", "expat_external.h")
HEADER_DIRECTORY = Path("crates/expat-oracle/vendor/expat/lib")
CARGO_PROFILE = {"CARGO_PROFILE_RELEASE_DEBUG": "0"}
C_EXPAT_SYMBOLS = frozenset({"XmlPrologStateInit", "XmlInitEncoding", "XmlParseXmlDecl"})
TOOLS = ("cmake", "ctest", "cpack")
PARSERS = ("ctest", "cpack")
PRODUCER_CRATES = frozenset({"expat", "expat_capi"})
BUNDLED_SOURCE = Path("Utilities/cmexpat")


class ExpatError(Exception):
    pass


def configure_options(prefix: Path) -> list[str]:
    return [
        "-DCMAKE_USE_SYSTEM_LIBRARY_EXPAT=ON",
        f"-DEXPAT_INCLUDE_DIR={prefix / 'include'}",
        f"-DEXPAT_LIBRARY={prefix / 'lib' / 'libexpat.a'}",
    ]


def remove_bundled(source: Path) -> None:
    bundled = source / BUNDLED_SOURCE
    if not (bundled / "lib" / "xmlparse.c").is_file():
        raise ExpatError(f"CMake source lacks the bundled C expat at {BUNDLED_SOURCE}")
    shutil.rmtree(bundled)


def archive_members(ar: Path, archive: Path) -> set[str]:
    try:
        result = subprocess.run([str(ar), "t", str(archive)], capture_output=True, text=True, timeout=300, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ExpatError(f"cannot list members of {archive}: {error}") from error
    if result.returncode:
        raise ExpatError(f"cannot list members of {archive}: {result.stderr.strip()}")
    return {line.strip() for line in result.stdout.splitlines() if line.strip()}


def check_shared_runtime(producer: set[str], rustls: set[str]) -> None:
    foreign = sorted(member for member in producer - rustls
                     if member.split(".")[0].split("-")[0] not in PRODUCER_CRATES)
    if foreign:
        raise ExpatError(f"{PRODUCER} and Rustls archives carry different Rust runtimes: {', '.join(foreign)}")


def verify_shared_runtime(ar: Path, prefix: Path, rustls: Path) -> None:
    check_shared_runtime(archive_members(ar, prefix / "lib" / "libexpat.a"), archive_members(ar, rustls))


def defined_symbols(nm: Path, image: Path) -> set[str]:
    try:
        result = subprocess.run(
            [str(nm), "--defined-only", "--format=just-symbols", str(image)],
            capture_output=True, text=True, timeout=300, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ExpatError(f"cannot read symbols of {image}: {error}") from error
    if result.returncode:
        raise ExpatError(f"cannot read symbols of {image}: {result.stderr.strip()}")
    return {line.strip().removeprefix("_") for line in result.stdout.splitlines() if line.strip()}


def check_symbols(images: Mapping[str, set[str]]) -> None:
    for name, symbols in sorted(images.items()):
        c_expat = sorted(symbols & C_EXPAT_SYMBOLS)
        if c_expat:
            raise ExpatError(f"{name} contains C Expat symbols: {', '.join(c_expat)}")
        if "XML_ExpatVersionInfo" not in symbols:
            raise ExpatError(f"{name} does not link an Expat library")
        if name in PARSERS and "XML_ParserCreate" not in symbols:
            raise ExpatError(f"{name} does not link an Expat parser")
        if "XML_ParserCreate" in symbols and not any("expat_capi" in symbol for symbol in symbols):
            raise ExpatError(f"{name} defines XML_ParserCreate without {PRODUCER} symbols")


def verify_tools(nm: Path, binaries: Path) -> None:
    check_symbols({name: defined_symbols(nm, binaries / name) for name in TOOLS})


def check_link_maps(build_tree: Path) -> None:
    for name in TOOLS:
        text = (build_tree / f"{name}.map").read_text(errors="strict")
        members = {Path(path).name for path in re.findall(r"([^\s()]+\.a)\([^()]+\)", text)}
        if "libexpat.a" not in members:
            raise ExpatError(f"{name} link map lacks {PRODUCER} archive members")
        if "libcmexpat.a" in members or "cmexpat" in text:
            raise ExpatError(f"{name} link map contains CMake's bundled expat")


def install(project: Path, archive: Path, prefix: Path, nm: Path) -> None:
    if not archive.is_file():
        raise ExpatError(f"{PRODUCER} static archive was not produced")
    symbols = defined_symbols(nm, archive)
    if "XML_ParserCreate" not in symbols or symbols & C_EXPAT_SYMBOLS:
        raise ExpatError(f"{archive} is not the {PRODUCER} C interface")
    (prefix / "lib").mkdir(parents=True)
    (prefix / "include").mkdir()
    shutil.copyfile(archive, prefix / "lib" / "libexpat.a")
    for header in HEADERS:
        shutil.copyfile(project / HEADER_DIRECTORY / header, prefix / "include" / header)
