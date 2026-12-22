##! Qualification suites over staged and extracted distributions.

use common
use diff
use hashing
use inputs_lib
use locks
use phases_lib
use regex
use sandbox_lib
use targets_lib
use toolchain_lib

proc rstrip_ws(value: Str) -> Str {
  var text = value
  while text != "" {
    let last = text[text.count_chars() - 1..text.count_chars()]
    if last == " " or last == "\t" or last == "\n" or last == "\r" {
      text = text[0..text.count_chars() - 1]
    } else {
      break
    }
  }
  text
}

## Replace one qualification report section in place.
export proc write_section(root: Path, marker: Str, content: Str) -> Result[Unit, Error] {
  let report = root / "docs/qualification.md"
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let original = match report.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"cannot read {report}: {failure.message}" }
  }
  var before = original
  var suffix = ""
  let marker_at = original.find(marker)
  if marker_at != null {
    let start = marker_at ?? 0
    before = original.byte_slice(0, start)
    let after = original.byte_slice(start + marker.byte_len())
    let separator_at = after.find("\n## ")
    if separator_at != null {
      let offset = separator_at ?? 0
      suffix = "\n## " + after.byte_slice(offset + 4)
    }
  }
  let updated = rstrip_ws(before) + "\n\n" + marker + "\n\n" + rstrip_ws(content) + "\n" + suffix
  let nonce = hash.sha256(random.bytes(16)?).hex()[0..12]
  let temporary = scratch / f"qualification-report-{nonce}"
  defer temporary.remove(missing_ok: true)
  temporary.write(updated)?
  temporary.rename(to: report, overwrite: true)?
  Ok(())
}

proc copy_phase(source: Path, destination: Path) -> Result[Unit, Error] {
  let _ = fs.copy_tree(source, destination, follow_symlinks: false)?
  (destination / "phase.json").remove(missing_ok: true)?
  (destination / "state.json").remove(missing_ok: true)?
  Ok(())
}

proc mount(host: Path, container: Str) -> sandbox_lib.Mount {
  sandbox_lib.Mount(host:, container:)
}

proc env_var(name: Str, value: Str) -> sandbox_lib.EnvVar {
  sandbox_lib.EnvVar(name:, value:)
}

## Run the basic acceptance suite against a relocated distribution.
export proc basic_qualify(root: Path, phase: Path, image: Str, target: targets_lib.Target) -> Result[Unit, Error] {
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let phases = root / ".work/build" / target.triple / "phases"
  let qualification = common.mkdtemp("qualification-", scratch)?
  defer qualification.remove(missing_ok: true)
  copy_phase(phase, qualification / "relocated cmake")?
  let mounts = [
    mount(qualification, "/qualification"),
    mount(qualification / "relocated cmake", "/qualification/relocated cmake"),
    mount(root / "tests/acceptance/basic", "/suite"),
    mount(phases / "prepare", f"/src/.work/build/{target.triple}/phases/prepare"),
    mount(phases / "bootstrap/toolchain.cmake", "/tools/toolchain.cmake"),
    mount(phases / "bootstrap/ninja-build/ninja", "/tools/ninja"),
  ]
  let read_only = [
    "/qualification/relocated cmake", "/suite",
    f"/src/.work/build/{target.triple}/phases/prepare", "/tools/toolchain.cmake", "/tools/ninja",
  ]
  let env_list = [env_var("TMPDIR", "/qualification")]
  let result = sandbox_lib.run_sealed(
    image, ["/opt/xsh/xsh", "/suite/run.xsh"], target, mounts, env_list,
    workdir: "/qualification", timeout_sec: 1800, read_only:,
  )?
  io.write_stdout(result.stdout)?
  if result.returncode != 0 {
    fail f"basic qualification failed ({result.returncode}):\n{result.stderr}"
  }
  Ok(())
}

