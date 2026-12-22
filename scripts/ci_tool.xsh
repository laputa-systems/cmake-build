##! Workflow helpers: input paths, package inspection and release evidence checks.

use archive
use benchmark_lib
use common
use inputs_lib
use locks
use package_lib
use sandbox_lib
use targets_lib

proc main() -> Result[Str, Error] {
  if args.len() == 0 { fail "expected a subcommand" }
  let command = args[0]
  if command == "digest" and args.len() == 2 {
    let listing = Path(args[1]).read_text()?
    var parts: List[Bytes] = []
    for line in listing.lines() {
      if line == "" { continue }
      let path_text = line
      let path = Path(path_text)
      let info = fs.stat(path, follow_symlinks: false)?
      parts += [bytes.pack_be(path_text.byte_len(), 8)?]
      parts += [bytes.from_text(path_text)]
      if info.kind == "symlink" {
        let target = path.readlink()?.display()
        parts += [bytes.from_text("L"), bytes.pack_be(target.byte_len(), 8)?, bytes.from_text(target)]
      } else if info.kind == "file" {
        let executable = if info.mode.bit_and(0o111) != 0 { bytes.from_ints([1])? } else { bytes.from_ints([0])? }
        parts += [bytes.from_text("F"), executable, bytes.from_text(common.sha256_file(path)?)]
      } else {
        fail f"unsupported input: {path_text}"
      }
    }
    return Ok(common.identity_bytes(bytes.concat(parts)))
  }
  if command == "input-path" and args.len() == 2 {
    let root = common.root()?
    let sources = inputs_lib.load_sources(root / "sources.lock.json")?
    var found = false
    var name = ""
    for item in sources {
      if item.name == args[1] { found = true; name = item.name }
    }
    if !found { fail f"source lock lacks {args[1]}" }
    var item: locks.Input? = null
    for source_item in sources {
      if source_item.name == name { item = source_item }
    }
    let source = if let value = item { value } else { fail f"source lock lacks {args[1]}" }
    let cache = inputs_lib.Cache(root: root / ".work/cache", offline: false)
    let cached = match inputs_lib.cache_require(cache, source) {
      Ok(value) => value,
      Err(_) => inputs_lib.cache_fetch(cache, source)?
    }
    return Ok(cached.display())
  }
  if command == "input-extract" and args.len() == 3 {
    let root = common.root()?
    let sources = inputs_lib.load_sources(root / "sources.lock.json")?
    var item: locks.Input? = null
    for source_item in sources {
      if source_item.name == args[1] { item = source_item }
    }
    let source = if let value = item { value } else { fail f"source lock lacks {args[1]}" }
    let cache = inputs_lib.Cache(root: root / ".work/cache", offline: false)
    let cached = match inputs_lib.cache_require(cache, source) {
      Ok(value) => value,
      Err(_) => inputs_lib.cache_fetch(cache, source)?
    }
    let _ = inputs_lib.safe_extract(cached, Path(args[2]))?
    return Ok(args[2])
  }
  if command == "inspect" and args.len() == 2 {
    let metadata = package_lib.inspect_package(Path(args[1]))?
    return Ok(json.encode(metadata)?)
  }
  if command == "unpacked" and args.len() == 2 {
    let entries = archive.list(Path(args[1]), .Tar, compression: .Auto)? |> collect()
    var total = 0
    for entry in entries {
      if entry.kind == .File {
        total += entry.size ?? 0
      }
    }
    return Ok(f"{total}")
  }
  if command == "rss-scope" and args.len() == 1 {
    return Ok(benchmark_lib.RSS_SCOPE)
  }
  if command == "image-tag" and args.len() == 2 {
    let root = common.root()?
    let lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
    let target = targets_lib.target_for_triple(args[1])?
    return sandbox_lib.image_tag(lock, target, root / "docker/builder.Dockerfile")
  }
  if command == "baseline-check" and args.len() == 4 {
    let generation = Path(args[1])
    let target = args[2]
    let commit = args[3]
    let metadata = package_lib.inspect_package(generation / "artifact.tar.xz")?
    let source = metadata.get("source")?.require(Map[Any])?
    let target_record = metadata.get("target")?.require(Map[Any])?
    let build = metadata.get("build")?.require(Map[Any])?
    if source.get("commit")?.require(Str)? != commit {
      fail "baseline metadata does not match"
    }
    if target_record.get("triple")?.require(Str)? != target {
      fail "baseline metadata does not match"
    }
    if build.get("mode")?.require(Str)? != "qualification" {
      fail "baseline metadata does not match"
    }
    let _ = inputs_lib.safe_extract(generation / "artifact.tar.xz", generation / "tree")?
    return Ok("ok")
  }
  if command == "reproduce-check" and args.len() == 3 {
    let log = Path(args[1]).read_text()?
    let expected = Path(args[2]).read_text()?.trim()
    let pattern = regex.compile(r"^package: .* \(([0-9a-f]{64})\)$")?
    var found: List[Str] = []
    for line in log.lines() {
      let captures = pattern.find(line)
      if captures.len() > 0 {
        let matched = pattern.captures(line)
        if matched.len() >= 2 { found += [matched[1]] }
      }
    }
    if found.len() != 2 or found[0] != expected or found[1] != expected {
      fail "clean builds did not reproduce the qualified archive"
    }
    if !("reproducibility: file trees and archive bytes are identical" in log) {
      fail "clean builds did not reproduce the qualified archive"
    }
    return Ok("ok")
  }
  let joined = args.join(separator: " ")
  fail f"unknown ci_tool arguments: {joined}"
}

match main() {
  Ok(output) => {
    if output != "ok" {
      print $output
    }
    exit 0
  }
  Err(failure) => {
    eprint f"ci_tool: {failure.message}"
    exit 1
  }
}
