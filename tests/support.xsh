##! Shared native-test helpers for the cmake-build suite.

use common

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

## The lowercase SHA-256 of one file.
export proc file_sha256(path: Path) -> Result[Str, Error] {
  common.sha256_file(path)
}
