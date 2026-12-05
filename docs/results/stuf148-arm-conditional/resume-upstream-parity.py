"""STUF-148 evidence runner: resume ARM upstream and parity on the parked candidate.

Runs the unchanged qualify.upstream and qualify.parity functions against the
extracted, digest-verified candidate. It does not run generations.qualify and
never activates a generation. Child containers are capped by the adapter in
/src/.work/tmp/arm-cli-resume/docker.
"""
import hashlib
import json
import os
import shutil
import tempfile
from pathlib import Path

from buildlib.hashing import sha256_file

from buildsys import package, qualify
from buildsys.inputs import safe_extract, tree_digest
from buildsys.targets import native_target

os.environ["PATH"] = "/src/.work/tmp/arm-cli-resume:/src/.work/tmp/arm-cli:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
root = Path("/src")
target = native_target()
digest = "4224a4dbaaf71d9b0700f72bac1025673cba313e9926e404fd6a3ab4bf622b1b"
manifest = json.loads((root / ".work/tmp/arm-source-manifest.json").read_text())
for name, wanted in manifest["files"].items():
    f = root / name
    if "link" in wanted:
        if not f.is_symlink() or os.readlink(f) != wanted["link"]:
            raise RuntimeError("source link mismatch " + name)
    elif (f.is_symlink() or hashlib.sha256(f.read_bytes()).hexdigest() != wanted["sha256"]
          or bool(f.stat().st_mode & 0o111) != wanted["executable"]):
        raise RuntimeError("source mismatch " + name)
artifacts = root / ".work/artifacts" / target.triple
candidate = json.loads((artifacts / "candidate.json").read_text())
archive = artifacts / candidate["archive"]
if (candidate["commit"] != manifest["commit"] or candidate["sha256"] != digest
        or candidate["size"] != archive.stat().st_size or sha256_file(archive) != digest):
    raise RuntimeError("candidate identity mismatch")
print("verified tracked source and candidate identity", manifest["commit"], digest, flush=True)
image = "cmake-build-builder:1d05cfbb8083f5dd"
with tempfile.TemporaryDirectory(prefix="arm-resume-candidate-", dir=root / ".work/tmp") as temporary:
    copied = Path(temporary) / "artifact.tar.xz"
    shutil.copyfile(archive, copied)
    if sha256_file(copied) != digest:
        raise RuntimeError("archive changed while copying")
    package.inspect(copied)
    tree = safe_extract(copied, Path(temporary) / "tree")
    before = tree_digest(tree)
    qualify.upstream(root=root, phase=tree / "usr", image=image, target=target)
    print("ARM upstream: passed", flush=True)
    qualify.parity(root=root, phase=tree / "usr", image=image, target=target)
    print("ARM parity: passed", flush=True)
    if tree_digest(tree) != before or sha256_file(copied) != digest:
        raise RuntimeError("qualification changed the candidate")
print("ARM upstream and parity resume completed for", digest, flush=True)
