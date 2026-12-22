##! Input locks, content cache, safe extraction, tree digests and patch inventory.

use common
use inputs_lib
use locks
use support

type PathCase = {path: List[Any], value: Any, message: Str}
type FieldCase = {field: Str, value: Any, message: Str}

proc clone_map(value: Map[Any]) -> Map[Any] {
  var result: Map[Any] = {}
  for entry in value {
    result = result.set(entry.key, entry.value)
  }
  result
}

proc set_path(value: Any, path: List[Any], ordinal: Int, replacement: Any) -> Any {
  if ordinal >= path.len() {
    return replacement
  }
  let key = path[ordinal]
  match value {
    fields is Map[Any] => {
      var copy = clone_map(fields)
      let name = match key {
        text is Str => text,
        else => ""
      }
      copy = copy.set(name, set_path(fields.get(name) ?? null, path, ordinal + 1, replacement))
      copy
    }
    items is List[Any] => {
      let position = match key {
        number is Int => number,
        else => -1
      }
      var copy: List[Any] = []
      for index in range(items.len()) {
        if index == position {
          copy += [set_path(items[index], path, ordinal + 1, replacement)]
        } else {
          copy += [items[index]]
        }
      }
      copy
    }
    else => value
  }
}

proc remove_path(value: Any, path: List[Any], ordinal: Int) -> Any {
  let key = path[ordinal]
  match value {
    fields is Map[Any] => {
      var copy = clone_map(fields)
      let name = match key {
        text is Str => text,
        else => ""
      }
      if ordinal + 1 >= path.len() {
        copy = copy.remove(name)
      } else {
        copy = copy.set(name, remove_path(fields.get(name) ?? null, path, ordinal + 1))
      }
      copy
    }
    items is List[Any] => {
      let position = match key {
        number is Int => number,
        else => -1
      }
      var copy: List[Any] = []
      for index in range(items.len()) {
        if ordinal + 1 >= path.len() {
          if index != position {
            copy += [items[index]]
          }
        } else if index == position {
          copy += [remove_path(items[index], path, ordinal + 1)]
        } else {
          copy += [items[index]]
        }
      }
      copy
    }
    else => value
  }
}

proc lock_with_entries(root: Path, entries: List[Map[Any]]) -> Result[Path, Error] {
  var list_any: List[Any] = []
  for entry in entries {
    list_any += [entry]
  }
  var document: Map[Any] = {}
  document = document.set("schema_version", 1)
  document = document.set("inputs", list_any)
  let path = root / "lock.json"
  common.write_json_sorted(path, document)?
  Ok(path)
}

proc source_entry() -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("name", "source")
  entry = entry.set("version", "1.0")
  entry = entry.set("url", "https://example.invalid/source.tar.gz")
  entry = entry.set("sha256", support.repeated("a", 64))
  entry = entry.set("size", 4)
  entry = entry.set("role", "source")
  entry = entry.set("target", "x86_64-unknown-linux-musl")
  entry
}

proc source_input(sha: Str) -> locks.Input {
  var extra: Map[Any] = {}
  locks.Input(
    name: "source", version: "1.0", sha256: sha, urls: ["https://example.invalid/source.tar.gz"],
    size: 4, role: "source", target: "x86_64-unknown-linux-musl", license: null, purpose: null, extra:,
  )
}

