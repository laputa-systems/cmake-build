##! Reproduction worktree lifecycle with host Git.

use common
use reproduce_lib
use support

const FAKE_BUILD = r"""use archive
let cwd = fs.cwd()?
let scenario = "__SCENARIO__"
if scenario == "failed" and cwd.name() == "build-2" {
  exit 7
}
let stage = cwd / ".work/tmp/package-stage"
let binaries = stage / "usr/bin"
binaries.mkdir(parents: true)?
let body = if scenario == "divergent" and cwd.name() == "build-1" {
  cwd.display()
} else {
  "fixture cmake"
}
(binaries / "cmake").write(body)?
let archive_path = cwd / ".work/artifacts/aarch64-unknown-linux-musl/cmake-4.4.5-aarch64-unknown-linux-musl.tar.xz"
archive_path.parent().mkdir(parents: true)?
let _ = archive.create(archive_path, stage, [Path("usr")], .Tar, compression: .Xz)?
print f"package: {archive_path}"
exit 0
"""

proc init_fixture_repo(root: Path, scenario: Str) -> Result[Str, Error] {
  let init = common.run_capture(["git", "init", "-q"], cwd: root)?
  assert init.code == 0, init.stderr
  (root / "build.xsh").write(FAKE_BUILD.replace("__SCENARIO__", with: scenario))?
  let add = common.run_capture(["git", "add", "-A"], cwd: root)?
  assert add.code == 0, add.stderr
  let commit = common.run_capture([
    "git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
    "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
    "commit", "--allow-empty", "-qm", "fixture",
  ], cwd: root)?
  assert commit.code == 0, commit.stderr
  let head = common.run_capture(["git", "rev-parse", "HEAD"], cwd: root)?
  assert head.code == 0, head.stderr
  let work = root / ".work"
  let cache = work / "cache"
  cache.mkdir(parents: true)?
  (cache / "fixture").write("cached input")?
  (cache / "alias").symlink(to: Path("fixture"))?
  let phases = work / "rust/aarch64-unknown-linux-musl/phases"
  for name in ["tools", "vendor"] {
    (phases / name).mkdir(parents: true)?
    (phases / name / "marker").write(name)?
    (phases / name / "alias").symlink(to: Path("marker"))?
  }
  Ok(head.stdout.trim())
}

proc worktree_lines(root: Path) -> Result[List[Str], Error] {
  let listing = common.run_capture(["git", "worktree", "list", "--porcelain"], cwd: root)?
  var result: List[Str] = []
  for line in listing.stdout.lines() {
    if line.starts_with("worktree ") {
      result += [line.byte_slice(9)]
    }
  }
  Ok(result)
}

test reproduction_clean_builds_are_identical_and_clean_up { |ctx|
  let scratch = support.scratch(ctx, "repro-identical")?
  let root = scratch / "repo"
  root.mkdir()?
  let commit = init_fixture_repo(root, "identical")?
  let runtime = support.xsh_runtime()?
  let differences = reproduce_lib.reproduce_run(root, "aarch64-unknown-linux-musl", "4.4.5", commit, runtime)?
  assert differences.len() == 0, json.encode(differences)?
  let worktrees = root / ".work/wt"
  let leftovers = fs.children(worktrees)? |> collect()
  assert leftovers.len() == 0, "worktree scratch remains"
  let registrations = worktree_lines(root)?
  assert registrations.len() == 1, json.encode(registrations)?
  let resolved = root.resolve()?
  assert registrations[0] == resolved.display(), registrations[0]
}

test reproduction_shows_the_output_of_both_builds { |ctx|
  let scratch = support.scratch(ctx, "repro-output")?
  let root = scratch / "repo"
  root.mkdir()?
  let commit = init_fixture_repo(root, "identical")?
  let runtime = support.xsh_runtime()?
  let driver = scratch / "driver.xsh"
  driver.write("use reproduce_lib\nlet _ = reproduce_lib.reproduce_run(Path(args[0]), \"aarch64-unknown-linux-musl\", \"4.4.5\", args[1], Path(args[2]))?\n")?
  let result = common.run_capture([runtime.display(), driver.display(), root.display(), commit, runtime.display()])?
  assert result.code == 0, result.stderr
  var packages = 0
  for line in result.stdout.lines() {
    if line.starts_with("package: ") { packages += 1 }
  }
  assert packages == 2, result.stdout
}

