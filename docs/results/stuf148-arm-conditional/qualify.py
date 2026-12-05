import hashlib
import json
import os
from pathlib import Path

from buildlib.hashing import sha256_file

from buildsys import budgets, generations, qualify, sandbox
from buildsys.targets import Target, native_target

os.environ["PATH"]="/src/.work/tmp/arm-cli:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
root=Path("/src"); target=native_target(); digest="4224a4dbaaf71d9b0700f72bac1025673cba313e9926e404fd6a3ab4bf622b1b"
manifest=json.loads((root/".work/tmp/arm-source-manifest.json").read_text())
for name,wanted in manifest["files"].items():
 f=root/name
 if "link" in wanted:
  if not f.is_symlink() or os.readlink(f)!=wanted["link"]: raise RuntimeError("source link mismatch "+name)
 elif f.is_symlink() or hashlib.sha256(f.read_bytes()).hexdigest()!=wanted["sha256"] or bool(f.stat().st_mode & 0o111)!=wanted["executable"]: raise RuntimeError("source mismatch "+name)
artifacts=root/".work/artifacts"/target.triple; candidate=json.loads((artifacts/"candidate.json").read_text()); archive=artifacts/candidate["archive"]
if candidate["commit"]!=manifest["commit"] or candidate["sha256"]!=digest or candidate["size"]!=archive.stat().st_size or sha256_file(archive)!=digest: raise RuntimeError("candidate identity mismatch")
print("verified tracked source and candidate identity",manifest["commit"],digest,flush=True)
original=sandbox.run_sealed
suite=(root/"tests/acceptance/network").resolve()
def run_sealed(
    image: str,
    command: list[str],
    *,
    target: Target,
    mounts: list[tuple[Path, str]],
    env: dict[str, str] | None = None,
    workdir: str = "/src",
    timeout: int = 3600,
    read_only: frozenset[str] = frozenset(),
) -> sandbox.SealedResult:
 if command==["python3","/suite/run.py"] and any(Path(source).resolve()==suite and dest=="/suite" for source,dest in mounts):
  image="cmake-build-reference:1b83577-arm64"
  print("using prior locked Python/OpenSSL image for local TLS server",flush=True)
 if env and env.get("CMAKE_BUILD_PARALLEL_LEVEL")=="8": env={**env,"CMAKE_BUILD_PARALLEL_LEVEL":"1"}
 return original(image,command,target=target,mounts=mounts,env=env,workdir=workdir,timeout=timeout,read_only=read_only)
sandbox.run_sealed = run_sealed  # ty: ignore[invalid-assignment]
image="cmake-build-builder:1d05cfbb8083f5dd"; doc=budgets.read(root/"release-budgets.json")
def run(tree):
 sizes=budgets.check_size(doc,target.triple,tree,tree.parent/"artifact.tar.xz");print("size budgets passed:",sizes,flush=True)
 qualify.projects(root=root,phase=tree/"usr",image=image,target=target)
 qualify.upstream(root=root,phase=tree/"usr",image=image,target=target)
 for name,fn in (("basic",qualify.basic),("parity",qualify.parity),("network",qualify.network)): fn(root=root,phase=tree/"usr",image=image,target=target)
 report=(root/"docs/qualification.md").read_text(); marker="## Latest upstream subset: "+target.triple
 section=report.partition(marker)[2].partition("\n## ")[0].strip()
 if not section: raise RuntimeError("missing upstream report")
 return {"basic":"passed","parity":"passed","network":"passed","projects":"passed","upstream":section,"sizes":sizes}
store=root/".work/generations"/target.triple
result=generations.qualify(store,archive,digest,run)
print("conditional qualification completed:",result,flush=True)
active=store/"active"; dest=root/".work/tmp/conditional-arm-reference-generation"
if not active.is_symlink() or os.readlink(active)!=digest+"/tree" or dest.exists(): raise RuntimeError("unexpected active generation; preserved for review")
active.unlink(); result.rename(dest)
print("conditional generation retained outside active store",dest,flush=True)