test bootstrap_lock_exposes_pinned_image_and_ordered_inputs { |ctx|
  let root = support.repo_root()?
  let document = common.read_json(root / "bootstrap.lock.json")?.require(Map[Any])?
  let lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
  let alpine = document.get("alpine")?.require(Map[Any])?
  assert lock.bootstrap_cmake_version == document.get("bootstrap_cmake_version")?.require(Str)?, "cmake version"
  let alpine_image = alpine.get("image")?.require(Str)?
  let alpine_digest = alpine.get("image_index_digest")?.require(Str)?
  let expected_base = f"{alpine_image}@{alpine_digest}"
  assert lock.builder_base == expected_base, lock.builder_base
  assert inputs_lib.bootstrap_inputs(lock, "unknown-target").len() == 0, "unknown triple"
  for triple in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"] {
    let section = document.get("targets")?.require(Map[Any])?.get(triple)?.require(Map[Any])?
    var entries: List[Any] = section.get("packages")?.require(List[Any])?
    entries += section.get("rust")?.require(Map[Any])?.get("components")?.require(List[Any])?
    var expected: List[Str] = []
    for entry in entries {
      let fields = entry.require(Map[Any])?
      let field_name = fields.get("name")?.require(Str)?
      let field_url = fields.get("url")?.require(Str)?
      let field_sha = fields.get("sha256")?.require(Str)?
      expected += [f"{field_name}|{field_url}|{field_sha}"]
    }
    var actual: List[Str] = []
    for item in inputs_lib.bootstrap_inputs(lock, triple) {
      actual += [f"{item.name}|{item.urls[0]}|{item.sha256}"]
    }
    assert common.json_same(actual, expected), triple
  }
  let scratch = support.scratch(ctx, "bootstrap-defaults")?
  var relaxed: Any = document
  let x86 = "x86_64-unknown-linux-musl"
  let section = clone_map(document.get("targets")?.require(Map[Any])?.get(x86)?.require(Map[Any])?)
  relaxed = remove_path(set_path(document, ["targets", x86, "packages"], 0, null), ["targets", x86, "packages"], 0)
  let rust_section = clone_map(section.get("rust")?.require(Map[Any])?)
  let components = rust_section.get("components")?.require(List[Any])?
  relaxed = remove_path(relaxed, ["targets", x86, "rust", "components", 0, "role"], 0)
  relaxed = remove_path(relaxed, ["targets", x86, "rust", "components", 0, "target"], 0)
  relaxed = set_path(relaxed, ["targets", x86, "rust", "components", 1, "role"], 0, "source")
  relaxed = set_path(relaxed, ["targets", x86, "rust", "components", 1, "target"], 0, x86)
  let path = scratch / "bootstrap.json"
  common.write_json_sorted(path, relaxed)?
  let parsed = inputs_lib.load_bootstrap(path)?
  let items = inputs_lib.bootstrap_inputs(parsed, x86)
  var expected_names: List[Str] = []
  for raw in components {
    expected_names += [raw.require(Map[Any])?.get("name")?.require(Str)?]
  }
  var actual_names: List[Str] = []
  for item in items { actual_names += [item.name] }
  assert common.json_same(actual_names, expected_names), f"{json.encode(actual_names)?} != {json.encode(expected_names)?}"
  assert items[0].role == "build-source" and items[0].target == "all", "rust defaults"
  assert items[1].role == "source" and items[1].target == x86, "rust explicit"
}