## Run the network qualification suite in local and internet modes.
export proc network_qualify(root: Path, phase: Path, image: Str, target: targets_lib.Target) -> Result[Unit, Error] {
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  var cmake_source: locks.Input? = null
  for item in sources {
    if item.name == "cmake-source" and (item.target == "all" or item.target == target.triple) {
      cmake_source = item
    }
  }
  let source_item = if let found = cmake_source {
    found
  } else {
    fail "network qualification inputs are missing from the lock"
  }
  let temporary = common.mkdtemp("network-qualification-", scratch)?
  defer temporary.remove(missing_ok: true)
  let qualification = temporary / "qualification"
  qualification.mkdir()?
  copy_phase(phase, qualification / "relocated cmake")?
  let suite = root / "tests/acceptance/network"
  let mounts = [
    mount(qualification, "/qualification"),
    mount(qualification / "relocated cmake", "/qualification/relocated cmake"),
    mount(suite, "/suite"),
  ]
  let env_list = [env_var("TMPDIR", "/qualification")]
  let read_only = ["/qualification/relocated cmake", "/suite"]
  let local = sandbox_lib.run_sealed(
    image, ["/opt/xsh/xsh", "/suite/run.xsh"], target, mounts, env_list,
    workdir: "/qualification", timeout_sec: 1800, read_only:,
  )?
  io.write_stdout(local.stdout)?
  if local.returncode != 0 or !("local HTTPS qualification: 11 cases passed" in local.stdout) {
    fail f"local network qualification failed ({local.returncode}):\n{local.stderr}"
  }
  let internet_mounts = [
    mount(qualification, "/qualification"),
    mount(qualification / "relocated cmake", "/qualification/relocated cmake"),
    mount(suite / "internet", "/suite"),
  ]
  let internet = sandbox_lib.run_networked(
    image, ["/opt/xsh/xsh", "/suite/run.xsh", source_item.urls[0], source_item.sha256],
    target, internet_mounts, env_list, workdir: "/qualification", timeout_sec: 1200, read_only:,
  )?
  io.write_stdout(internet.stdout)?
  if internet.returncode != 0 {
    fail f"internet network qualification failed ({internet.returncode}):\n{internet.stderr}"
  }
  if "skipped: no network" in internet.stdout {
    fail "internet network qualification skipped: no network"
  }
  if !("internet FetchContent: locked CMake source downloaded and verified" in internet.stdout) {
    fail "internet network qualification produced no result"
  }
  Ok(())
}

proc extract_project_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let fields = match context {
    value is Map[Any] => value
    else => { fail "invalid project extraction context" }
  }
  let source_text = fields.get("source")?.require(Str)?
  let _ = inputs_lib.safe_extract(Path(source_text), directory / "source")?
  Ok(())
}

