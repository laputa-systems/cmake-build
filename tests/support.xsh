##! Shared native-test helpers for the cmake-build suite.

use benchmark_lib
use common
use targets_lib

## One captured command result.
export type RunResult = {code: Int, stdout: Str, stderr: Str}

## The repository root of the test run.
export proc repo_root() -> Result[Path, Error] {
  fs.cwd()?.resolve()
}

## A fresh scratch directory owned by a test.
export proc scratch(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  let nonce = hash.sha256(random.bytes(16)?).hex()[0..8]
  let path = directory / nonce
  path.mkdir(parents: true)?
  Ok(path)
}

## Run the build controller with its arguments.
export proc run_build(ctx: TestContext, command_args: List[Str], cwd: Path) -> Result[RunResult, Error] {
  let _ = ctx
  let root = repo_root()?
  let script = root / "bootstrap" / "buildlib-tasks"
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  var argv: List[Str] = ["sh", script.display(), (root / "build.xsh").display()]
  for arg in command_args {
    argv += [arg]
  }
  let plan = process.command_argv("sh", argv, cwd:, stdout: out_path, stderr: err_path)
  let status = process.run(plan)?
  let code = if status.exited() {
    status.exit_code()?
  } else if status.signaled() {
    128 + status.signal_number()?
  } else {
    127
  }
  Ok(RunResult(code:, stdout: out_path.read_text()?, stderr: err_path.read_text()?))
}

## Write a minimal sources lock document.
export proc write_lock(path: Path, entries: List[Map[Any]]) -> Result[Path, Error] {
  var document: Map[Any] = {}
  document = document.set("schema_version", 1)
  var list_any: List[Any] = []
  for entry in entries { list_any += [entry] }
  document = document.set("inputs", list_any)
  common.write_json_sorted(path, document)?
  Ok(path)
}

## Repeat text a fixed number of times.
export pure repeated(text: Str, count: Int) -> Str {
  var output = ""
  for _ in range(count) {
    output += text
  }
  output
}

## The lowercase SHA-256 of one file.
export proc file_sha256(path: Path) -> Result[Str, Error] {
  common.sha256_file(path)
}

## A compiler for building peak-measurement fixtures on this host.
export type MeasurementCompiler = {clang: Path, target: targets_lib.Target?, sysroot: Path?}

proc runs_here(compiler: Path) -> Bool {
  let command = [compiler.display(), "--version"]
  let started = try run.capture --text @command
  match started {
    Ok(ran) => ran.status.ok
    Err(_) => false
  }
}

## Choose the pinned toolchain when it is prepared and runs on this host, otherwise the host C compiler. The pinned
## clang needs musl's loader, so a glibc host that restored the prepared phase from a cache cannot start it.
export proc measurement_compiler() -> Result[MeasurementCompiler, Error] {
  let root = repo_root()?
  match targets_lib.native_target() {
    Ok(description) => {
      let prepared = root / ".work/build" / description.triple / "phases/prepare"
      let clang = prepared / "toolchain/bin/clang"
      let sysroot = prepared / "sysroot"
      if common.is_file(clang) and common.is_dir(sysroot) and runs_here(clang) {
        return Ok(MeasurementCompiler(clang:, target: description, sysroot:))
      }
    }
    Err(_) => {}
  }
  for name in ["clang", "cc"] {
    match common.which(name) {
      Ok(found) => {
        if let location = found {
          return Ok(MeasurementCompiler(clang: Path(location), target: null, sysroot: null))
        }
      }
      Err(_) => {}
    }
  }
  fail "no C compiler is available for the measurement tests"
}

## Locate the pinned XSH runtime binary in the buildlib cache.
export proc xsh_runtime() -> Result[Path, Error] {
  let repo = repo_root()?
  let native = targets_lib.native_target()?
  let lock = (repo / "bootstrap/buildlib-tasks.lock").read_text()?
  var digest = ""
  for line in lock.lines() {
    let fields = line.fields()
    if fields.len() == 5 and fields[0] == native.triple {
      digest = fields[3]
    }
  }
  if digest == "" {
    fail f"no XSH runtime is pinned for {native.triple}"
  }
  let runner_temp = env.get_or("RUNNER_TEMP", "")?
  let base = if runner_temp != "" {
    Path(runner_temp) / "buildlib-xsh"
  } else {
    let cache_root = env.get_or("XDG_CACHE_HOME", "")?
    let home = env.get_or("HOME", "")?
    let parent = if cache_root != "" { cache_root } else { f"{home}/.cache" }
    Path(parent) / "buildlib-xsh"
  }
  let runtime = base / digest
  if !common.is_executable(runtime) {
    fail f"XSH runtime is not available: {runtime}"
  }
  Ok(runtime)
}

## Compile one C fixture with the selected toolchain.
export proc compile_c_fixture(source: Path, destination: Path) -> Result[Path, Error] {
  let compiler = measurement_compiler()?
  benchmark_lib.compile_measure_peak(source, compiler.clang, destination, compiler.target, compiler.sysroot)
}

## Create a minimal repository layout that runs build.xsh from a scratch root.
export proc mini_repo(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let repo = repo_root()?
  let root = scratch(ctx, name)?
  let _ = fs.copy_file(repo / "build.xsh", root / "build.xsh", overwrite: true)?
  fs.symlink(repo / "scripts", root / "scripts")?
  fs.symlink(repo / "tests", root / "tests")?
  fs.symlink(repo / "licenses", root / "licenses")?
  (root / "docker").mkdir()?
  let _ = fs.copy_file(repo / "docker/builder.Dockerfile", root / "docker/builder.Dockerfile", overwrite: true)?
  (root / "docs").mkdir()?
  let _ = fs.copy_file(repo / "docs/qualification.md", root / "docs/qualification.md", overwrite: true)?
  for file in ["sources.lock.json", "bootstrap.lock.json", "release-budgets.json", "NOTICE"] {
    let _ = fs.copy_file(repo / file, root / file, overwrite: true)?
  }
  Ok(root)
}

## Run build.xsh from a repository root and capture its result.
export proc run_repo_build(root: Path, command_args: List[Str], cwd: Path? = null) -> Result[RunResult, Error] {
  let repo = repo_root()?
  let bootstrap = repo / "bootstrap/buildlib-tasks"
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  var argv = ["sh", bootstrap.display(), (root / "build.xsh").display()]
  for arg in command_args {
    argv += [arg]
  }
  let plan = process.command_argv("sh", argv, cwd: cwd ?? root, stdout: out_path, stderr: err_path)
  let status = process.run(plan)?
  let code = if status.exited() {
    status.exit_code()?
  } else if status.signaled() {
    128 + status.signal_number()?
  } else {
    127
  }
  Ok(RunResult(code:, stdout: out_path.read_text()?, stderr: err_path.read_text()?))
}