test bootstrap_lock_reports_malformed_records { |ctx|
  let root = support.repo_root()?
  let current = (root / "bootstrap.lock.json").read_text()?
  let document = json.decode(current)?.require(Map[Any])?
  let scratch = support.scratch(ctx, "bootstrap-invalid")?
  let path = scratch / "bootstrap.json"
  let x86 = "x86_64-unknown-linux-musl"
  let cases: List[PathCase] = [
    {path: ["alpine"], value: null, message: "expected 'alpine' object"},
    {path: ["bootstrap_cmake_version"], value: "4.2.1-r3", message: "bootstrap_cmake_version must pin a stable CMake release"},
    {path: ["alpine", "image"], value: "alpine:latest", message: "must name the fleet or upstream Alpine repository"},
    {path: ["alpine", "image_index_digest"], value: "sha256:bad", message: "image_index_digest must be a sha256 index digest"},
    {path: ["alpine", "repositories"], value: [], message: "alpine.repositories must be an object"},
    {path: ["targets"], value: [], message: "expected 'targets' object"},
    {path: ["targets", "riscv64-unknown-linux-musl"], value: {}, message: "unknown target section riscv64"},
    {path: ["targets", x86], value: [], message: f"target section {x86} is not an object"},
    {path: ["targets", x86, "packages"], value: null, message: f"{x86}.packages must be a list"},
    {path: ["targets", x86, "packages", 1], value: null, message: f"{x86}.packages: entry #1 is not an object"},
    {path: ["targets", x86, "packages", 1], value: {name: "incomplete"}, message: f"{x86}.packages: entry #1 missing version"},
    {path: ["targets", x86, "packages", 0, "target"], value: "aarch64-unknown-linux-musl", message: f"is not {x86}"},
    {path: ["targets", x86, "rust"], value: [], message: f"{x86}.rust.components must be a list"},
    {path: ["targets", x86, "rust", "components"], value: null, message: f"{x86}.rust.components must be a list"},
    {path: ["targets", x86, "rust", "components", 1], value: 9, message: f"{x86}.rust.components: entry #1 is not an object"},
    {path: ["reference_image"], value: "debian:trixie-slim", message: "reference_image"},
    {path: ["schema_version"], value: 2, message: "schema_version must be 1"},
  ]
  for item in cases {
    let mutated = set_path(document, item.path, 0, item.value)
    common.write_json_sorted(path, mutated)?
    match inputs_lib.load_bootstrap(path) {
      Ok(_) => test.fail(f"malformed bootstrap accepted: {item.message}"),
      Err(failure) => assert item.message in failure.message, f"{item.message}: {failure.message}"
    }
  }
  let unstable = set_path(document, ["alpine", "release"], 0, "3.25.0_alpha20260805")
  common.write_json_sorted(path, unstable)?
  match inputs_lib.load_bootstrap(path) {
    Ok(_) => test.fail("unstable alpine release accepted"),
    Err(failure) => assert "stable" in failure.message, failure.message
  }
  let wrong_repo = set_path(document, ["alpine", "repositories", x86], 0, ["https://dl-cdn.alpinelinux.org/alpine/edge/main"])
  common.write_json_sorted(path, wrong_repo)?
  match inputs_lib.load_bootstrap(path) {
    Ok(_) => test.fail("edge repository accepted"),
    Err(failure) => assert "alpine.repositories" in failure.message, failure.message
  }
  let wrong_url = set_path(document, ["targets", x86, "packages", 0, "url"], 0, "https://example.invalid/pkg.apk")
  common.write_json_sorted(path, wrong_url)?
  match inputs_lib.load_bootstrap(path) {
    Ok(_) => test.fail("wrong package url accepted"),
    Err(failure) => assert "stable APK URL" in failure.message, failure.message
  }
  let section = clone_map(document.get("targets")?.require(Map[Any])?.get(x86)?.require(Map[Any])?)
  let components = section.get("rust")?.require(Map[Any])?.get("components")?.require(List[Any])?
  let component = clone_map(components[0].require(Map[Any])?)
  let missing_size = remove_path(document, ["targets", x86, "rust", "components", 0, "size"], 0)
  common.write_json_sorted(path, missing_size)?
  match inputs_lib.load_bootstrap(path) {
    Ok(_) => test.fail(f"rust component without size accepted: {json.encode(missing_size)?}"),
    Err(failure) => {
      let name = component.get("name")?.require(Str)?
      assert f"{x86}.rust.components: {name} must pin a size" in failure.message, failure.message
    }
  }
  let zero_size = set_path(document, ["targets", x86, "packages", 0, "size"], 0, 0)
  let with_meta = set_path(zero_size, ["targets", x86, "packages", 0, "license"], 0, "MIT")
  let with_purpose = set_path(with_meta, ["targets", x86, "packages", 0, "purpose"], 0, "bootstrap tool")
  common.write_json_sorted(path, with_purpose)?
  let item = inputs_lib.bootstrap_inputs(inputs_lib.load_bootstrap(path)?, x86)[0]
  assert (item.size ?? -1) == 0, "zero size"
  assert (item.license ?? "") == "MIT", "license metadata"
  assert (item.purpose ?? "") == "bootstrap tool", "purpose metadata"
  let packages = section.get("packages")?.require(List[Any])?
  let package = clone_map(packages[0].require(Map[Any])?)
  let name = package.get("name")?.require(Str)?
  let invalid_cases: List[FieldCase] = [
    {field: "version", value: "", message: "version must be a nonempty string"},
    {field: "sha256", value: support.repeated("F", 64), message: "sha256 must be lowercase hex"},
    {field: "size", value: -1, message: "size must be a nonnegative integer"},
    {field: "license", value: 123, message: "license must be a string"},
  ]
  for invalid in invalid_cases {
    let mutated = set_path(document, ["targets", x86, "packages", 0, invalid.field], 0, invalid.value)
    common.write_json_sorted(path, mutated)?
    match inputs_lib.load_bootstrap(path) {
      Ok(_) => test.fail(f"invalid package accepted: {invalid.field}"),
      Err(failure) => assert f"{name}: {invalid.message}" in failure.message, failure.message
    }
  }
}

