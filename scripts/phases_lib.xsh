##! Content-fingerprinted phase records and qualified generations.

use common
use hashing
use inputs_lib
use package_lib
use safe_extract

const RECORD = "phase.json"
const STATE = "state.json"
const SCHEMA_VERSION = 1

## One phase cache rooted at a phases directory.
export type PhaseCache = {root: Path}

## The outcome of a phase run.
export type PhaseResult = {fingerprint: Str, reused: Bool, directory: Path}

## A callback that builds one phase's output directory.
export type PhaseAction = proc(directory: Path, context: Any) -> Result[Unit, Error]

## A callback that qualifies one extracted candidate tree.
export type QualifyAction = proc(tree: Path, context: Any) -> Result[Any, Error]

## The directory of one named phase.
export proc phase_directory(cache: PhaseCache, name: Str) -> Path {
  cache.root / name
}

## The fingerprint of a phase name and its digest inputs.
export proc phase_fingerprint(cache: PhaseCache, name: Str, inputs: Map[Str]) -> Result[Str, Error] {
  let _ = cache
  if name == "" or "/" in name or name.starts_with(".") {
    fail f"invalid phase name {name}"
  }
  if inputs.len() == 0 {
    fail f"{name}: a phase needs at least one input"
  }
  for entry in inputs {
    if entry.key == "" {
      fail f"{name}: invalid input name"
    }
    if !hashing.is_sha256(entry.value) {
      fail f"{name}: {entry.key} must be a sha256 digest"
    }
  }
  var any_inputs: Map[Any] = {}
  for entry in inputs {
    any_inputs = any_inputs.set(entry.key, entry.value)
  }
  var material: Map[Any] = {}
  material = material.set("phase", name)
  material = material.set("inputs", any_inputs)
  Ok(common.identity_text(common.canonical_json(material)?))
}

proc read_record_text(text: Str) -> Map[Any]? {
  let decoded = match json.decode(text) {
    Ok(value) => value
    Err(_) => { return null }
  }
  match decoded {
    fields is Map[Any] => {
      let version = match fields.get("schema_version") ?? null {
        number is Int => number
        else => 0
      }
      if version == SCHEMA_VERSION {
        fields
      } else {
        null
      }
    }
    else => null
  }
}

proc read_record(path: Path) -> Map[Any]? {
  if !common.is_file(path) {
    return null
  }
  let text = match path.read_text() {
    Ok(value) => value
    Err(_) => { return null }
  }
  read_record_text(text)
}

proc write_record(path: Path, document: Map[Any]) -> Result[Unit, Error] {
  let temporary = path.parent() / f"{path.name()}.tmp"
  common.write_json_sorted(temporary, document)?
  temporary.rename(to: path, overwrite: true)?
  Ok(())
}

proc inputs_object(inputs: Map[Str]) -> Map[Any] {
  var result: Map[Any] = {}
  for entry in inputs {
    result = result.set(entry.key, entry.value)
  }
  result
}

proc record_matches(record: Map[Any], fingerprint: Str, inputs: Map[Str], directory: Path) -> Bool {
  let recorded_fingerprint = match record.get("fingerprint") ?? null {
    text is Str => text
    else => ""
  }
  if recorded_fingerprint != fingerprint {
    return false
  }
  let expected_inputs = inputs_object(inputs)
  let recorded_inputs = match record.get("inputs") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  if (json.encode(recorded_inputs) ?? "") != (json.encode(expected_inputs) ?? "") {
    return false
  }
  let recorded_digest = match record.get("output_digest") ?? null {
    text is Str => text
    else => ""
  }
  let current = match common.tree_digest(directory, exclude: [RECORD, STATE]) {
    Ok(value) => value
    Err(_) => ""
  }
  recorded_digest == current
}

