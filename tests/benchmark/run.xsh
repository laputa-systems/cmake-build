##! Benchmark matrix runner inside the sealed Debian runtime.

use benchmark_lib
use common

let root = Path("/benchmark")
let repetitions = args[0].parse_int() ?? 0
let variants = ["product", "musl", "kitware"]
let affinity = process.affinity(0)?
let limited = affinity[0..min_int(4, affinity.len())]
process.set_affinity(0, limited)?
var cpus: List[Any] = []
for cpu_id in limited { cpus += [cpu_id] }
let helper = root / "measure-peak"
var records: List[Map[Any]] = []
var profiles: List[Map[Any]] = []
var base_env = common.current_environment()?
base_env = common.environment_set(base_env, "PATH", "/usr/bin:/bin")
base_env = common.environment_set(base_env, "HOME", root.display())
base_env = common.environment_set(base_env, "TMPDIR", root.display())
let workloads = [
  {name: "fmt", input_name: "fmt-source", subdirectory: "", options: ["-DFMT_TEST=OFF", "-DFMT_DOC=OFF"]},
  {name: "zstd", input_name: "zstd-source", subdirectory: "build/cmake", options: ["-DZSTD_BUILD_PROGRAMS=ON", "-DZSTD_BUILD_SHARED=OFF"]},
  {name: "libjpeg-turbo", input_name: "libjpeg-turbo-source", subdirectory: "", options: ["-DWITH_SIMD=OFF", "-DENABLE_SHARED=OFF"]},
  {name: "llvm-clang", input_name: "llvm-project-source", subdirectory: "llvm", options: ["-DLLVM_ENABLE_PROJECTS=clang", "-DPython3_EXECUTABLE=/opt/alpine/usr/python3"]},
]

proc min_int(left: Int, right: Int) -> Int {
  if left < right { left } else { right }
}

proc abort(message: Str) {
  eprint $message
  exit 1
}

proc invoke(
  command: List[Str],
  workload: Str,
  scenario: Str,
  variant: Str,
  iteration: Int,
  measured: Bool,
) -> Result[Str, Error] {
  let output = root / "output.txt"
  let before = unix.load_average()?.one
  let started = time.monotonic()?
  let startup = workload == "process"
  var returncode = 0
  var cpu_seconds = 0.0
  var max_rss_kib = 0
  if measured and !startup {
    let result = benchmark_lib.measure_process(command, root, base_env, output, helper: helper)?
    returncode = result.returncode
    cpu_seconds = result.cpu_seconds
    max_rss_kib = result.max_rss_kib
  } else {
    output.write("")?
    let plan = process.command_argv(command[0], command, cwd: root, env: base_env, env_clear: true,
      stdout: output, stderr: output, stdout_append: true, stderr_append: true, new_session: true)
    let timed = time.measure(plan)?
    let status = timed.status
    if status.exited() {
      returncode = status.exit_code()?
    } else if status.signaled() {
      returncode = 0 - status.signal_number()?
    } else {
      returncode = 127
    }
    cpu_seconds = (timed.user_ns + timed.system_ns).float() / 1000000000.0
    let _ = timed.duration_ms
  }
  let elapsed = time.monotonic()?
  let duration = (elapsed - started).float() / 1000000000.0
  let text = output.read_text()?
  if returncode != 0 {
    fail f"{variant} {workload} {scenario} failed ({returncode}):\n{text}"
  }
  if measured and startup {
    let measured_output = root / "rss-output.txt"
    let memory = benchmark_lib.measure_process(command, root, base_env, measured_output, helper: helper)?
    if memory.returncode != 0 or measured_output.read_text()? != text {
      fail f"{variant} {workload} {scenario}: RSS run differed from the timing run"
    }
    max_rss_kib = memory.max_rss_kib
  }
  if measured {
    let after = unix.load_average()?.one
    var record: Map[Any] = {}
    record = record.set("variant", variant)
    record = record.set("workload", workload)
    record = record.set("scenario", scenario)
    record = record.set("iteration", iteration)
    record = record.set("seconds", duration)
    record = record.set("max_rss_kib", max_rss_kib)
    record = record.set("exit_code", returncode)
    record = record.set("cpu_seconds", cpu_seconds)
    record = record.set("load_before", before)
    record = record.set("load_after", after)
    records += [record]
  }
  Ok(text)
}

proc verify_graph(build: Path, workload: Str, variant: Str, iteration: Int) -> Result[Unit, Error] {
  if !common.is_file(build / "build.ninja") or !common.is_file(build / "CMakeCache.txt") {
    fail f"{variant} {workload}: missing generated graph"
  }
  let targets = invoke(["/tools/ninja", "-C", build.display(), "-t", "targets"], workload, "graph-check", variant, iteration, false)?
  if !("all:" in targets) {
    fail f"{variant} {workload}: missing all target"
  }
  let _ = invoke(["/tools/ninja", "-C", build.display(), "-n"], workload, "graph-dry-run", variant, iteration, false)?
  Ok(())
}