test source_lock_validation_and_cache_checks { |ctx|
  let scratch = support.scratch(ctx, "sources-lock")?
  let valid = lock_with_entries(scratch, [source_entry()])?
  let items = inputs_lib.load_sources(valid)?
  assert items.len() == 1 and items[0].name == "source" and (items[0].size ?? -1) == 4, "valid source lock"
  let cases = [
    {entry: source_entry().remove("sha256"), message: "sha256 must be 64 lowercase hex"},
    {entry: source_entry().remove("size"), message: "must pin a size"},
    {entry: source_entry().set("role", "vendor"), message: "unknown role"},
    {entry: source_entry().set("target", "unknown-target"), message: "unknown target"},
  ]
  for item in cases {
    let path = lock_with_entries(scratch, [item.entry])?
    match inputs_lib.load_sources(path) {
      Ok(_) => test.fail(f"invalid source lock accepted: {item.message}"),
      Err(failure) => assert item.message in failure.message, failure.message
    }
  }
  let duplicate = lock_with_entries(scratch, [source_entry(), source_entry()])?
  match inputs_lib.load_sources(duplicate) {
    Ok(_) => test.fail("duplicate input names accepted"),
    Err(failure) => assert "duplicate input" in failure.message, failure.message
  }
}

test cache_store_require_and_fetch_refusals { |ctx|
  let scratch = support.scratch(ctx, "cache")?
  let payload = scratch / "payload"
  payload.write("good")?
  let digest = common.sha256_file(payload)?
  var entry = source_entry()
  entry = entry.set("sha256", digest)
  entry = entry.set("size", 4)
  let item = source_input(digest)
  let cache = inputs_lib.Cache(root: scratch / "cache", offline: false)
  let stored = inputs_lib.cache_store(cache, payload, item)?
  assert stored.read_text()? == "good", "stored bytes"
  assert inputs_lib.cache_require(cache, item)? == stored, "required path"
  let modified = source_input(support.repeated("c", 64))
  match inputs_lib.cache_require(cache, modified) {
    Ok(_) => test.fail("modified lock entry reused cached object"),
    Err(failure) => assert "absent from cache" in failure.message, failure.message
  }
  stored.write("evil")?
  match inputs_lib.cache_require(cache, item) {
    Ok(_) => test.fail("corrupted cache object accepted"),
    Err(failure) => assert "cache object" in failure.message, failure.message
  }
  let wrong = scratch / "wrong"
  wrong.write("bad!")?
  match inputs_lib.cache_store(cache, wrong, item) {
    Ok(_) => test.fail("wrong source bytes stored"),
    Err(failure) => assert "sha256" in failure.message or "size" in failure.message, failure.message
  }
  let offline = inputs_lib.Cache(root: scratch / "offline-cache", offline: true)
  match inputs_lib.cache_fetch(offline, item) {
    Ok(_) => test.fail("offline cache fetched from the network"),
    Err(failure) => assert failure.message == "source: offline phase cannot fetch from the network", failure.message
  }
}