## Run the real-project qualification suite.
export proc projects_qualify(root: Path, phase: Path, image: Str, target: targets_lib.Target) -> Result[Unit, Error] {
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let phase_root = root / ".work/build" / target.triple / "phases"
  let cache = inputs_lib.Cache(root: root / ".work/cache", offline: true)
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  let names = ["fmt-source", "zstd-source", "libjpeg-turbo-source", "llvm-project-source"]
  let phases = phases_lib.PhaseCache(root: phase_root)
  let implementation = common.digest_file(root / "scripts/qualify_lib.xsh")?.sha256
  var input_mounts: List[sandbox_lib.Mount] = []
  var input_destinations: List[Str] = []
  for name in names {
    var found: locks.Input? = null
    for item in sources {
      if item.name == name and (item.target == "all" or item.target == target.triple) {
        found = item
      }
    }
    let item = if let value = found {
      value
    } else {
      fail f"project source {name} is missing from the lock"
    }
    let archive = inputs_lib.cache_require(cache, item)?
    var phase_inputs: Map[Str] = {}
    phase_inputs = phase_inputs.set("source", item.sha256)
    phase_inputs = phase_inputs.set("implementation", implementation)
    var context: Map[Any] = {}
    context = context.set("source", archive.display())
    let result = phases_lib.phase_run(phases, f"project-{name}", phase_inputs, context, extract_project_action)?
    let destination = f"/inputs/{name}"
    input_mounts += [mount(result.directory / "source", destination)]
    input_destinations += [destination]
  }
  let temporary = common.mkdtemp("project-qualification-", scratch)?
  defer temporary.remove(missing_ok: true)
  let qualification = temporary
  let prefix = qualification / "relocated cmake"
  copy_phase(phase, prefix)?
  var mounts: List[sandbox_lib.Mount] = [
    mount(qualification, "/qualification"),
    mount(prefix, "/qualification/relocated cmake"),
    mount(root / "tests/projects", "/suite"),
  ]
  mounts += input_mounts
  mounts += [
    mount(phase_root / "prepare", f"/src/.work/build/{target.triple}/phases/prepare"),
    mount(phase_root / "bootstrap/toolchain.cmake", "/tools/toolchain.cmake"),
    mount(phase_root / "bootstrap/ninja-build/ninja", "/tools/ninja"),
  ]
  var read_only = [
    "/qualification/relocated cmake", "/suite",
    f"/src/.work/build/{target.triple}/phases/prepare", "/tools/toolchain.cmake", "/tools/ninja",
  ]
  read_only += input_destinations
  let env_list = [env_var("TMPDIR", "/qualification")]
  let result = sandbox_lib.run_sealed(
    image, ["/opt/xsh/xsh", "/suite/run.xsh"], target, mounts, env_list,
    workdir: "/qualification", timeout_sec: 7200, read_only:,
  )?
  io.write_stdout(result.stdout)?
  if result.returncode != 0 {
    fail f"real project qualification failed ({result.returncode}):\n{result.stderr}"
  }
  for marker in ["fmt: built and passed ", "zstd: built and passed ",
                 "libjpeg-turbo: built and passed ", "LLVM with Clang: configured and generated"] {
    if !(marker in result.stdout) {
      fail f"real project qualification missing result: {marker}"
    }
  }
  Ok(())
}

proc xml_unescape(text: Str) -> Str {
  text.replace("&lt;", with: "<").replace("&gt;", with: ">")
    .replace("&quot;", with: "\"").replace("&apos;", with: "'").replace("&amp;", with: "&")
}

## Parse an upstream JUnit report into a test-name status map.
export proc parse_junit(text: Str) -> Result[Map[Any], Error] {
  let tag_pattern = match regex.compile("<testcase\\b[^>]*>") {
    Ok(value) => value
    Err(_) => { fail "upstream report has invalid test cases" }
  }
  let name_pattern = match regex.compile("[ \t]name=\"([^\"]*)\"") {
    Ok(value) => value
    Err(_) => { fail "upstream report has invalid test cases" }
  }
  let status_pattern = match regex.compile("[ \t]status=\"([^\"]*)\"") {
    Ok(value) => value
    Err(_) => { fail "upstream report has invalid test cases" }
  }
  var names: Map[Any] = {}
  for found in tag_pattern.find(text) {
    let tag = found.text
    let name_captures = name_pattern.captures(tag)
    let status_captures = status_pattern.captures(tag)
    if name_captures.len() < 2 or status_captures.len() < 2 {
      fail "upstream report has invalid test cases"
    }
    let name = xml_unescape(name_captures[1])
    let status = status_captures[1]
    if name == "" {
      fail "upstream report has invalid test cases"
    }
    if name in names or !(status in ["run", "fail"]) {
      fail "upstream report is empty, duplicated, or contains skipped tests"
    }
    names = names.set(name, status)
  }
  if names.len() == 0 {
    fail "upstream report is empty, duplicated, or contains skipped tests"
  }
  Ok(names)
}