## Run one phase, reusing a matching completed record.
export proc phase_run(
  cache: PhaseCache,
  name: Str,
  inputs: Map[Str],
  context: Any,
  action: PhaseAction,
) -> Result[PhaseResult, Error] {
  let fingerprint = phase_fingerprint(cache, name, inputs)?
  let directory = phase_directory(cache, name)
  let record_path = directory / RECORD
  let existing = read_record(record_path)
  if let record = existing {
    if record_matches(record, fingerprint, inputs, directory) {
      return Ok(PhaseResult(fingerprint:, reused: true, directory:))
    }
  }
  directory.remove(missing_ok: true)?
  directory.mkdir(parents: true)?
  var state_document: Map[Any] = {}
  state_document = state_document.set("schema_version", SCHEMA_VERSION)
  state_document = state_document.set("phase", name)
  state_document = state_document.set("fingerprint", fingerprint)
  state_document = state_document.set("status", "running")
  write_record(directory / STATE, state_document)?
  var completed = false
  defer {
    if !completed {
      var interrupted = state_document
      interrupted = interrupted.set("status", "interrupted")
      let _ = write_record(directory / STATE, interrupted)
    }
  }
  match action(directory, context) {
    Ok(_) => {}
    Err(failure) => {
      var interrupted = state_document
      interrupted = interrupted.set("status", "interrupted")
      let _ = write_record(directory / STATE, interrupted)
      completed = true
      return Err(failure)
    }
  }
  let output_digest = common.tree_digest(directory, exclude: [RECORD, STATE])?
  var record: Map[Any] = {}
  record = record.set("schema_version", SCHEMA_VERSION)
  record = record.set("phase", name)
  record = record.set("fingerprint", fingerprint)
  record = record.set("inputs", inputs_object(inputs))
  record = record.set("output_digest", output_digest)
  write_record(record_path, record)?
  (directory / STATE).remove(missing_ok: true)?
  completed = true
  Ok(PhaseResult(fingerprint:, reused: false, directory:))
}

proc unpacked_size(tree: Path) -> Result[Int, Error] {
  var total = 0
  for entry in fs.walk(tree, gitignore: false, hidden: true, stat: false)? {
    let info = fs.stat(entry.path, follow_symlinks: false)?
    if info.kind == "file" {
      total += info.size
    }
  }
  Ok(total)
}

## Qualify an archive into the generation store under an exclusive lock.
export proc qualify_generation(
  store: Path,
  archive: Path,
  expected_digest: Str,
  context: Any,
  action: QualifyAction,
) -> Result[Path, Error] {
  store.mkdir(parents: true)?
  let _lock = fs.lock(store / ".lock")?
  if common.sha256_file(archive)? != expected_digest {
    fail "archive digest does not match the candidate"
  }
  let candidate = common.mkdtemp(".candidate-", store)?
  defer candidate.remove(missing_ok: true)
  let copied = candidate / "artifact.tar.xz"
  let _ = fs.copy_file(archive, copied)?
  if common.sha256_file(copied)? != expected_digest {
    fail "archive changed while copying"
  }
  match package_lib.inspect_package(copied) {
    Ok(_) => {}
    Err(failure) => { fail f"invalid candidate: {failure.message}" }
  }
  let tree = match inputs_lib.safe_extract(copied, candidate / "tree") {
    Ok(value) => value
    Err(failure) => { fail f"invalid candidate: {failure.message}" }
  }
  let before = common.tree_digest(tree)?
  let results = match action(tree, context) {
    Ok(value) => value
    Err(failure) => { return Err(failure) }
  }
  match results {
    fields is Map[Any] => {
      if fields.len() == 0 {
        fail "qualification produced no results"
      }
    }
    else => { fail "qualification produced no results" }
  }
  if common.tree_digest(tree)? != before or common.sha256_file(copied)? != expected_digest {
    fail "qualification changed the candidate"
  }
  var document: Map[Any] = {}
  document = document.set("archive_sha256", expected_digest)
  document = document.set("archive_size", fs.stat(copied, follow_symlinks: true)?.size)
  document = document.set("unpacked_size", unpacked_size(tree)?)
  document = document.set("qualification", results)
  let results_path = candidate / "results.json"
  common.write_json_sorted(results_path, document)?
  let final = store / expected_digest
  if common.exists(final) {
    if common.sha256_file(final / "artifact.tar.xz")? != expected_digest
      or common.tree_digest(final / "tree")? != before {
      fail "existing generation is inconsistent"
    }
    results_path.rename(to: final / "results.json", overwrite: true)?
  } else {
    candidate.rename(to: final)?
  }
  let link = store / f".active-{process.current_pid()?}"
  defer link.remove(missing_ok: true)
  fs.symlink(Path(f"{final.name()}/tree"), link)?
  link.rename(to: store / "active", overwrite: true)?
  Ok(final)
}

## The output digest a phase record carries, or a failure when it has none.
export proc recorded_digest(record: Map[Any]) -> Result[Str, Error] {
  match record.get("output_digest") ?? null {
    text is Str => {
      if text != "" { return Ok(text) }
    }
    else => {}
  }
  fail "phase record lacks an output digest"
}
