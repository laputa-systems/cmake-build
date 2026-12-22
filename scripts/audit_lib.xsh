##! Audit ELF linkage, hardening and Mach-O product policy.

use archive
use common
use elf_file
use regex
use targets_lib

type ProgramInfo = {kind: Str, offset: Int, filesize: Int}
type DynamicInfo = {kind: Str, library: Str, flags: List[Str]}
type ParsedElf = {programs: List[ProgramInfo], dynamics: List[DynamicInfo], sections: List[Str]}
type ArchiveReport = {name: Str, comment: Str}
type MachoHeaderInfo = {cputype: Int, filetype: Int}

proc first_index(items: List[Str], value: Str) -> Int? {
  for index in range(items.len()) {
    if items[index] == value {
      return index
    }
  }
  null
}

proc replace_at(items: List[Str], index: Int, value: Str) -> List[Str] {
  var result: List[Str] = []
  for current in range(items.len()) {
    if current == index { result += [value] } else { result += [items[current]] }
  }
  result
}

proc map_of(value: Any) -> Result[Map[Any], Error] {
  match value {
    fields is Map[Any] => Ok(fields)
    else => { fail "invalid shape" }
  }
}

proc text_of(value: Any) -> Result[Str, Error] {
  match value {
    text is Str => Ok(text)
    else => { fail "invalid shape" }
  }
}

proc int_of(value: Any) -> Result[Int, Error] {
  match value {
    number is Int => Ok(number)
    else => { fail "invalid shape" }
  }
}

proc run_tool(tool: Path, arguments: List[Str]) -> Result[Str, Error] {
  var command: List[Str] = [tool.display()]
  command += arguments
  let result = match common.attempt(command, timeout_ms: 120000) {
    Ok(value) => value
    Err(failure) => { fail f"{tool.name()} failed: {failure.message}" }
  }
  if result.code != 0 {
    fail f"{tool.name()} failed ({result.code}): {result.stderr.trim()}"
  }
  Ok(result.stdout)
}

proc parse_report(text: Str) -> Result[ParsedElf, Error] {
  let decoded = match json.decode(text) {
    Ok(value) => value
    Err(_) => { fail "invalid JSON" }
  }
  let report = match decoded {
    items is List[Any] => items
    else => { fail "not a list" }
  }
  if report.len() != 1 {
    fail "expected exactly one ELF"
  }
  let fields = map_of(report[0])?
  var programs: List[ProgramInfo] = []
  let raw_headers = match fields.get("ProgramHeaders") ?? null {
    items is List[Any] => items
    else => { fail "missing ProgramHeaders" }
  }
  for raw in raw_headers {
    let entry = map_of(raw)?
    let header = map_of(entry.get("ProgramHeader") ?? null)?
    let type_map = map_of(header.get("Type") ?? null)?
    let kind = text_of(type_map.get("Name") ?? null)?
    let offset = int_of(header.get("Offset") ?? null)?
    let filesize = int_of(header.get("FileSize") ?? null)?
    programs += [ProgramInfo(kind:, offset:, filesize:)]
  }
  var dynamics: List[DynamicInfo] = []
  if "DynamicSection" in fields {
    let raw_dynamics = match fields.get("DynamicSection") ?? null {
      items is List[Any] => items
      else => []
    }
    for raw in raw_dynamics {
      let entry = map_of(raw)?
      let kind = match entry.get("Type") ?? null {
        text is Str => text
        else => ""
      }
      let library = match entry.get("Library") ?? null {
        text is Str => text
        else => ""
      }
      var flags: List[Str] = []
      if "Flags" in entry {
        let raw_flags = match entry.get("Flags") ?? null {
          items is List[Any] => items
          else => []
        }
        for flag in raw_flags {
          if flag is Str {
            flags += [flag]
          }
        }
      }
      dynamics += [DynamicInfo(kind:, library:, flags:)]
    }
  }
  var sections: List[Str] = []
  let raw_sections = match fields.get("Sections") ?? null {
    items is List[Any] => items
    else => { fail "missing Sections" }
  }
  for raw in raw_sections {
    let entry = map_of(raw)?
    let section = map_of(entry.get("Section") ?? null)?
    let name_map = map_of(section.get("Name") ?? null)?
    sections += [text_of(name_map.get("Name") ?? null)?]
  }
  Ok(ParsedElf(programs:, dynamics:, sections:))
}

