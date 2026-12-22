##! Verified content-addressed acquisition of locked build inputs.

use archive
use common
use hashing
use locks
use safe_extract
use targets_lib

## Allowed input roles.
export const ROLES = ["source", "build-source", "reference", "test"]
## The target value that selects an input for every target.
export const ALL_TARGETS = "all"

## The validated bootstrap lock contents.
export type BootstrapLock = {
  builder_base: Str,
  reference_image: Str,
  bootstrap_cmake_version: Str,
  targets: Map[List[locks.Input]],
}

## The content-addressed input cache.
export type Cache = {root: Path, offline: Bool}

## One verified patch in the ordered inventory.
export type Patch = {name: Str, sha256: Str, content: Bytes}

proc require_text(value: Any, message: Str) -> Result[Str, Error] {
  match value {
    text is Str if text != "" => Ok(text)
    else => { fail message }
  }
}

proc repository_input(item: locks.Input, source: Str) -> Result[locks.Input, Error] {
  if let role = item.role {
    if !(role in ROLES) {
      fail f"{item.name}: unknown role {role}"
    }
  } else {
    fail f"{item.name}: unknown role"
  }
  if let target = item.target {
    if target != ALL_TARGETS and !(target in targets_lib.TRIPLES) {
      fail f"{item.name}: unknown target {target}"
    }
  } else {
    fail f"{item.name}: unknown target"
  }
  if item.size == null {
    fail f"{source}: {item.name} must pin a size"
  }
  Ok(item)
}

## Load and validate `sources.lock.json`.
export proc load_sources(path: Path) -> Result[List[locks.Input], Error] {
  let found = match locks.load_sources(path) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  var result: List[locks.Input] = []
  for item in found.inputs {
    result += [repository_input(item, path.display())?]
  }
  Ok(result)
}

proc object_field(value: Any, message: Str) -> Result[Map[Any], Error] {
  match value {
    fields is Map[Any] => Ok(fields)
    else => { fail message }
  }
}

proc entry_object(value: Any, source: Str, index: Int) -> Result[Map[Any], Error] {
  match value {
    fields is Map[Any] => Ok(fields)
    else => { fail f"{source}: entry #{index} is not an object" }
  }
}

proc bootstrap_input(entry: Map[Any], source: Str, index: Int) -> Result[locks.Input, Error] {
  let required = ["name", "version", "url", "sha256", "role", "target"]
  var strings: Map[Str] = {}
  for field in required {
    if !(field in entry) {
      fail f"{source}: entry #{index} missing {field}"
    }
  }
  let name = match entry.get("name") ?? null {
    text is Str if text != "" => text
    else => { fail f"{source}: entry #{index} missing name" }
  }
  for field in required {
    let value = match entry.get(field) ?? null {
      text is Str if text != "" => text
      else => { fail f"{name}: {field} must be a nonempty string" }
    }
    strings = strings.set(field, value)
  }
  if !hashing.is_sha256(strings.get("sha256") ?? "") {
    fail f"{name}: sha256 must be lowercase hex"
  }
  var size: Int? = null
  if "size" in entry {
    size = match entry.get("size") ?? null {
      number is Int if number >= 0 => number
      else => { fail f"{name}: size must be a nonnegative integer" }
    }
  }
  var license: Str? = null
  if "license" in entry {
    license = match entry.get("license") ?? null {
      text is Str => text
      else => { fail f"{name}: license must be a string" }
    }
  }
  var purpose: Str? = null
  if "purpose" in entry {
    purpose = match entry.get("purpose") ?? null {
      text is Str => text
      else => { fail f"{name}: purpose must be a string" }
    }
  }
  var extra: Map[Any] = {}
  for field in entry {
    if field.key not in ["name", "version", "url", "sha256", "size", "role", "target", "license", "purpose"] {
      extra = extra.set(field.key, field.value)
    }
  }
  let item = locks.Input(
    name: strings.get("name") ?? "", version: strings.get("version") ?? "",
    sha256: strings.get("sha256") ?? "", urls: [strings.get("url") ?? ""], size:,
    role: strings.get("role") ?? "", target: strings.get("target") ?? "",
    license:, purpose:, extra:,
  )
  repository_input(item, source)
}

