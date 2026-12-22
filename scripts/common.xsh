##! Shared paths, JSON, process and string helpers for the cmake-build controller.

use hashing

## The message printed when an owned run is interrupted.
export const INTERRUPTED = "cmake-build: interrupted. Retry to start a fresh run with the pinned inputs."

## One captured command status.
export type RunStatus = {code: Int, stdout: Str, stderr: Str}

## Resolve the repository root from the entry script or the current directory.
export proc root() [fs, process, error] -> Result[Path, Error] {
  let from_script = match process.script_path() {
    Ok(value) => true,
    Err(_) => false
  }
  let script = if from_script {
    process.script_path()?
  } else {
    fs.cwd()?
  }
  let resolved = match script.resolve() {
    Ok(value) => value,
    Err(_) => script
  }
  let start = if from_script { resolved.parent() } else { resolved }
  var current = start
  loop {
    if is_file(current / "build.xsh") and is_file(current / "sources.lock.json") {
      return Ok(current)
    }
    let parent = current.parent()
    if parent == current {
      break
    }
    current = parent
  }
  Ok(start)
}

## True when the path exists after following a final symlink.
export proc exists(target: Path) -> Bool {
  target.exists() ?? false
}

## True when the path exists without following a final symlink.
export proc lstat_exists(target: Path) -> Bool {
  match fs.stat(target, follow_symlinks: false) {
    Ok(_) => true
    Err(_) => false
  }
}

## True when the path is a regular file after following a final symlink.
export proc is_file(target: Path) -> Bool {
  match fs.stat(target, follow_symlinks: true) {
    Ok(info) => info.kind == "file"
    Err(_) => false
  }
}

## True when the path is a directory after following a final symlink.
export proc is_dir(target: Path) -> Bool {
  match fs.stat(target, follow_symlinks: true) {
    Ok(info) => info.kind == "dir"
    Err(_) => false
  }
}

## True when the path is a symlink.
export proc is_symlink(target: Path) -> Bool {
  target.is_symlink() ?? false
}

## True when the path is a regular file and executable.
export proc is_executable(target: Path) -> Bool {
  match fs.stat(target, follow_symlinks: true) {
    Ok(info) => info.kind == "file" and info.mode.bit_and(0o111) != 0
    Err(_) => false
  }
}

## Create a directory and its missing parents.
export proc ensure_dir(target: Path) -> Result[Unit, Error] {
  if !is_dir(target) {
    target.mkdir(parents: true)?
  }
  Ok(())
}

## Remove a file or directory tree when it exists.
export proc remove_path(target: Path) -> Result[Unit, Error] {
  if exists(target) or lstat_exists(target) {
    target.remove(missing_ok: true)?
  }
  Ok(())
}

## Resolve a path that may not exist: symlinks are followed in the part that does.
export proc resolve_loose(input: Path) [fs, error] -> Result[Path, Error] {
  if let Ok(found) = input.resolve() {
    return Ok(found)
  }
  let absolute = path.absolute(input)?
  var pending: List[Str] = []
  var current = absolute
  while true {
    if let Ok(resolved) = current.resolve() {
      var result = resolved
      var index = pending.len()
      while index > 0 {
        index -= 1
        let part = pending[index]
        if part == ".." {
          result = result.parent()
        } else if part != "." and part != "" {
          result = result / part
        }
      }
      return Ok(result)
    }
    let parent = current.parent()
    if parent == current {
      return Ok(absolute)
    }
    pending += [current.name()]
    current = parent
  }
  Ok(absolute)
}

## Read and decode one JSON document.
export proc read_json(target: Path) -> Result[Any, Error] {
  let text = match target.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"cannot read {target}: {failure.message}" }
  }
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(failure) => { fail f"cannot read {target}: {failure.message}" }
  }
}

## Write JSON with sorted keys, two-space indentation and a trailing newline.
export proc write_json_sorted(target: Path, value: Any) -> Result[Unit, Error] {
  let rendered = json.encode(value, pretty: true)?
  target.parent().mkdir(parents: true)?
  target.write_atomic(rendered + "\n")?
  Ok(())
}

## Compact, key-sorted JSON.
export proc canonical_json(value: Any) -> Result[Str, Error] {
  Ok(json.encode(value)?)
}