proc has_match(pattern: Str, text: Str) -> Bool {
  let compiled = match regex.compile(pattern) {
    Ok(value) => value
    Err(_) => { return false }
  }
  compiled.find(text).len() > 0
}

## Audit one ELF executable's hardening, linkage and provenance.
export proc audit_elf(binary: Path, target: targets_lib.Target, tools: Path) -> Result[Unit, Error] {
  let violations = match elf_file.hardening_violations(binary, machine: target.elf_machine) {
    Ok(value) => value
    Err(failure) => { fail f"invalid ELF {binary}: {failure.message}" }
  }
  if violations.len() > 0 {
    let problems = violations.join(separator: "; ")
    fail f"ELF hardening: {problems}"
  }
  let output = run_tool(tools / "llvm-readelf", ["-h", "-l", "-d", "-S", "--elf-output-style=JSON", binary.display()])?
  let parsed = match parse_report(output) {
    Ok(value) => value
    Err(failure) => { fail f"invalid ELF report for {binary}: {failure.message}" }
  }
  var kinds: Set[Str] = set.empty()
  var interpreter_info: ProgramInfo? = null
  for item in parsed.programs {
    kinds = kinds.add(item.kind)
    if item.kind == "PT_INTERP" {
      interpreter_info = item
    }
  }
  var entry_kinds: Set[Str] = set.empty()
  var flags: Set[Str] = set.empty()
  var needed: List[Str] = []
  for item in parsed.dynamics {
    entry_kinds = entry_kinds.add(item.kind)
    for flag in item.flags {
      flags = flags.add(flag)
    }
    if item.kind == "NEEDED" and item.library != "" {
      needed += [item.library]
    }
  }
  if !("PIE" in flags) {
    fail "ELF is not marked PIE"
  }
  if "RPATH" in entry_kinds or "RUNPATH" in entry_kinds {
    fail "ELF contains RPATH or RUNPATH"
  }
  let loader_parts = target.musl_loader.split(separator: "/")
  let expected_needed = loader_parts[loader_parts.len() - 1].replace("ld-musl-", with: "libc.musl-")
  if let info = interpreter_info {
    let data = match binary.read_bytes() {
      Ok(value) => value
      Err(failure) => { fail f"invalid ELF {binary}: {failure.message}" }
    }
    if info.offset < 0 or info.filesize < 0 or info.offset + info.filesize > data.len() {
      fail "ELF uses an unapproved interpreter or dynamic dependency"
    }
    let raw = data.slice(info.offset, info.filesize)
    var end = raw.len()
    while end > 0 and (raw.byte_at(end - 1) ?? -1) == 0 {
      end -= 1
    }
    let loader = match raw.slice(0, end).utf8() {
      Ok(value) => value
      Err(_) => { fail "ELF uses an unapproved interpreter or dynamic dependency" }
    }
    var allowed = true
    for dependency in needed {
      if dependency != expected_needed {
        allowed = false
      }
    }
    if loader != target.musl_loader or !allowed {
      fail "ELF uses an unapproved interpreter or dynamic dependency"
    }
  } else {
    if needed.len() > 0 {
      fail "static PIE has dynamic dependencies"
    }
  }
  if ".gnu.version_r" in parsed.sections {
    fail "ELF contains unapproved symbol versions"
  }
  if !(".comment" in parsed.sections) {
    fail "ELF lacks compiler provenance"
  }
  let comment = run_tool(tools / "llvm-readelf", ["--string-dump=.comment", binary.display()])?
  let _ = run_tool(tools / "llvm-objdump", ["-s", "-j", ".comment", binary.display()])?
  if "GCC:" in comment {
    fail "ELF contains GCC compiler provenance"
  }
  let symbols = run_tool(tools / "llvm-nm", [binary.display()])?
  if has_match(r"(?m)\s(?:OPENSSL_|SSL_|EVP_|BIO_|X509_|CRYPTO_|PEM_|ASN1_|ERR_get_error|ERR_error_string|ERR_peek_error|ERR_clear_error)[A-Za-z0-9_]*$", symbols) {
    fail "ELF contains OpenSSL API symbols"
  }
  let string_output = run_tool(tools / "llvm-strings", [binary.display()])?
  if has_match(r"GLIBC_[0-9]|GLIBCXX_[0-9]|CXXABI_[0-9]|\blib(?:gcc(?:_s)?|stdc\+\+|ssl|crypto)\.(?:so|a)", string_output) {
    fail "ELF contains an unapproved runtime or OpenSSL library"
  }
  let version_identifiers = ["openssl", "openssl/", "archive_openssl_version"]
  let probe_pattern = match regex.compile(r"(?i)openssl[_-]probe|try_init_openssl_env_vars") {
    Ok(value) => value
    Err(_) => { fail "ELF contains unapproved OpenSSL text" }
  }
  for line in string_output.split(separator: "\n") {
    let remaining = probe_pattern.replace(line, with: "")
    if "openssl" in remaining.lower() and !(line.lower() in version_identifiers) {
      fail "ELF contains unapproved OpenSSL text"
    }
  }
  if has_match(r"/home/|/src/\.work(?:/|\b)|\.work/", string_output) {
    fail "ELF contains a build-host path"
  }
  Ok(())
}