## Load and validate `bootstrap.lock.json`.
export proc load_bootstrap(path: Path) -> Result[BootstrapLock, Error] {
  let document = match locks.load_bootstrap(path) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let shown = path.display()
  let bootstrap_cmake_version = match document.get("bootstrap_cmake_version") ?? null {
    text is Str => text
    else => ""
  }
  if !rx"^[0-9]+\.[0-9]+\.[0-9]+$".matches(bootstrap_cmake_version) {
    fail f"{shown}: bootstrap_cmake_version must pin a stable CMake release"
  }
  let reference_image = match document.get("reference_image") ?? null {
    text is Str => text
    else => ""
  }
  if !reference_image.starts_with("debian@sha256:") or !hashing.is_sha256(reference_image.byte_slice(14)) {
    fail f"{shown}: reference_image must pin a Debian image index by sha256"
  }
  let alpine = object_field(document.get("alpine") ?? null, f"{shown}: expected 'alpine' object")?
  for field in ["image", "release", "image_index_digest", "image_manifest_reference"] {
    match alpine.get(field) ?? null {
      text is Str if text != "" => {}
      else => { fail f"{shown}: alpine.{field} must be a nonempty string" }
    }
  }
  let alpine_image = alpine.get("image")?.require(Str) ?? ""
  if alpine_image != "alpine" and alpine_image != "oci.17166969.xyz/fleet/alpine" {
    fail f"{shown}: alpine.image must name the fleet or upstream Alpine repository"
  }
  let alpine_release = alpine.get("release")?.require(Str) ?? ""
  let release_match = rx"^([0-9]+\.[0-9]+)\.[0-9]+$".captures(alpine_release)
  if release_match.len() < 2 {
    fail f"{shown}: alpine.release must be a stable patch release"
  }
  let branch = release_match[1]
  let stable_repository = f"https://dl-cdn.alpinelinux.org/alpine/v{branch}/main"
  let community_repository = f"https://dl-cdn.alpinelinux.org/alpine/v{branch}/community"
  let image_digest = alpine.get("image_index_digest")?.require(Str) ?? ""
  if !image_digest.starts_with("sha256:") or !hashing.is_sha256(image_digest.byte_slice(7)) {
    fail f"{shown}: alpine.image_index_digest must be a sha256 index digest"
  }
  let repositories = object_field(alpine.get("repositories") ?? null, f"{shown}: alpine.repositories must be an object")?
  for description in targets_lib.TRIPLES {
    let item = targets_lib.target_for_triple(description)?
    if item.alpine_arch == "" {
      continue
    }
    let configured = match repositories.get(description) ?? null {
      entries is List[Any] => entries
      else => []
    }
    let stable_only = json.encode(configured)? == json.encode([stable_repository])?
    let both = json.encode(configured)? == json.encode([stable_repository, community_repository])?
    if !stable_only and !both {
      fail f"{shown}: alpine.repositories.{description} must use {stable_repository}"
    }
  }
  let sections = object_field(document.get("targets") ?? null, f"{shown}: expected 'targets' object")?
  var target_inputs: Map[List[locks.Input]] = {}
  for section in sections {
    let triple = section.key
    if !(triple in targets_lib.TRIPLES) {
      fail f"{shown}: unknown target section {triple}"
    }
    let fields = object_field(section.value, f"{shown}: target section {triple} is not an object")?
    var raw_packages: List[Any] = []
    if "packages" in fields {
      raw_packages = match fields.get("packages") ?? null {
        entries is List[Any] => entries
        else => { fail f"{shown}: {triple}.packages must be a list" }
      }
    }
    var inputs: List[locks.Input] = []
    let package_source = f"{shown}:{triple}.packages"
    for index in range(raw_packages.len()) {
      let entry = entry_object(raw_packages[index], package_source, index)?
      let item = bootstrap_input(entry, package_source, index)?
      let target_value = item.target ?? ""
      if target_value != triple and target_value != ALL_TARGETS {
        fail f"{shown}: {item.name} target {target_value} is not {triple}"
      }
      let description = targets_lib.target_for_triple(triple)?
      if description.alpine_arch != "" {
        let filename = f"{item.name}-{item.version}.apk"
        let configured = match repositories.get(triple) ?? null {
          entries is List[Any] => entries
          else => []
        }
        var allowed: List[Str] = []
        for repository in configured {
          if repository is Str {
            allowed += [f"{repository}/{description.alpine_arch}/{filename}"]
          }
        }
        let url = item.urls[0]
        if !(url in allowed) {
          fail f"{shown}: {item.name} must use the stable APK URL for {triple}"
        }
      }
      inputs += [item]
    }
    if "rust" in fields {
      let rust = match fields.get("rust") ?? null {
        value is Map[Any] => value
        else => { fail f"{shown}: {triple}.rust.components must be a list" }
      }
      let raw_components = match rust.get("components") ?? null {
        entries is List[Any] => entries
        else => { fail f"{shown}: {triple}.rust.components must be a list" }
      }
      let rust_source = f"{shown}:{triple}.rust.components"
      for index in range(raw_components.len()) {
        let entry = entry_object(raw_components[index], rust_source, index)?
        var patched = entry
        if !("role" in entry) {
          patched = patched.set("role", "build-source")
        }
        if !("target" in entry) {
          patched = patched.set("target", ALL_TARGETS)
        }
        inputs += [bootstrap_input(patched, rust_source, index)?]
      }
    }
    target_inputs = target_inputs.set(triple, inputs)
  }
  Ok(BootstrapLock(
    builder_base: f"{alpine_image}@{image_digest}",
    reference_image:, bootstrap_cmake_version:, targets: target_inputs,
  ))
}