test safe_extract_accepts_and_refuses_archives { |ctx|
  let repo = support.repo_root()?
  let fixtures = repo / "tests/fixtures/inputs"
  let scratch = support.scratch(ctx, "extract")?
  let regular = inputs_lib.safe_extract(fixtures / "regular.tar.gz", scratch / "regular")?
  assert (regular / "top/file").read_text()? == "data", "regular tree"
  let linked = inputs_lib.safe_extract(fixtures / "internal-links.tar.gz", scratch / "links")?
  let link = linked / "top/detail/symlink"
  assert link.readlink()?.display() == "../file", "internal link target"
  assert link.read_text()? == "data", "internal link content"
  let existing = scratch / "existing"
  existing.mkdir()?
  (existing / "kept").write("existing")?
  match inputs_lib.safe_extract(fixtures / "regular.tar.gz", existing) {
    Ok(_) => test.fail("existing destination replaced"),
    Err(failure) => assert "already exists" in failure.message, failure.message
  }
  assert (existing / "kept").read_text()? == "existing", "existing destination modified"
  let refusals = [
    {name: "traversal.tar.gz", message: "unsafe"},
    {name: "absolute.tar.gz", message: "unsafe"},
    {name: "unsafe-symlink.tar.gz", message: "escape"},
    {name: "escaping-hardlink.tar.gz", message: "unsafe"},
    {name: "dangling-hardlink.tar.gz", message: "hardlink"},
    {name: "device.tar.gz", message: "unsupported member type"},
    {name: "fifo.tar.gz", message: "unsupported member type"},
    {name: "unreadable.tar.gz", message: "not a readable tar archive"},
  ]
  for item in refusals {
    let destination = scratch / f"refused-{item.name}"
    match inputs_lib.safe_extract(fixtures / item.name, destination) {
      Ok(_) => test.fail(f"unsafe archive accepted: {item.name}"),
      Err(failure) => assert item.message in failure.message, f"{item.name}: {failure.message}"
    }
    assert !(destination.exists() ?? false), f"{item.name}: refused extraction left a destination"
  }
}

test tree_digest_tracks_content_mode_links_and_root_exclusions { |ctx|
  let scratch = support.scratch(ctx, "digest")?
  let first = scratch / "first"
  let second = scratch / "second"
  for root in [first, second] {
    (root / "nested").mkdir(parents: true)?
    (root / "nested/phase.json").write("nested")?
    (root / "root.txt").write("root")?
    (root / "link").symlink(to: Path("root.txt"))?
  }
  let digest = common.tree_digest(first)?
  assert digest == common.tree_digest(second)?, "creation order"
  (second / "root.txt").write("changed")?
  assert common.tree_digest(first)? != common.tree_digest(second)?, "content"
  (second / "root.txt").write("root")?
  (second / "root.txt").chmod(0o755)?
  assert common.tree_digest(first)? != common.tree_digest(second)?, "mode"
  (second / "root.txt").chmod(0o644)?
  (second / "link").remove()?
  (second / "link").symlink(to: Path("nested/phase.json"))?
  assert common.tree_digest(first)? != common.tree_digest(second)?, "symlink target"
  (second / "link").remove()?
  (second / "link").symlink(to: Path("root.txt"))?
  (first / "phase.json").write("record")?
  let with_root = common.tree_digest(first, exclude: ["phase.json", "state.json"])?
  assert with_root == digest, "root exclusion"
  (first / "nested/phase.json").write("changed")?
  assert common.tree_digest(first, exclude: ["phase.json", "state.json"])? != digest, "nested exclusion"
}