## Reject candidate workflow failures not reproduced by the baseline.
export proc check_baseline_failures(failures: List[Str], baseline: Map[Any]) -> Result[Unit, Error] {
  var baseline_failures: List[Str] = []
  var baseline_names: List[Str] = []
  for entry in baseline {
    baseline_names += [entry.key]
    if entry.value == "fail" {
      baseline_failures += [entry.key]
    }
  }
  let names_sorted = baseline_names |> sort |> collect()
  let failures_sorted = failures |> sort |> collect()
  let baseline_sorted = baseline_failures |> sort |> collect()
  if json.encode(names_sorted) != json.encode(failures_sorted)
    or json.encode(baseline_sorted) != json.encode(failures_sorted) {
    var candidate_only: List[Str] = []
    for name in failures_sorted {
      if !(name in baseline_sorted) {
        candidate_only += [name]
      }
    }
    let listed_failures = candidate_only.join(separator: ", ")
    fail f"candidate-only upstream failures: {listed_failures}"
  }
  Ok(())
}

proc escape_regex(value: Str) -> Str {
  let specials = ".[]()*+?{}|^$\\"
  var result = ""
  for index in range(value.count_chars()) {
    let character = value[index..index + 1]
    if character in specials {
      result += "\\" + character
    } else {
      result += character
    }
  }
  result
}

type UpstreamContext = {
  root: Path, directory: Path, phase: Path, image: Str, target: targets_lib.Target,
  phases: Path, executable_digest: Str, env_list: List[sandbox_lib.EnvVar],
}

proc upstream_phase(context: UpstreamContext, name: Str, selection: Path) -> Result[Map[Any], Error] {
  let copied = context.directory / f"{name}-phase"
  let _ = fs.copy_tree(context.phases / name, copied, follow_symlinks: false)?
  if name == "cmake" {
    let _ = fs.copy_file(context.phase / "bin/cmake", copied / "build/bin/cmake", overwrite: true)?
    if common.digest_file(copied / "build/bin/cmake")?.sha256 != context.executable_digest {
      fail "upstream test executable differs from the candidate"
    }
  }
  let results = context.directory / f"{name}-results"
  results.mkdir()?
  (results / "tmp").mkdir()?
  let base_destination = f"/src/.work/build/{context.target.triple}/phases/{name}"
  var mounts: List[sandbox_lib.Mount] = [
    mount(results, "/qualification"),
    mount(copied, base_destination),
    mount(context.phases / "prepare", f"/src/.work/build/{context.target.triple}/phases/prepare"),
    mount(context.phases / "bootstrap", f"/src/.work/build/{context.target.triple}/phases/bootstrap"),
    mount(context.root / ".work/rust" / context.target.triple / "phases/staticlib",
          f"/src/.work/rust/{context.target.triple}/phases/staticlib"),
    mount(context.root / "tests/projects", "/suite"),
    mount(selection, "/selection/upstream-subset.txt"),
  ]
  if name == "cmake" {
    mounts += [mount(context.phase / "bin/cmake", f"{base_destination}/build/bin/cmake")]
  }
  var read_only: List[Str] = []
  for item in mounts {
    if item.container != "/qualification" and item.container != base_destination {
      read_only += [item.container]
    }
  }
  let result = sandbox_lib.run_sealed(
    context.image, ["/opt/xsh/xsh", "/suite/upstream.xsh"], context.target, mounts,
    context.env_list + [env_var("UPSTREAM_PHASE", name)], workdir: "/qualification", timeout_sec: 1260, read_only:,
  )?
  io.write_stdout(result.stdout)?
  let report = results / "upstream.xml"
  let summary_pattern = match regex.compile("^upstream subset: ([0-9]+) tests executed$") {
    Ok(value) => value
    Err(_) => { fail "cannot parse upstream report: invalid summary pattern" }
  }
  var reported_count: Int? = null
  for line in result.stdout.split(separator: "\n") {
    let captures = summary_pattern.captures(line)
    if captures.len() >= 2 {
      reported_count = captures[1].parse_int() ?? 0
    }
  }
  if reported_count == null or !common.is_file(report) {
    fail f"{name} upstream subset produced no report:\n{result.stderr}"
  }
  let report_text = match report.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"cannot parse upstream report: {failure.message}" }
  }
  let cases = parse_junit(report_text)?
  if (reported_count ?? 0) != cases.len() {
    fail f"{name} upstream summary reports {reported_count ?? 0} tests but JUnit contains {cases.len()}"
  }
  var failed = 0
  for entry in cases {
    if entry.value == "fail" {
      failed += 1
    }
  }
  let expected_code = if failed > 0 { 1 } else { 0 }
  if result.returncode != expected_code {
    fail f"{name} upstream result disagrees with its report:\n{result.stderr}"
  }
  Ok(cases)
}