## The ordered bootstrap inputs for one triple.
export proc bootstrap_inputs(lock: BootstrapLock, triple: Str) -> List[locks.Input] {
  match lock.targets.get(triple) {
    Ok(items) => items
    Err(_) => []
  }
}

proc cache_object(root_path: Path, sha256: Str) -> Path {
  root_path / "objects" / f"{sha256}.blob"
}

## Require a verified cached object.
export proc cache_require(cache: Cache, item: locks.Input) -> Result[Path, Error] {
  let location = cache_object(cache.root, item.sha256)
  if (location.is_symlink() ?? false) or !(location.is_file() ?? false) {
    fail f"{item.name}: absent from cache ({location.display()})"
  }
  match locks.verify_file(location, item) {
    Ok(_) => {}
    Err(failure) => { fail f"cache object {failure.message}" }
  }
  Ok(location)
}

## Store a verified source object in the cache.
export proc cache_store(cache: Cache, source: Path, item: locks.Input) -> Result[Path, Error] {
  match locks.verify_file(source, item) {
    Ok(_) => {}
    Err(failure) => { fail failure.message }
  }
  let destination = cache_object(cache.root, item.sha256)
  match cache_require(cache, item) {
    Ok(found) => { return Ok(found) }
    Err(_) => {}
  }
  destination.parent().mkdir(parents: true)?
  let nonce = hash.sha256(random.bytes(16)?).hex()[0..12]
  let temporary = destination.parent() / f".store-{nonce}"
  defer temporary.remove(missing_ok: true)
  let _ = fs.copy_file(source, temporary, overwrite: true)?
  match locks.verify_file(temporary, item) {
    Ok(_) => {}
    Err(failure) => { fail f"{item.name}: bytes changed during publication: {failure.message}" }
  }
  temporary.rename(to: destination, overwrite: true)?
  cache_require(cache, item)
}

## Fetch a verified input, choosing network or the existing cache.
export proc cache_fetch(cache: Cache, item: locks.Input, timeout: Duration = 120s) -> Result[Path, Error] {
  if cache.offline {
    fail f"{item.name}: offline phase cannot fetch from the network"
  }
  match cache_require(cache, item) {
    Ok(found) => { return Ok(found) }
    Err(_) => {}
  }
  match locks.fetch_input(item, cache_object(cache.root, item.sha256), timeout: timeout) {
    Ok(found) => Ok(found)
    Err(failure) => { fail failure.message }
  }
}

proc subtree_member(path_text: Str, prefix: Str) -> Bool {
  path_text == prefix or path_text.starts_with(prefix + "/")
}

proc list_selected(location: Path, prefix: Str) -> Result[List[Path], Error] {
  var selected: List[Path] = []
  let entries = match archive.list(location, .Tar, compression: .Auto) {
    Ok(listing) => listing |> collect()
    Err(failure) => { fail f"{location}: not a readable tar archive: {failure.message}" }
  }
  for entry in entries {
    let text = entry.path.display()
    if subtree_member(text, prefix) {
      selected += [entry.path]
    }
  }
  Ok(selected)
}

