##! Stage CMake tools and build and inspect the distribution archive.

use archive
use common
use hashing
use inputs_lib
use release_assets

## The package metadata member relative to the archive root.
export const ARTIFACT = "usr/share/doc/cmake-build/artifact.json"

proc safe_link(name: Str, target: Str) -> Result[Unit, Error] {
  if target == "" or target.starts_with("/") {
    fail f"unsafe symlink {name}: {target}"
  }
  let parts = name.split(separator: "/")
  var parents: List[Str] = []
  if parts.len() >= 2 {
    let parent_parts = parts[0..parts.len() - 1]
    parents = parent_parts[1..parent_parts.len()]
  }
  for part in target.split(separator: "/") {
    if part == "" or part == "." {
      continue
    }
    if part == ".." {
      if parents.len() == 0 {
        fail f"escaping symlink {name}: {target}"
      }
      parents = parents[0..parents.len() - 1]
    } else {
      parents += [part]
    }
  }
  Ok(())
}

proc directory_entry() -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("type", "directory")
  entry = entry.set("mode", 0o755)
  entry
}

proc file_entry(mode: Int, size: Int, sha256: Str) -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("type", "file")
  entry = entry.set("mode", mode)
  entry = entry.set("size", size)
  entry = entry.set("sha256", sha256)
  entry
}

proc symlink_entry(target: Str) -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("type", "symlink")
  entry = entry.set("mode", 0o777)
  entry = entry.set("target", target)
  entry
}

proc classify(type_name: Str) -> Bool {
  type_name == "file"
}

proc materialise(
  source: Path,
  copy: Path,
  prefix: Str,
  files: Map[Any],
) -> Result[Map[Any], Error] {
  var result = files
  let children = fs.children(source)? |> sort-by .name |> collect()
  for child in children {
    let name = f"{prefix}/{child.name}"
    if name == ARTIFACT or (prefix == "usr" and (child.name == "phase.json" or child.name == "state.json")) {
      continue
    }
    let info = fs.stat(child.path, follow_symlinks: false)?
    let destination = copy / child.name
    if info.kind == "dir" {
      result = result.set(name, directory_entry())
      destination.mkdir()?
      result = materialise(child.path, destination, name, result)?
    } else if info.kind == "file" {
      let mode = if info.mode.bit_and(0o111) != 0 { 0o755 } else { 0o644 }
      let _ = fs.copy_file(child.path, destination, overwrite: true, mode: mode)?
      destination.chmod(mode)?
      let digest = hashing.digest_file(destination)?
      result = result.set(name, file_entry(mode, digest.size, digest.sha256))
    } else if info.kind == "symlink" {
      let target_path = child.path.readlink()?
      let target = match target_path.bytes().utf8() {
        Ok(text) => text
        Err(_) => { fail f"unsupported file type: {name}" }
      }
      safe_link(name, target)?
      fs.symlink(Path(target), destination)?
      result = result.set(name, symlink_entry(target))
    } else {
      fail f"unsupported file type: {name}"
    }
  }
  Ok(result)
}

## Create the deterministic archive with its metadata and inventory.
export proc create(stage: Path, destination: Path, metadata: Map[Any], epoch: Int) -> Result[Unit, Error] {
  if common.is_symlink(stage) or !common.is_dir(stage) {
    fail "staging directory is missing or a symlink"
  }
  if "files" in metadata {
    fail "metadata must not supply its own file inventory"
  }
  destination.parent().mkdir(parents: true)?
  let scratch = common.mkdtemp(".package-", destination.parent())?
  defer scratch.remove(missing_ok: true)
  let tree = scratch / "tree"
  tree.mkdir(parents: true)?
  var files: Map[Any] = {}
  files = files.set("usr", directory_entry())
  files = materialise(stage, tree, "usr", files)?
  for parent in ["usr/share", "usr/share/doc", "usr/share/doc/cmake-build"] {
    if parent in files {
      let kind = match files.get(parent) ?? null {
        entry is Map[Any] => entry.get("type") ?? null
        else => null
      }
      if kind != "directory" {
        fail f"artifact parent is not a directory: {parent}"
      }
    } else {
      files = files.set(parent, directory_entry())
    }
  }
  var document = metadata
  document = document.set("files", files)
  let artifact = tree / "share/doc/cmake-build/artifact.json"
  artifact.parent().mkdir(parents: true)?
  common.write_json_sorted(artifact, document)?
  match release_assets.create_archive(tree, destination, epoch, prefix: "usr") {
    Ok(_) => Ok(())
    Err(failure) => { fail failure.message }
  }
}

proc is_metadata(value: Any) -> Bool {
  match value {
    fields is Map[Any] => true
    else => false
  }
}

proc entry_int(entry: Map[Any], key: Str) -> Result[Int, Error] {
  match entry.get(key) ?? null {
    number is Int => Ok(number)
    else => { fail "package inventory does not match its contents" }
  }
}

proc inventory_matches(declared: Any, actual: Map[Any]) -> Bool {
  let fields = match declared {
    value is Map[Any] => value
    else => { return false }
  }
  if (json.encode(fields) ?? "") != (json.encode(actual) ?? "") {
    return false
  }
  for entry in fields {
    let item = match entry.value {
      value is Map[Any] => value
      else => { return false }
    }
    if entry_int(item, "mode") is Err(_) {
      return false
    }
    let kind = match item.get("type") ?? null {
      text is Str => text
      else => ""
    }
    if kind == "file" and entry_int(item, "size") is Err(_) {
      return false
    }
  }
  true
}