## Strip debug information to a new file and audit the result.
export proc strip_debug_elf(binary: Path, destination: Path, target: targets_lib.Target, tools: Path) -> Result[Unit, Error] {
  let left = match common.resolve_loose(binary) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let right = match common.resolve_loose(destination) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  if left == right {
    fail "stripping requires a separate destination"
  }
  match run_tool(tools / "llvm-strip", ["--strip-debug", "-o", destination.display(), binary.display()]) {
    Ok(_) => {}
    Err(failure) => {
      destination.remove(missing_ok: true)?
      return Err(failure)
    }
  }
  match audit_elf(destination, target, tools) {
    Ok(_) => Ok(())
    Err(failure) => {
      destination.remove(missing_ok: true)?
      Err(failure)
    }
  }
}

## The archive member names selected by linker extraction evidence.
export proc selected_members(extract: Path) -> Result[List[Str], Error] {
  let text = match extract.read_text() {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let lines = text.split(separator: "\n")
  if lines.len() == 0 or lines[0] != "reference\textracted\tsymbol" {
    fail "invalid linker extraction evidence"
  }
  var selected: List[Str] = []
  let member_pattern = regex.compile(r"^(.*\.a)\(([^()]*)\)$")?
  for index in range(1, lines.len()) {
    let line = lines[index]
    if line == "" {
      continue
    }
    let fields = line.split(separator: "\t", maxsplit: 2)
    if fields.len() != 3 {
      fail "invalid extracted archive member"
    }
    if member_pattern.captures(fields[1]).len() < 3 {
      fail "invalid extracted archive member"
    }
    if !(fields[1] in selected) {
      selected += [fields[1]]
    }
  }
  if selected.len() == 0 {
    fail "linker extracted no archive members"
  }
  selected
}

## Audit the archives named in linker extraction evidence.
export proc audit_archives(extract: Path, directory: Path, tools: Path) -> Result[Unit, Error] {
  var grouped: Map[List[Str]] = {}
  let member_pattern = regex.compile(r"^(.*\.a)\(([^()]*)\)$")?
  for name in selected_members(extract)? {
    let captures = member_pattern.captures(name)
    let archive_text = captures[1]
    let member = captures[2]
    let archive_path = if archive_text.starts_with("/") { Path(archive_text) } else { directory / archive_text }
    let key = archive_path.display()
    var members: List[Str] = match grouped.get(key) {
      Ok(value) => value
      Err(_) => []
    }
    if !(member in members) {
      members += [member]
    }
    grouped = grouped.set(key, members)
  }
  let archive_pattern = regex.compile(r"^lib(?:gcc(?:_s)?|stdc\+\+|ssl|crypto)\.")?
  let report_pattern = regex.compile(r".*\(([^()]*)\)$")?
  for entry in grouped {
    let archive_path = Path(entry.key)
    if archive_pattern.find(archive_path.name()).len() > 0 {
      fail f"unapproved linked archive: {archive_path}"
    }
    let output = run_tool(tools / "llvm-readelf", ["-p", ".comment", archive_path.display()])?
    let lines = output.split(separator: "\n")
    var records: List[ArchiveReport] = []
    var current_name = ""
    var comment_lines: List[Str] = []
    var started = false
    for line in lines {
      if line.starts_with("File: ") {
        if started {
          records += [{name: current_name, comment: comment_lines.join(separator: "\n")}]
        }
        started = true
        current_name = line.byte_slice(6)
        comment_lines = []
      } else if started {
        comment_lines += [line]
      }
    }
    if started {
      records += [{name: current_name, comment: comment_lines.join(separator: "\n")}]
    }
    var seen: Set[Str] = set.empty()
    for record in records {
      let captures = report_pattern.captures(record.name)
      if captures.len() < 2 {
        fail f"invalid archive member report: {record.name}"
      }
      let member = captures[1]
      if member in entry.value {
        seen = seen.add(member)
        if "GCC:" in record.comment {
          fail f"GCC compiler provenance in {archive_path}({member})"
        }
      }
    }
    var missing: List[Str] = []
    for member in entry.value {
      if !(member in seen) {
        missing += [member]
      }
    }
    if missing.len() > 0 {
      fail f"archive members missing from inspection: {archive_path}: {common.listed(missing |> sort |> collect())}"
    }
  }
  Ok(())
}

## Run the linker audit wrapper, returning the linker's status.
export proc prelink(tools: Path, command: List[Str]) -> Result[Int, Error] {
  let cwd = fs.cwd()?
  let scratch = common.mkdtemp("link-audit-", cwd)?
  defer scratch.remove(missing_ok: true)
  var probe = command
  let output_index = if let found = first_index(command, "-o") {
    found
  } else {
    fail "link command lacks output or extraction evidence"
  }
  let map_index = if let found = first_index(command, "-Map") {
    found
  } else {
    fail "link command lacks output or extraction evidence"
  }
  var extract_index: Int? = null
  for index in range(command.len()) {
    if command[index].starts_with("--why-extract=") {
      extract_index = index
      break
    }
  }
  let extract_at = if let found = extract_index {
    found
  } else {
    fail "link command lacks output or extraction evidence"
  }
  if output_index + 1 >= command.len() or map_index + 2 >= command.len() {
    fail "link command lacks output or extraction evidence"
  }
  probe = replace_at(probe, output_index + 1, (scratch / "cmake").display())
  probe = replace_at(probe, map_index + 2, (scratch / "cmake.map").display())
  let extract = scratch / "cmake.extract"
  probe = replace_at(probe, extract_at, f"--why-extract={extract.display()}")
  for index in range(probe.len()) {
    if probe[index].starts_with("--dependency-file=") {
      let link_d = (scratch / "link.d").display()
      probe = replace_at(probe, index, f"--dependency-file={link_d}")
    }
  }
  let probe_code = common.run_inherited(probe, cwd)?
  if probe_code != 0 {
    return Ok(probe_code)
  }
  audit_archives(extract, cwd, tools)?
  let selected = selected_members(extract)?
  let final_code = common.run_inherited(command, cwd)?
  if final_code != 0 {
    return Ok(final_code)
  }
  let final_extract = Path(command[extract_at].split(separator: "=", maxsplit: 1)[1])
  match selected_members(final_extract) {
    Ok(actual) => {
      if json.encode(actual |> sort |> collect())? != json.encode(selected |> sort |> collect())? {
        Path(command[output_index + 1]).remove(missing_ok: true)?
        fail "final link selected different archive members from the audited probe"
      }
    }
    Err(failure) => {
      Path(command[output_index + 1]).remove(missing_ok: true)?
      fail failure.message
    }
  }
  Ok(0)
}

proc macho_run(command: List[Str], timeout_sec: Int = 120) -> Result[Str, Error] {
  let result = match common.attempt(command, timeout_ms: timeout_sec * 1000) {
    Ok(value) => value
    Err(failure) => { fail f"{command[0]}: cannot execute: {failure.message}" }
  }
  if result.code != 0 {
    fail f"{command[0]} failed ({result.code}): {result.stderr.trim()}"
  }
  Ok(result.stdout)
}

proc otool(binary: Path, arguments: List[Str]) -> Result[Str, Error] {
  var command: List[Str] = ["otool"]
  command += arguments
  command += [binary.display()]
  macho_run(command)
}

proc macho_filetype(binary: Path) -> Result[MachoHeaderInfo, Error] {
  let output = otool(binary, ["-h"])?
  let compiled = regex.compile(r"0x[0-9a-f]+\s+([0-9]+)\s+[0-9]+\s+0x[0-9a-f]+\s+([0-9]+)")?
  let captures = compiled.captures(output)
  if captures.len() < 3 {
    fail f"{binary}: not a Mach-O executable"
  }
  Ok({cputype: captures[1].parse_int() ?? 0, filetype: captures[2].parse_int() ?? 0})
}

## Audit one Mach-O executable's arch, dependencies and provenance.
export proc audit_macho(binary: Path, target: targets_lib.Target, build_root: Path? = null) -> Result[Unit, Error] {
  if target.executable_format != "mach-o" {
    fail f"{target.triple}: Mach-O audit requires a macOS target"
  }
  if common.is_symlink(binary) or !common.is_file(binary) {
    fail f"{binary}: missing or not a regular file"
  }
  let header = macho_filetype(binary)?
  if header.cputype != 16777228 {
    fail f"{binary}: cputype {header.cputype} is not CPU_TYPE_ARM64"
  }
  if header.filetype != 2 {
    fail f"{binary}: filetype {header.filetype} is not MH_EXECUTE"
  }
  let load = otool(binary, ["-L"])?
  let load_lines = load.split(separator: "\n")
  for index in range(1, load_lines.len()) {
    let line = load_lines[index].trim()
    if line == "" {
      continue
    }
    let fields = line.fields()
    if fields.len() < 1 {
      fail f"{binary}: unparseable load command {line}"
    }
    let name = fields[0]
    if name.starts_with("@rpath/") or name.starts_with("@loader_path/") or name.starts_with("@executable_path/") {
      fail f"{binary}: non-system load path {name}"
    }
    if !name.starts_with("/usr/lib/") and !name.starts_with("/System/Library/") {
      fail f"{binary}: non-system dynamic dependency {name}"
    }
  }
  let headers = otool(binary, ["-l"])?
  if "LC_RPATH" in headers {
    fail f"{binary}: contains LC_RPATH"
  }
  let version_pattern = regex.compile(r"(?s)LC_BUILD_VERSION.*?minos ([0-9]+)\.([0-9]+)")?
  let version_captures = version_pattern.captures(headers)
  if version_captures.len() < 3 {
    fail f"{binary}: lacks LC_BUILD_VERSION"
  }
  let major = version_captures[1].parse_int() ?? 0
  let minor = version_captures[2].parse_int() ?? 0
  let floor_parts = target.deployment_target.split(separator: ".")
  let floor_major = floor_parts[0].parse_int() ?? 0
  let floor_minor = if floor_parts.len() > 1 { floor_parts[1].parse_int() ?? 0 } else { 0 }
  if major != floor_major or minor != floor_minor {
    fail f"{binary}: minos {major}.{minor} does not match deployment target {target.deployment_target}"
  }
  let symbols = macho_run(["nm", "-gU", binary.display()])?
  if has_match(r"(?m)\b(?:OPENSSL_|SSL_|EVP_|BIO_|X509_|CRYPTO_|PEM_|ASN1_|ERR_get_error|ERR_error_string|ERR_peek_error|ERR_clear_error)[A-Za-z0-9_]*$", symbols) {
    fail f"{binary} contains OpenSSL API symbols"
  }
  let string_output = macho_run(["strings", "-a", binary.display()])?
  if has_match(r"/Users/|/home/|\.work/|/src/\.work", string_output) {
    fail f"{binary} contains a build-host path"
  }
  if let root_path = build_root {
    let root_text = root_path.display()
    if root_text != "/" and root_text in string_output {
      fail f"{binary} contains the build root path"
    }
  }
  let version_identifiers = ["openssl", "openssl/", "archive_openssl_version"]
  let probe_pattern = regex.compile(r"(?i)openssl[_-]probe|try_init_openssl_env_vars")?
  for line in string_output.split(separator: "\n") {
    let remaining = probe_pattern.replace(line, with: "")
    if "openssl" in remaining.lower() and !(line.lower() in version_identifiers) {
      fail f"{binary} contains unapproved OpenSSL text"
    }
  }
  if has_match(r"(?m)\b(?:lib(?:gcc(?:_s)?|stdc\+\+|ssl|crypto))\.(?:so|a|dylib)", string_output) {
    fail f"{binary} contains an unapproved runtime or OpenSSL library"
  }
  Ok(())
}

## Audit cmake, ctest and cpack in a staged tree.
export proc audit_macho_tree(root_path: Path, target: targets_lib.Target, build_root: Path? = null) -> Result[Unit, Error] {
  for name in ["cmake", "ctest", "cpack"] {
    audit_macho(root_path / "bin" / name, target, build_root)?
  }
  Ok(())
}

## Validate a relative symlink target inside a Mach-O distribution.
export proc safe_macho_link(name: Str, target: Str) -> Result[Unit, Error] {
  if target == "" or target.starts_with("/") {
    fail f"unsafe symlink {name}: {target}"
  }
  var parents: List[Str] = []
  let name_parent = Path(name).parent()
  if name_parent.display() != "." and name_parent.display() != "" {
    let parts = name_parent.display().split(separator: "/")
    for part in parts {
      parents += [part]
    }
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

## Extract a Mach-O product archive with one top-level directory.
export proc extract_macho_archive(archive_path: Path, destination: Path) -> Result[Path, Error] {
  destination.mkdir(parents: true)?
  let entries = match archive.list(archive_path, .Tar, compression: .Auto) {
    Ok(listing) => listing |> collect()
    Err(failure) => { fail f"invalid archive: {failure.message}" }
  }
  var tops: Set[Str] = set.empty()
  for entry in entries {
    let name = entry.path.display()
    let parts = name.split(separator: "/")
    if name.starts_with("/") or ".." in parts or name == "" {
      fail f"unsafe archive member: {name}"
    }
    match entry.kind {
      archive.EntryKind.Symlink => {
        let link_path = entry.link_name ?? Path("")
        safe_macho_link(name, link_path.display())?
      }
      archive.EntryKind.Hardlink => { fail f"archive member is a hard link: {name}" }
      archive.EntryKind.Directory => {}
      archive.EntryKind.File => {}
      else => { fail f"unsupported archive member: {name}" }
    }
    tops = tops.add(parts[0])
  }
  tops = tops.remove("")
  if tops.to_list().len() != 1 {
    fail "archive members do not share a single top-level directory"
  }
  match archive.extract(archive_path, destination, .Tar, compression: .Auto, collision: .Replace,
                        links: .Contained, special: .Refuse, modes: .Plain) {
    Ok(_) => {}
    Err(failure) => { fail f"invalid archive: {failure.message}" }
  }
  let top_name = tops.to_list()[0]
  let top = destination / top_name
  if !common.is_dir(top) {
    fail "archive top-level entry is not a directory"
  }
  Ok(top)
}

## Verify a packaged prefix's tools and a hello-world build on macOS.
export proc verify_macho_prefix(
  prefix: Path,
  target: targets_lib.Target,
  version: Str,
  build_root: Path? = null,
  scratch: Path? = null,
) -> Result[Map[Any], Error] {
  audit_macho_tree(prefix, target, build_root)?
  let cmake = prefix / "bin" / "cmake"
  let output = macho_run([cmake.display(), "--version"])?
  let first = output.split(separator: "\n")[0]
  if first != f"cmake version {version}" {
    fail f"packaged CMake reports {first}, expected {version}"
  }
  let work = if let supplied = scratch {
    supplied
  } else {
    common.mkdtemp("macho-hello-", common.root()? / ".work" / "tmp")?
  }
  let project = work / "hello"
  let source = project / "src"
  source.mkdir(parents: true)?
  (source / "main.c").write("#include <stdio.h>\nint main(void) { puts(\"hello\"); return 0; }\n")?
  (project / "CMakeLists.txt").write("cmake_minimum_required(VERSION 3.20)\nproject(hello C)\nadd_executable(hello src/main.c)\n")?
  let build = project / "build"
  let _ = macho_run([
    cmake.display(), "-S", project.display(), "-B", build.display(), "-DCMAKE_BUILD_TYPE=Release",
    f"-DCMAKE_OSX_DEPLOYMENT_TARGET={target.deployment_target}",
  ])?
  let jobs = if cpu.count() > 0 { cpu.count() } else { 1 }
  let _ = macho_run([cmake.display(), "--build", build.display(), "--parallel", f"{jobs}"])?
  let hello = build / "hello"
  if !common.is_file(hello) {
    fail "hello-world build did not produce an executable"
  }
  audit_macho(hello, target)?
  let result = macho_run([hello.display()])?
  if result.trim() != "hello" {
    fail f"hello-world executable printed {result.trim()}"
  }
  var report: Map[Any] = {}
  report = report.set("version", first)
  report = report.set("hello", result.trim())
  Ok(report)
}

## Verify a packaged archive on macOS.
export proc verify_macho_archive(
  archive_path: Path,
  target: targets_lib.Target,
  version: Str,
  build_root: Path? = null,
) -> Result[Map[Any], Error] {
  let temporary = fs.tempdir()?
  let destination = temporary.host_path()? / "tree"
  let root_path = extract_macho_archive(archive_path, destination)?
  verify_macho_prefix(root_path / "usr", target, version, build_root, temporary.host_path()?)
}

## Strip debug information from a Mach-O executable to a new file.
export proc strip_debug_macho(binary: Path, destination: Path, target: targets_lib.Target, tools: Path) -> Result[Unit, Error] {
  let left = match common.resolve_loose(binary) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let right = match common.resolve_loose(destination) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  if left == right {
    fail "stripping requires a separate destination"
  }
  match macho_run([(tools / "llvm-strip").display(), "--strip-debug", "-o", destination.display(), binary.display()]) {
    Ok(_) => {}
    Err(failure) => {
      destination.remove(missing_ok: true)?
      return Err(failure)
    }
  }
  match audit_macho(destination, target) {
    Ok(_) => Ok(())
    Err(failure) => {
      destination.remove(missing_ok: true)?
      Err(failure)
    }
  }
}