test reproduction_reports_archive_and_checkout_path_differences { |ctx|
  let scratch = support.scratch(ctx, "repro-divergent")?
  let root = scratch / "repo"
  root.mkdir()?
  let commit = init_fixture_repo(root, "divergent")?
  let runtime = support.xsh_runtime()?
  let differences = reproduce_lib.reproduce_run(root, "aarch64-unknown-linux-musl", "4.4.5", commit, runtime)?
  assert "usr/bin/cmake: content differs" in differences, json.encode(differences)?
  assert "archive bytes differ" in differences, json.encode(differences)?
  assert "build 1: executable contains its checkout path" in differences, json.encode(differences)?
  let leftovers = fs.children(root / ".work/wt")? |> collect()
  assert leftovers.len() == 0, "worktree scratch remains"
}

test reproduction_failed_build_removes_both_worktrees { |ctx|
  let scratch = support.scratch(ctx, "repro-failed")?
  let root = scratch / "repo"
  root.mkdir()?
  let commit = init_fixture_repo(root, "failed")?
  let runtime = support.xsh_runtime()?
  match reproduce_lib.reproduce_run(root, "aarch64-unknown-linux-musl", "4.4.5", commit, runtime) {
    Ok(_) => test.fail("failed clean build accepted"),
    Err(failure) => assert "clean build 2 failed (7)" in failure.message, failure.message
  }
  let leftovers = fs.children(root / ".work/wt")? |> collect()
  assert leftovers.len() == 0, "worktree scratch remains"
  let registrations = worktree_lines(root)?
  assert registrations.len() == 1, json.encode(registrations)?
}

test reproduction_cleanup_failure_still_retires_the_other_worktree { |ctx|
  let scratch = support.scratch(ctx, "repro-cleanup")?
  let root = scratch / "repo"
  root.mkdir()?
  let commit = init_fixture_repo(root, "identical")?
  let runtime = support.xsh_runtime()?
  let git_path = common.which("git")? ?? "git"
  let bin = scratch / "bin"
  bin.mkdir()?
  let wrapper = bin / "git"
  let wrapper_text = r"""#!/bin/sh
if [ "$1" = "worktree" ] && [ "$2" = "remove" ] && [ "${3-}" = "--force" ]; then
  case "${4-}" in
    */build-2) exit 7 ;;
  esac
fi
exec __REAL_GIT__ "$@"
""".replace("__REAL_GIT__", with: git_path)
  wrapper.write(wrapper_text)?
  wrapper.chmod(0o755)?
  let path_env = common.environment_text(common.current_environment()?, "PATH")
  let outcome = env ({PATH: f"{bin.display()}:{path_env}"}) {
    reproduce_lib.reproduce_run(root, "aarch64-unknown-linux-musl", "4.4.5", commit, runtime)
  }
  match outcome {
    Ok(value) => match value {
      Ok(_) => test.fail("failed cleanup accepted"),
      Err(failure) => assert "could not remove reproduction worktree" in failure.message and "build-2" in failure.message, failure.message
    },
    Err(failure) => assert "could not remove reproduction worktree" in failure.message and "build-2" in failure.message, failure.message
  }
  let leftovers = fs.children(root / ".work/wt")? |> collect()
  assert leftovers.len() == 0, "worktree scratch remains"
}

test reproduction_unknown_revision_preserves_existing_registrations { |ctx|
  let scratch = support.scratch(ctx, "repro-unknown")?
  let root = scratch / "repo"
  root.mkdir()?
  let init = common.run_capture(["git", "init", "-q"], cwd: root)?
  assert init.code == 0, init.stderr
  match reproduce_lib.reproduce_run(root, "aarch64-unknown-linux-musl", "4.4.5", support.repeated("f", 40), support.xsh_runtime()?) {
    Ok(_) => test.fail("unknown revision accepted"),
    Err(failure) => assert "cannot create clean build worktree" in failure.message and "build-1" in failure.message, failure.message
  }
  let worktrees = root / ".work/wt"
  if worktrees.exists() ?? false {
    let leftovers = fs.children(worktrees)? |> collect()
    assert leftovers.len() == 0, "worktree scratch remains"
  }
  let registrations = worktree_lines(root)?
  let resolved = root.resolve()?
  assert common.json_same(registrations, [resolved.display()]), json.encode(registrations)?
}