proc member_name(entry: archive.EntryKind, raw: Str) -> Str {
  if entry == .Directory and raw.ends_with("/") {
    raw[0..raw.count_chars() - 1]
  } else {
    raw
  }
}

## Validate and decode a package archive, returning its embedded metadata.
export proc inspect_package(archive_path: Path) -> Result[Map[Any], Error] {
  let entries = match try { archive.list(archive_path, .Tar, compression: .Xz)?.collect() } {
    Ok(items) => items,
    Err(failure) => { fail f"invalid package: {failure.message}" }
  }
  var seen: Set[Str] = set.empty()
  for entry in entries {
    let name = member_name(entry.kind, entry.path.display())
    let parts = [part for part in name.split(separator: "/") if part != "" and part != "."]
    if name == "" or name.starts_with("/") or ".." in parts or parts.len() == 0 or parts[0] != "usr" or name in seen {
      fail f"invalid or duplicate archive member: {name}"
    }
    seen = seen.add(name)
  }
  let temporary = fs.tempdir()?
  let tree = temporary.host_path()? / "tree"
  tree.mkdir(parents: true)?
  match archive.extract(archive_path, tree, .Tar, compression: .Xz, collision: .Replace,
                        links: .Contained, special: .Refuse, modes: .Plain) {
    Ok(_) => {}
    Err(failure) => { fail f"invalid package: {failure.message}" }
  }
  var actual: Map[Any] = {}
  var artifact_value: Map[Any]? = null
  for entry in entries {
    let name = member_name(entry.kind, entry.path.display())
    let mode = entry.mode ?? 0
    match entry.kind {
      archive.EntryKind.Directory => {
        actual = actual.set(name, directory_entry_with_mode(mode))
      }
      archive.EntryKind.Symlink => {
        let link_path = entry.link_name ?? Path("")
        let target = link_path.display()
        safe_link(name, target)?
        actual = actual.set(name, symlink_entry_mode(mode, target))
      }
      archive.EntryKind.File => {
        let content = match (tree / name).read_bytes() {
          Ok(value) => value
          Err(_) => { fail f"missing archive data: {name}" }
        }
        if name == ARTIFACT {
          let decoded = match json.decode(content.utf8()?) {
            Ok(value) => value
            Err(failure) => { fail f"invalid package: {failure.message}" }
          }
          if !is_metadata(decoded) {
            fail "package inventory does not match its contents"
          }
          artifact_value = decoded.require(Map[Any])?
        } else {
          actual = actual.set(name, file_entry(mode, content.len(), hash.sha256(content).hex()))
        }
      }
      else => {
        fail f"unsupported archive member: {name}"
      }
    }
  }
  if let artifact = artifact_value {
    if inventory_matches(artifact.get("files") ?? null, actual) {
      return Ok(artifact)
    }
  }
  fail "package inventory does not match its contents"
}

proc directory_entry_with_mode(mode: Int) -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("type", "directory")
  entry = entry.set("mode", mode)
  entry
}

proc symlink_entry_mode(mode: Int, target: Str) -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("type", "symlink")
  entry = entry.set("mode", mode)
  entry = entry.set("target", target)
  entry
}

proc copy_preserving(source: Path, destination: Path) -> Result[Unit, Error] {
  let info = fs.stat(source, follow_symlinks: true)?
  let mode = info.mode.bit_and(0o777)
  let _ = fs.copy_file(source, destination, overwrite: true, mode: mode)?
  destination.chmod(mode)?
  Ok(())
}

## Stage CMake tools and their relocatable resources.
export proc stage(
  cmake_phase: Path,
  directory: Path,
  target: Str,
  version: Str,
  licenses: Path,
  notice: Path,
) -> Result[Unit, Error] {
  let source = cmake_phase / "source"
  let binary = directory / "bin"
  binary.mkdir(parents: true)?
  for name in ["cmake", "ctest", "cpack"] {
    let executable = cmake_phase / "build/bin" / name
    if !common.is_file(executable) {
      fail f"built {name} executable is missing"
    }
    copy_preserving(executable, binary / name)?
  }
  let parts = version.split(separator: ".")
  let major_minor = f"{parts[0]}.{parts[1]}"
  let resources = directory / "share" / f"cmake-{major_minor}"
  resources.mkdir(parents: true)?
  fs.symlink(Path(resources.name()), resources.parent() / "cmake")?
  for name in ["Help", "Modules", "Templates"] {
    let _ = fs.copy_tree(source / name, resources / name, follow_symlinks: false)?
  }
  let notices = directory / "share/doc/cmake-build"
  notices.mkdir(parents: true)?
  for name in ["LICENSE.rst", "CONTRIBUTORS.rst"] {
    copy_preserving(source / name, notices / name)?
  }
  copy_preserving(notice, notices / "NOTICE")?
  let _ = fs.copy_tree(licenses, notices / "licenses", follow_symlinks: false)?
  var artifact: Map[Any] = {}
  artifact = artifact.set("cmake_version", version)
  artifact = artifact.set("target", target)
  artifact = artifact.set("qualification", "pending")
  common.write_json_sorted(notices / "artifact.json", artifact)?
  Ok(())
}