test patch_inventory_preserves_order_and_rejects_drift { |ctx|
  let repo = support.repo_root()?
  let repository_patches = inputs_lib.verify_inventory(repo / "patches")?
  assert repository_patches.len() >= 4, "repository patch count"
  var order = 0
  for item in repository_patches {
    order += 1
    assert item.name.ends_with(".patch"), item.name
  }
  let scratch = support.scratch(ctx, "patches")?
  let patched = scratch / "patches"
  (patched / "nested").mkdir(parents: true)?
  (patched / "nested/z.patch").write(bytes.from_text("first\r\n"))?
  (patched / "a.patch").write(bytes.from_text("second\n"))?
  let first_sha = common.identity_bytes(bytes.from_text("first\r\n"))
  let second_sha = common.identity_bytes(bytes.from_text("second\n"))
  let heading = "# Patches\n\n| Order | File | SHA-256 | Purpose |\n| --- | --- | --- | --- |\n"
  let row1 = f"| 1 | `nested/z.patch` | `{first_sha}` | Test patch. |\n"
  let row2 = f"| 2 | `a.patch` | `{second_sha}` | Test patch. |\n"
  (patched / "README.md").write(heading + row1 + row2)?
  let verified = inputs_lib.verify_inventory(patched)?
  assert verified[0].name == "nested/z.patch" and verified[1].name == "a.patch", "declared order"
  assert verified[0].content == bytes.from_text("first\r\n"), "exact bytes"
  let cases = [
    {text: "", message: "patch inventory does not match the patch files"},
    {text: row1.replace(first_sha, with: "not-a-digest"), message: "malformed patch inventory row"},
    {text: row1.replace(" 1 ", with: " 2 ") + row2, message: "invalid patch inventory order or entry"},
    {text: row1.replace(".patch`", with: ".txt`") + row2, message: "invalid patch inventory order or entry"},
    {text: f"| 1 | `../outside.patch` | `{first_sha}` | Test patch. |\n", message: "invalid patch inventory path"},
  ]
  for item in cases {
    (patched / "README.md").write(heading + item.text)?
    match inputs_lib.verify_inventory(patched) {
      Ok(_) => test.fail(f"invalid inventory accepted: {item.message}"),
      Err(failure) => assert item.message in failure.message, failure.message
    }
  }
  (patched / "README.md").write(heading + row1 + row2)?
  (patched / "nested/z.patch").write(bytes.from_text("changed"))?
  match inputs_lib.verify_inventory(patched) {
    Ok(_) => test.fail("changed patch accepted"),
    Err(failure) => assert "patch digest mismatch for nested/z.patch" in failure.message, failure.message
  }
  (patched / "nested/z.patch").write(bytes.from_text("first\r\n"))?
  (patched / "extra.patch").write(bytes.from_text("extra"))?
  match inputs_lib.verify_inventory(patched) {
    Ok(_) => test.fail("unlisted patch accepted"),
    Err(failure) => assert "does not match the patch files" in failure.message, failure.message
  }
  let outside = scratch / "outside.patch"
  outside.write(bytes.from_text("outside"))?
  let symlinked = scratch / "symlinked"
  symlinked.mkdir()?
  (symlinked / "link.patch").symlink(to: outside)?
  let outside_sha = common.identity_bytes(bytes.from_text("outside"))
  let link_heading = "# Patches\n\n| Order | File | SHA-256 | Purpose |\n| --- | --- | --- | --- |\n"
  (symlinked / "README.md").write(link_heading + f"| 1 | `link.patch` | `{outside_sha}` | Test patch. |\n")?
  match inputs_lib.verify_inventory(symlinked) {
    Ok(_) => test.fail("symlinked patch accepted"),
    Err(failure) => assert "regular file" in failure.message, failure.message
  }
  (patched / "extra.patch").remove()?
  let _ = inputs_lib.verify_inventory(patched)?
  let linked_root = scratch / "linked-root"
  linked_root.symlink(to: patched)?
  match inputs_lib.verify_inventory(linked_root) {
    Ok(_) => test.fail("symlinked patch directory accepted"),
    Err(failure) => assert "is not a directory" in failure.message, failure.message
  }
  let directory_patch = scratch / "directory-patch"
  directory_patch.mkdir()?
  (directory_patch / "folder.patch").mkdir()?
  (directory_patch / "README.md").write(link_heading + f"| 1 | `folder.patch` | `{outside_sha}` | Test patch. |\n")?
  match inputs_lib.verify_inventory(directory_patch) {
    Ok(_) => test.fail("directory patch accepted"),
    Err(failure) => assert "regular file" in failure.message, failure.message
  }
  let invalid_utf8 = scratch / "invalid-utf8"
  invalid_utf8.mkdir()?
  let invalid_bytes = bytes.from_ints([255])?
  (invalid_utf8 / "README.md").write(invalid_bytes)?
  match inputs_lib.verify_inventory(invalid_utf8) {
    Ok(_) => test.fail("non-UTF8 inventory accepted"),
    Err(failure) => assert "UTF-8" in failure.message, failure.message
  }
}