## Extract a verified tar archive, rejecting every member that escapes the tree.
export proc safe_extract(location: Path, destination: Path, subtree: Path? = null) -> Result[Path, Error] {
  if common.exists(destination) or common.lstat_exists(destination) {
    fail f"{destination}: already exists"
  }
  if let prefix = subtree {
    let selected = list_selected(location, prefix.display())?
    destination.parent().mkdir(parents: true)?
    destination.mkdir(parents: true)?
    match archive.extract(location, destination, .Tar, compression: .Auto, members: selected,
                          collision: .Replace, links: .Contained, special: .Refuse, modes: .Plain) {
      Ok(_) => Ok(destination)
      Err(failure) => {
        destination.remove(missing_ok: true)?
        fail f"{destination}: cannot extract archive: {failure.message}"
      }
    }
  } else {
    match safe_extract.extract(location, destination) {
      Ok(_) => Ok(destination)
      Err(failure) => { fail failure.message }
    }
  }
}

## The content-addressed object path of an input.
export proc input_object(root_path: Path, item: locks.Input) -> Path {
  cache_object(root_path, item.sha256)
}

proc read_patch(root_path: Path, name: Str) -> Result[Bytes, Error] {
  if name == "" or name.starts_with("/") or "\\" in name {
    fail f"invalid patch inventory path: {name}"
  }
  let parts = name.split(separator: "/")
  for part in parts {
    if part == "" or part == "." or part == ".." {
      fail f"invalid patch inventory path: {name}"
    }
  }
  let root_info = match fs.stat(root_path, follow_symlinks: false) {
    Ok(value) => value
    Err(failure) => { fail f"cannot read patch inventory path {name}: {failure.message}" }
  }
  if root_info.kind != "dir" {
    fail f"cannot read patch inventory path {name}: {root_path} is not a directory"
  }
  var current = root_path
  for index in range(parts.len()) {
    current = current / parts[index]
    let info = match fs.stat(current, follow_symlinks: false) {
      Ok(value) => value
      Err(failure) => { fail f"cannot read patch inventory path {name}: {failure.message}" }
    }
    let last = index == parts.len() - 1
    if last {
      if info.kind != "file" {
        fail f"patch inventory path is not a regular file: {name}"
      }
    } else if info.kind != "dir" {
      fail f"cannot read patch inventory path {name}: not a directory"
    }
  }
  match current.read_bytes() {
    Ok(data) => Ok(data)
    Err(failure) => { fail f"cannot read patch inventory path {name}: {failure.message}" }
  }
}

## Verify the ordered patch inventory and its exact bytes.
export proc verify_inventory(root_path: Path) -> Result[List[Patch], Error] {
  let readme = read_patch(root_path, "README.md")?
  let text = match readme.utf8() {
    Ok(value) => value
    Err(_) => { fail "patch inventory is not UTF-8" }
  }
  let pattern = regex.compile(r"^\| ([0-9]+) \| `([^`]+)` \| `([0-9a-f]{64})` \| ([^|]+) \|$")?
  var patches: List[Patch] = []
  for line in text.lines() {
    if !rx"^\|[ \t]*[0-9]".matches(line) {
      continue
    }
    let captures = pattern.captures(line)
    if captures.len() < 5 {
      fail f"malformed patch inventory row: {line}"
    }
    let order = captures[1].parse_int() ?? 0
    let name = captures[2]
    let expected = captures[3]
    let purpose = captures[4]
    if order != patches.len() + 1 or !name.ends_with(".patch") or purpose.trim() == "" {
      fail f"invalid patch inventory order or entry: {name}"
    }
    let content = read_patch(root_path, name)?
    let found = hash.sha256(content).hex()
    if found != expected {
      fail f"patch digest mismatch for {name}: {found} != {expected}"
    }
    patches += [Patch(name:, sha256: found, content:)]
  }
  var names: List[Str] = []
  for item in patches {
    names += [item.name]
  }
  var actual: List[Str] = []
  for entry in fs.walk(root_path, gitignore: false, hidden: true, stat: false)? {
    let relative = entry.path.relative_to(root_path).display()
    if relative.ends_with(".patch") {
      actual += [relative]
    }
  }
  let actual_sorted = actual |> sort |> collect()
  let names_sorted = names |> sort |> collect()
  if names.len() == 0 or names.to_set().len() != names.len() or json.encode(names_sorted)? != json.encode(actual_sorted)? {
    fail "patch inventory does not match the patch files"
  }
  Ok(patches)
}