## The lowercase SHA-256 of text.
export pure identity_text(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

## The lowercase SHA-256 of bytes.
export pure identity_bytes(data: Bytes) -> Str {
  hash.sha256(data).hex()
}

## The lowercase SHA-256 and byte size of one file.
export proc digest_file(target: Path) -> Result[hashing.FileDigest, Error] {
  match hashing.digest_file(target) {
    Ok(value) => Ok(value)
    Err(failure) => { fail failure.message }
  }
}

## The lowercase SHA-256 of one file.
export proc sha256_file(target: Path) -> Result[Str, Error] {
  match hashing.sha256_file(target) {
    Ok(value) => Ok(value)
    Err(failure) => { fail failure.message }
  }
}

proc record_part(parts: List[Bytes], text: Str) -> List[Bytes] {
  var result = parts
  result += [bytes.from_text(text), bytes.from_ints([0])?]
  result
}

proc tree_parts(root_path: Path, relative: Str, excluded: List[Str]) -> Result[List[Bytes], Error] {
  var parts: List[Bytes] = []
  let children = fs.children(root_path)? |> sort-by .name |> collect()
  for child in children {
    let name = child.name
    if relative == "" and name in excluded {
      continue
    }
    let location = if relative == "" { name } else { f"{relative}/{name}" }
    let info = fs.stat(child.path, follow_symlinks: false)?
    if info.kind == "symlink" {
      let target = child.path.readlink()?
      parts = record_part(parts, "link")
      parts = record_part(parts, location)
      parts = record_part(parts, target.display())
    } else if info.kind == "dir" {
      parts = record_part(parts, "dir")
      parts = record_part(parts, location)
      parts += tree_parts(child.path, location, excluded)?
    } else if info.kind == "file" {
      parts = record_part(parts, "file")
      parts = record_part(parts, location)
      parts = record_part(parts, if info.mode.bit_and(0o111) != 0 { "x" } else { "-" })
      parts = record_part(parts, hashing.sha256_file(child.path)?)
    } else {
      parts = record_part(parts, "special")
      parts = record_part(parts, location)
    }
  }
  Ok(parts)
}

## Digest a tree's paths, types, executable bits, link targets, and file contents.
export proc tree_digest(root_path: Path, exclude: List[Str] = []) -> Result[Str, Error] {
  let parts = tree_parts(root_path, "", exclude)?
  Ok(hash.sha256(bytes.concat(parts)).hex())
}

## Read a field from a JSON object with a fallback for absent keys.
export pure field(map: Map[Any], key: Str, fallback: Any = null) -> Any {
  if key in map {
    map.get(key) ?? fallback
  } else {
    fallback
  }
}

## Read a string field from a JSON object.
export pure field_text(map: Map[Any], key: Str, fallback: Str = "") -> Str {
  match field(map, key) {
    value is Str => value
    else => fallback
  }
}

## Read an object field from a JSON object, or an empty object.
export pure field_map(map: Map[Any], key: Str) -> Map[Any] {
  match field(map, key) {
    value is Map[Any] => value
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
}

## Read a list field from a JSON object, or an empty list.
export pure field_list(map: Map[Any], key: Str) -> List[Any] {
  match field(map, key) {
    value is List[Any] => value
    else => []
  }
}

## Keep the string items of a JSON list.
export pure strings(value: Any) -> List[Str] {
  match value {
    items is List[Any] => {
      var result: List[Str] = []
      for item in items {
        if item is Str {
          result += [item]
        }
      }
      result
    }
    else => []
  }
}

## Read a string list field from a JSON object.
export pure field_strings(map: Map[Any], key: Str) -> List[Str] {
  strings(field(map, key))
}

## Remove duplicate strings while keeping the first occurrence.
export pure dedupe(values: List[Str]) -> List[Str] {
  var seen: Set[Str] = set.empty()
  var result: List[Str] = []
  for value in values {
    if !(value in seen) {
      seen = seen.add(value)
      result += [value]
    }
  }
  result
}

## Sort strings.
export pure sorted_strings(values: List[Str]) -> List[Str] {
  values |> sort |> collect()
}

## Join names for a diagnostic, or say that there are none.
export pure listed(values: List[Str]) -> Str {
  if values.len() == 0 { "none" } else { values.join(separator: ", ") }
}

## Compare two JSON values structurally.
export pure json_same(left: Any, right: Any) -> Bool {
  (json.encode(left) ?? "!") == (json.encode(right) ?? "?")
}

## Count non-overlapping occurrences of a substring.
export proc count_text(text: Str, needle: Str) -> Int {
  if needle == "" {
    return text.count_chars() + 1
  }
  var count = 0
  var remaining = text
  loop {
    let found = remaining.find(needle)
    if found == null {
      break
    }
    let index = found ?? 0
    count += 1
    remaining = remaining.byte_slice(index + needle.byte_len())
  }
  count
}

## Truncate text to a number of characters.
export pure truncate(value: Str, limit: Int) -> Str {
  if value.count_chars() <= limit {
    value
  } else {
    value[0..limit]
  }
}

## Keep the last `limit` characters of text.
export pure tail_text(value: Str, limit: Int) -> Str {
  let size = value.count_chars()
  if size <= limit {
    value
  } else {
    value[size - limit..size]
  }
}

## Read every environment variable into a raw-byte map.
export proc current_environment() [env, error] -> Result[Map[Bytes], Error] {
  var kept: Map[Bytes] = {}
  for entry in env.entries()? {
    kept = kept.set(entry.name.utf8()?, entry.value)
  }
  Ok(kept)
}

## Add or replace a UTF-8 variable in a raw-byte environment map.
export pure environment_set(environment: Map[Bytes], name: Str, value: Str) -> Map[Bytes] {
  environment.set(name, bytes.from_text(value))
}

## Remove a variable from a raw-byte environment map.
export pure environment_remove(environment: Map[Bytes], name: Str) -> Map[Bytes] {
  if name in environment {
    environment.remove(name)
  } else {
    environment
  }
}

## Read a UTF-8 environment variable from a raw-byte map.
export pure environment_text(environment: Map[Bytes], name: Str, fallback: Str = "") -> Str {
  if name in environment {
    let value = environment.get(name) ?? bytes.from_text("")
    match value.utf8() {
      Ok(text) => text
      Err(_) => fallback
    }
  } else {
    fallback
  }
}

## Copy a raw-byte environment map and overlay text variables.
export pure environment_overlay(environment: Map[Bytes], values: Map[Str]) -> Map[Bytes] {
  var result = environment
  for entry in values {
    result = result.set(entry.key, bytes.from_text(entry.value))
  }
  result
}

proc status_code(status: Status) -> Result[Int, Error] {
  if status.signaled() {
    return Ok(0 - status.signal_number()?)
  }
  if status.exited() {
    return Ok(status.exit_code()?)
  }
  Err(error.failure("command could not be started"))
}

proc wait_child(child: ProcessHandle, timeout_ms: Int?) -> Result[Status, Error] {
  if let limit = timeout_ms {
    let started = time.monotonic()?
    loop {
      let done = process.wait_timeout([child], 50ms)?
      if let completed = done {
        return Ok(completed.status)
      }
      let elapsed_ms = (time.monotonic()? - started) / 1000000
      if elapsed_ms >= limit {
        let _ = child.cancel(signal: "TERM", kill_after: 100ms)
        return Err(error.failure(f"command timed out after {limit} ms"))
      }
    }
  }
  loop {
    let done = process.wait_timeout([child], 200ms)?
    if let completed = done {
      return Ok(completed.status)
    }
  }
  Err(error.failure("command wait ended unexpectedly"))
}

proc capture_plan(words: List[Str], cwd: Path, env_map: Map[Bytes]?, out: Path, err: Path) -> Command {
  if let environment = env_map {
    process.command_argv(
      words[0], words, cwd:, env: environment, env_clear: true,
      stdout: out, stderr: err, new_session: true,
    )
  } else {
    process.command_argv(words[0], words, cwd:, stdout: out, stderr: err, new_session: true)
  }
}

## Run a command, capturing stdout and stderr and returning its status.
export proc run_capture(
  command: List[Str],
  cwd: Path? = null,
  env_map: Map[Bytes]? = null,
  timeout_ms: Int? = null,
) -> Result[RunStatus, Error] {
  let words = command
  let out_file = fs.tempfile()?
  let err_file = fs.tempfile()?
  let out_path = out_file.root.host_path()? / out_file.path
  let err_path = err_file.root.host_path()? / err_file.path
  let plan = capture_plan(words, cwd ?? Path("."), env_map, out_path, err_path)
  let child = spawn plan ?
  let status = wait_child(child, timeout_ms)?
  let code = status_code(status)?
  Ok(RunStatus(
    code: code,
    stdout: out_path.read_bytes()?.decode_lossy(),
    stderr: err_path.read_bytes()?.decode_lossy(),
  ))
}

## Run a command and return its status, failing only when it could not start.
export proc attempt(
  command: List[Str],
  cwd: Path? = null,
  env_map: Map[Bytes]? = null,
  timeout_ms: Int? = null,
) -> Result[RunStatus, Error] {
  run_capture(command, cwd:, env_map:, timeout_ms:)
}

## Run a command and return its stdout, failing on a nonzero status.
export proc run_checked(
  command: List[Str],
  cwd: Path? = null,
  env_map: Map[Bytes]? = null,
  timeout_ms: Int? = null,
) -> Result[Str, Error] {
  let result = match run_capture(command, cwd:, env_map:, timeout_ms:) {
    Ok(value) => value
    Err(failure) => { fail f"{command[0]} could not complete: {failure.message}" }
  }
  if result.code != 0 {
    fail f"{command[0]} failed ({result.code}):\n{tail_text(result.stdout, 4000)}\n{tail_text(result.stderr, 4000)}"
  }
  Ok(result.stdout)
}

## Run a command with its output discarded, failing on a nonzero status.
export proc run_quiet(
  command: List[Str],
  cwd: Path? = null,
  env_map: Map[Bytes]? = null,
  timeout_ms: Int? = null,
) -> Result[Unit, Error] {
  let _ = run_checked(command, cwd:, env_map:, timeout_ms:)?
  Ok(())
}

## Run a command with inherited output, replaying its captured bytes.
export proc run_inherited(command: List[Str], cwd: Path? = null, env_map: Map[Bytes]? = null, timeout_ms: Int? = null) -> Result[Int, Error] {
  let result = run_capture(command, cwd:, env_map:, timeout_ms:)?
  io.write_stdout(result.stdout)?
  io.write_stderr(result.stderr)?
  Ok(result.code)
}

## Find an executable on PATH, or null.
export proc which(name: Str, path_value: Str? = null) [env, fs, error] -> Result[Str?, Error] {
  if "/" in name {
    let candidate = Path(name)
    return Ok(candidate.display()) when is_executable(candidate)
    return Ok(null)
  }
  let search = if let supplied = path_value { supplied } else { env.get_or("PATH", "")? }
  for entry in search.split(separator: ":") {
    let directory = if entry == "" { "." } else { entry }
    let candidate = Path(directory) / name
    if is_executable(candidate) {
      return Ok(candidate.display())
    }
  }
  Ok(null)
}

## Create a scratch directory under `parent` with `prefix` and a random suffix.
export proc mkdtemp(prefix: Str, parent: Path) [fs, env, error] -> Result[Path, Error] {
  parent.mkdir(parents: true)?
  var attempt = 0
  while attempt < 100 {
    let nonce = hash.sha256(random.bytes(16)?).hex()[0..12]
    let candidate = parent / f"{prefix}{nonce}"
    match candidate.mkdir() {
      Ok(_) => { return Ok(candidate) }
      Err(failure) if failure.errno == 17 => {}
      Err(failure) => { return Err(failure) }
    }
    attempt += 1
  }
  Err(error.failure("could not create a temporary directory"))
}

## Record a handled signal for the deferred re-raise; a repeat kills this process at once.
export proc record_signal(marker: Path, signal: Str) [fs, process, error] -> Result[Unit, Error] {
  if marker.exists()? {
    process.set_signal_action(signal, "default")?
    unix.exec(process.command_argv("kill", ["kill", "-s", signal, f"{process.current_pid()?}"]))
  }
  marker.write(signal)?
  Ok(())
}

## End this process by the recorded signal after cleanup.
export proc reraise(marker: Path) [fs, process, error] -> Result[Unit, Error] {
  if !(marker.exists() ?? false) {
    return Ok()
  }
  let signal = marker.read_text()?
  marker.remove()?
  process.set_signal_action(signal, "default")?
  unix.exec(process.command_argv("kill", ["kill", "-s", signal, f"{process.current_pid()?}"]))
}

## Join words for a shell or a CMake flag variable. Words with `=` stay bare:
## CMake strips the outer quotes from a value that starts and ends with one, which
## merges the flags between them. `shlex.join` quotes those words.
export pure shell_join(words: List[Str]) -> Str {
  var parts: List[Str] = []
  for word in words {
    if word == "" {
      parts += ["''"]
    } else if rx"^[A-Za-z0-9_@%+=:,./-]+$".matches(word) {
      parts += [word]
    } else {
      parts += ["'" + word.replace("'", with: "'\"'\"'") + "'"]
    }
  }
  parts.join(separator: " ")
}