## Run the upstream CMake test subset and compare baseline failures.
export proc upstream_qualify(root: Path, phase: Path, image: Str, target: targets_lib.Target) -> Result[Unit, Error] {
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let phases = root / ".work/build" / target.triple / "phases"
  let executable_digest = common.digest_file(phase / "bin/cmake")?.sha256
  let directory = common.mkdtemp("upstream-qualification-", scratch)?
  defer directory.remove(missing_ok: true)
  let base = Path(f"/src/.work/build/{target.triple}/phases/prepare")
  let tool_env = toolchain_lib.environment(base / "toolchain", target)
  var env_list: List[sandbox_lib.EnvVar] = []
  for entry in tool_env {
    env_list += [env_var(entry.key, entry.value)]
  }
  env_list += [
    env_var("CFLAGS", common.shell_join(toolchain_lib.flags(target, base / "sysroot"))),
    env_var("CXXFLAGS", common.shell_join(toolchain_lib.cxx_flags(target, base / "sysroot"))),
    env_var("PATH", f"{base}/toolchain/bin:/src/.work/build/{target.triple}/phases/bootstrap/ninja-build:/usr/bin:/bin"),
    env_var("CMAKE_BUILD_PARALLEL_LEVEL", "8"),
    env_var("TMPDIR", "/qualification/tmp"),
  ]
  let context = UpstreamContext(
    root:, directory:, phase:, image:, target:, phases:, executable_digest:, env_list:,
  )
  let candidate = upstream_phase(context, "cmake", root / "tests/upstream-subset.txt")?
  var failures: List[Str] = []
  for entry in candidate {
    if entry.value == "fail" {
      failures += [entry.key]
    }
  }
  if failures.len() > 0 {
    let selection = directory / "reference-selection.txt"
    var text = ""
    for name in failures |> sort |> collect() {
      text += "^" + escape_regex(name) + "$\n"
    }
    selection.write(text)?
    let baseline = upstream_phase(context, "reference", selection)?
    check_baseline_failures(failures, baseline)?
  }
  let marker = f"## Latest upstream subset: {target.triple}"
  var summary: List[Str] = [
    f"Executable SHA-256: `{executable_digest}`.",
    f"Executed {candidate.len()} tests. {candidate.len() - failures.len()} passed.",
  ]
  if failures.len() > 0 {
    summary += ["The following failures also occurred in the unmodified static-PIE baseline:"]
    for name in failures |> sort |> collect() {
      summary += [f"- `{name}`"]
    }
  } else {
    summary += ["No failures were observed."]
  }
  write_section(root, marker, summary.join(separator: "\n\n"))?
  io.write_stdout(f"upstream: {candidate.len()} tests, {failures.len()} shared baseline failures\n\n")?
  Ok(())
}