let script = root / "script.cmake"
script.write(r"""math(EXPR result "6 * 7")
message(STATUS "script-result=${result}")
""")?
for variant in variants {
  let executable = f"/variants/{variant}/bin/cmake"
  let _ = invoke([executable, "--version"], "process", "warmup-version", variant, 0, false)?
  let _ = invoke([executable, "-P", script.display()], "process", "warmup-script", variant, 0, false)?
}
for iteration in range(repetitions) {
  let order = benchmark_lib.interleaved_orders(variants, repetitions)?
  let current = order[iteration]
  for variant in current {
    let executable = f"/variants/{variant}/bin/cmake"
    let version = invoke([executable, "--version"], "process", "version", variant, iteration, true)?
    if !version.starts_with("cmake version 4.4.5\n") {
      abort(f"{variant}: wrong CMake version")
    }
    let result = invoke([executable, "-P", script.display()], "process", "script", variant, iteration, true)?
    if !("script-result=42" in result) {
      abort(f"{variant}: script did not produce the expected result")
    }
  }
}
for workload in workloads {
  let input_root = Path("/inputs") / workload.input_name
  let entries = fs.children(input_root)? |> collect()
  if entries.len() != 1 or entries[0].kind != "dir" {
    abort(f"{workload.input_name}: invalid source layout")
  }
  for variant in variants {
    print f"{workload.name}: warmup, {variant}"
    let workspace = root / variant / workload.name
    workspace.mkdir(parents: true)?
    let _ = fs.copy_tree(entries[0].path, workspace / "source", follow_symlinks: false)?
    let source = if workload.subdirectory == "" { workspace / "source" } else { workspace / "source" / workload.subdirectory }
    let build = workspace / "build"
    var warmup = [f"/variants/{variant}/bin/cmake", "-S", source.display(), "-B", build.display(), "-G", "Ninja",
      "-DCMAKE_MAKE_PROGRAM=/tools/ninja", "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake", "-DCMAKE_BUILD_TYPE=Release"]
    warmup += workload.options
    let _ = invoke(warmup, workload.name, "warmup", variant, 0, false)?
    verify_graph(build, workload.name, variant, 0)?
  }
  let orders = benchmark_lib.interleaved_orders(variants, repetitions)?
  for iteration in range(repetitions) {
    for variant in orders[iteration] {
      print f"{workload.name}: repetition {iteration + 1}/{repetitions}, {variant}"
      let workspace = root / variant / workload.name
      let source = if workload.subdirectory == "" { workspace / "source" } else { workspace / "source" / workload.subdirectory }
      let build = workspace / "build"
      build.remove(missing_ok: true)?
      let cmakelists = source / "CMakeLists.txt"
      let original = cmakelists.read_bytes()?
      let executable = f"/variants/{variant}/bin/cmake"
      var command = [executable, "-S", source.display(), "-B", build.display(), "-G", "Ninja",
        "-DCMAKE_MAKE_PROGRAM=/tools/ninja", "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake", "-DCMAKE_BUILD_TYPE=Release"]
      command += workload.options
      let _ = invoke(command, workload.name, "initial", variant, iteration, true)?
      verify_graph(build, workload.name, variant, iteration)?
      let _ = invoke(command, workload.name, "unchanged", variant, iteration, true)?
      cmakelists.write(bytes.concat([original, bytes.from_text("\nset(CMAKE_VERBOSE_MAKEFILE ON CACHE BOOL \"\" FORCE)\n")]))?
      let _ = invoke(command, workload.name, "cmakelists-edit", variant, iteration, true)?
      let cache_text = (build / "CMakeCache.txt").read_text()?
      if !("CMAKE_VERBOSE_MAKEFILE:BOOL=ON" in cache_text) {
        abort(f"{variant} {workload.name}: CMakeLists edit had no effect")
      }
      cmakelists.write(original)?
      let _ = invoke(command, workload.name, "restore-cmakelists", variant, iteration, false)?
      var changed = command
      changed += ["-DCMAKE_EXPORT_COMPILE_COMMANDS=ON"]
      let _ = invoke(changed, workload.name, "option-change", variant, iteration, true)?
      if !common.is_file(build / "compile_commands.json") {
        abort(f"{variant} {workload.name}: option change produced no compile commands")
      }
      verify_graph(build, workload.name, variant, iteration)?
      cmakelists.write(original)?
    }
  }
  for variant in variants {
    let workspace = root / variant / workload.name
    let source = if workload.subdirectory == "" { workspace / "source" } else { workspace / "source" / workload.subdirectory }
    let build = workspace / "build"
    let profile = root / f"profile-{workload.name}-{variant}.txt"
    var command = ["/benchmark/trace/loader", "--library-path", "/benchmark/trace/lib", "/benchmark/trace/strace",
      "-f", "-c", "-e", "trace=%file,%process", "-o", profile.display(),
      f"/variants/{variant}/bin/cmake", "-S", source.display(), "-B", build.display(), "-G", "Ninja",
      "-DCMAKE_MAKE_PROGRAM=/tools/ninja", "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake",
      "-DCMAKE_BUILD_TYPE=Release"]
    command += workload.options
    command += ["-DCMAKE_EXPORT_COMPILE_COMMANDS=ON"]
    let _ = invoke(command, workload.name, "syscall-profile", variant, 0, false)?
    let summary = profile.read_text()?
    if !("total" in summary) {
      abort(f"{variant} {workload.name}: empty syscall profile")
    }
    var entry: Map[Any] = {}
    entry = entry.set("workload", workload.name)
    entry = entry.set("variant", variant)
    entry = entry.set("summary", summary)
    profiles += [entry]
    if workload.name != "llvm-clang" {
      let target_name = if workload.name == "fmt" { "fmt" } else if workload.name == "zstd" { "zstd" } else { "tjunittest-static" }
      let _ = invoke(["/tools/ninja", "-C", build.display(), "-j", f"{limited.len()}", target_name],
        workload.name, "graph-build", variant, 0, false)?
    }
  }
}
var report: Map[Any] = {}
report = report.set("cpus", cpus)
var raw_records: List[Any] = []
for record in records { raw_records += [record] }
var raw_profiles: List[Any] = []
for profile in profiles { raw_profiles += [profile] }
report = report.set("records", raw_records)
report = report.set("profiles", raw_profiles)
report = report.set("rss_scope", benchmark_lib.RSS_SCOPE)
common.write_json_sorted(root / "results.json", report)?