## Compare candidate outputs with the official Kitware reference.
export proc parity_qualify(root: Path, phase: Path, image: Str, target: targets_lib.Target) -> Result[Unit, Error] {
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  let reference_name = f"cmake-reference-{target.machine}"
  var reference_item: locks.Input? = null
  for item in sources {
    if item.name == reference_name {
      reference_item = item
    }
  }
  let reference = if let found = reference_item {
    found
  } else {
    fail "reference CMake is missing from the source lock"
  }
  let phases = root / ".work/build" / target.triple / "phases"
  let directory = common.mkdtemp("parity-qualification-", scratch)?
  defer directory.remove(missing_ok: true)
  let candidate = directory / "candidate"
  let baseline = directory / "reference"
  candidate.mkdir()?
  baseline.mkdir()?
  copy_phase(phase, candidate / "relocated cmake")?
  let cache = inputs_lib.Cache(root: root / ".work/cache", offline: true)
  let extracted = inputs_lib.safe_extract(inputs_lib.cache_require(cache, reference)?, directory / "reference-source")?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "reference CMake archive has an invalid layout"
  }
  let runtime = directory / "runtime"
  sandbox_lib.copy_reference_runtime(image, target, runtime)?
  let common_mounts = [
    mount(phases / "prepare", f"/src/.work/build/{target.triple}/phases/prepare"),
    mount(phases / "bootstrap/toolchain.cmake", "/tools/toolchain.cmake"),
    mount(phases / "bootstrap/ninja-build/ninja", "/tools/ninja"),
  ]
  let loader_parts = target.musl_loader.split(separator: "/")
  let loader_basename = loader_parts[loader_parts.len() - 1]
  let runtime_mounts = [
    mount(runtime, "/opt/alpine"),
    mount(runtime / "lib" / loader_basename, target.musl_loader),
    mount(runtime / "etc" / f"ld-musl-{target.machine}.path", f"/etc/ld-musl-{target.machine}.path"),
    mount(runtime / "usr/make", "/usr/bin/make"),
  ]
  for suite in ["graph", "archive"] {
    let fixture = root / "tests/acceptance" / suite
    for entry in [
      {label: "candidate", image_name: image, location: candidate, prefix: candidate / "relocated cmake", extra: []},
      {label: "reference", image_name: lock.reference_image, location: baseline, prefix: entries[0].path, extra: runtime_mounts},
    ] {
      var mounts: List[sandbox_lib.Mount] = [mount(entry.location, "/qualification"), mount(fixture, "/suite")]
      mounts += common_mounts
      mounts += entry.extra
      mounts += [mount(entry.prefix, "/qualification/relocated cmake")]
      var read_only: List[Str] = []
      for item in mounts {
        if item.container != "/qualification" {
          read_only += [item.container]
        }
      }
      let env_list = [env_var("TMPDIR", "/qualification")]
      let result = sandbox_lib.run_sealed(
        entry.image_name, ["/opt/xsh/xsh", "/suite/run.xsh"], target, mounts, env_list,
        workdir: "/qualification", timeout_sec: 3600, read_only:,
      )?
      io.write_stdout(f"{entry.label} {suite}: {result.stdout}")?
      if result.returncode != 0 or !("qualification:" in result.stdout) {
        fail f"{entry.label} {suite} qualification failed ({result.returncode}):\n{result.stderr}"
      }
    }
  }
  let files = ["ninja build/build.ninja", "ninja-file-api.json", "make-file-api.json", "system-information-subset.txt"]
  var sections: List[Str] = []
  var difference_count = 0
  for name in files {
    let before = baseline / "graph suite" / name
    let after = candidate / "graph suite" / name
    let compared = match diff.unified(before, after) {
      Ok(value) => value,
      Err(failure) => { fail f"cannot compare {name}: {failure.message}" }
    }
    if compared.hunks > 0 {
      difference_count += 1
      let hunks = compared.text.split(separator: "\n", maxsplit: 2)[2]
      let text = f"--- reference/{name}\n+++ candidate/{name}\n{hunks}"
      sections += [f"### {name}", "", "```diff", rstrip_ws(text), "```", ""]
    }
  }
  if difference_count == 0 {
    sections += ["No differences were observed in the compared outputs.", ""]
  }
  let marker = f"## Latest automated parity differences: {target.triple}"
  write_section(root, marker, sections.join(separator: "\n"))?
  let report = root / "docs/qualification.md"
  io.write_stdout(f"parity: compared {files.len()} outputs; {difference_count} differ and are recorded in {report}\n\n")?
  Ok(())
}
