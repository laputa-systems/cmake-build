##! CLI usage, doctor, fetch cache checks, exposures and release admission.

use common
use inputs_lib
use locks
use support
use targets_lib

proc git_init_repo(root: Path) -> Result[Str, Error] {
  let init = common.run_capture(["git", "init", "-q"], cwd: root)?
  assert init.code == 0, init.stderr
  let add = common.run_capture(["git", "add", "-A"], cwd: root)?
  assert add.code == 0, add.stderr
  let commit = common.run_capture([
    "git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
    "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
    "commit", "-qm", "fixture",
  ], cwd: root)?
  assert commit.code == 0, commit.stderr
  let head = common.run_capture(["git", "rev-parse", "HEAD"], cwd: root)?
  assert head.code == 0, head.stderr
  Ok(head.stdout.trim())
}

proc minimal_bootstrap(root: Path) -> Result[Unit, Error] {
  let document = common.read_json(root / "bootstrap.lock.json")?.require(Map[Any])?
  var targets_map: Map[Any] = {}
  let updated = document.set("targets", targets_map)
  common.write_json_sorted(root / "bootstrap.lock.json", updated)?
  Ok(())
}

proc write_sources(root: Path, entries: List[Map[Any]]) -> Result[Unit, Error] {
  var items: List[Any] = []
  for entry in entries {
    items += [entry]
  }
  var document: Map[Any] = {}
  document = document.set("schema_version", 1)
  document = document.set("inputs", items)
  common.write_json_sorted(root / "sources.lock.json", document)?
  Ok(())
}

proc cached_blob(root: Path, sha: Str) -> Path {
  root / ".work/cache/objects" / f"{sha}.blob"
}

test cli_usage_and_help_contract { |ctx|
  let repo = support.repo_root()?
  let help = support.run_build(ctx, ["--help"], repo)?
  assert help.code == 0, help.stderr
  for command in ["doctor", "fetch", "prepare", "configure", "build", "test", "package", "qualify", "reproduce", "benchmark"] {
    assert command in help.stdout, command
  }
  let missing = support.run_build(ctx, [], repo)?
  assert missing.code == 2, missing.stderr
  assert "the following arguments are required: command" in missing.stderr, missing.stderr
  let unknown = support.run_build(ctx, ["unknown"], repo)?
  assert unknown.code == 2, unknown.stderr
  assert "invalid choice: unknown" in unknown.stderr, unknown.stderr
  let suite = support.run_build(ctx, ["test", "--target", "x86_64-unknown-linux-musl"], repo)?
  assert suite.code == 2, suite.stderr
  assert "the following arguments are required: --suite" in suite.stderr, suite.stderr
  let option = support.run_build(ctx, ["doctor", "--bogus"], repo)?
  assert option.code == 2, option.stderr
  assert "unrecognized arguments: --bogus" in option.stderr, option.stderr
  let target = support.run_build(ctx, ["doctor", "--target", "unknown"], repo)?
  assert target.code == 2, target.stderr
  assert "target not implemented: unknown" in target.stderr, target.stderr
  for pair in [
    ["prepare", "prepare"],
    ["configure", "configure"],
    ["build", "build"],
    ["test", "test staging"],
    ["package", "packaging"],
  ] {
    let command = pair[0]
    let prefix = pair[1]
    var arguments = [command, "--target", "x86_64-unknown-linux-musl", "--in-container"]
    if command == "test" {
      arguments += ["--suite", "basic"]
    }
    let result = support.run_build(ctx, arguments, repo)?
    assert result.code == 2, f"{command}: {result.stderr}"
    let expected = f"{prefix} requires a sealed container with only loopback networking"
    assert expected in result.stderr, f"{command}: {result.stderr}"
  }
}

test doctor_reports_locks_cache_and_toolchain_errors { |ctx|
  let repo = support.repo_root()?
  let result = support.run_build(ctx, ["doctor", "--target", "x86_64-unknown-linux-musl"], repo)?
  assert result.code == 0 or result.code == 1, result.stderr
  let report = json.decode(result.stdout)?.require(Map[Any])?
  assert report.get("target")?.require(Str)? == "x86_64-unknown-linux-musl", "target"
  assert report.get("host")?.require(Str)? != "", "host"
  if result.code == 0 {
    let sources = report.get("sources")?.require(Map[Any])?
    assert sources.get("total")?.require(Int)? > 0, "sources total"
    assert "target" in report, "target field"
  }
  let mini = support.mini_repo(ctx, "doctor")?
  let valid = support.run_repo_build(mini, ["doctor", "--target", "x86_64-unknown-linux-musl"])?
  assert valid.code == 0, valid.stderr
  let decoded = json.decode(valid.stdout)?.require(Map[Any])?
  assert decoded.get("target")?.require(Str)? == "x86_64-unknown-linux-musl", "mini doctor target"
  let missing = decoded.get("cache_missing")?.require(List[Any])?
  assert missing.len() > 0, "doctor missing cache"
  (mini / "sources.lock.json").write("{")?
  let broken = support.run_repo_build(mini, ["doctor", "--target", "x86_64-unknown-linux-musl"])?
  assert broken.code == 1, broken.stderr
  let broken_report = json.decode(broken.stdout)?.require(Map[Any])?
  match broken_report.get("locks") ?? null {
    text is Str if text != "" => {}
    else => test.fail("doctor did not report a lock error")
  }
  let tool = mini / ".work/build/x86_64-unknown-linux-musl/phases/prepare/toolchain"
  (tool / "bin").mkdir(parents: true)?
  for name in ["clang", "clang++", "ld.lld", "llvm-ar", "llvm-ranlib", "llvm-nm", "llvm-strip", "llvm-objcopy", "llvm-objdump", "llvm-readelf"] {
    let path = tool / "bin" / name
    path.write("#!/bin/sh\necho wrong version\n")?
    path.chmod(0o755)?
  }
  let _ = support.repo_root()?
  (mini / "sources.lock.json").write((repo / "sources.lock.json").read_text()?)?
  let bad_tool = support.run_repo_build(mini, ["doctor", "--target", "x86_64-unknown-linux-musl"])?
  assert bad_tool.code == 1, bad_tool.stdout
  let bad_report = json.decode(bad_tool.stdout)?.require(Map[Any])?
  match bad_report.get("toolchain_error") ?? null {
    text is Str if text != "" => {}
    else => test.fail("doctor did not report a toolchain error")
  }
}

test fetch_uses_warm_cache_and_rejects_wrong_bytes { |ctx|
  let mini = support.mini_repo(ctx, "fetch")?
  minimal_bootstrap(mini)?
  let first = mini / "payload-one"
  first.write("first")?
  let second = mini / "payload-second"
  second.write("secondly")?
  let first_sha = common.sha256_file(first)?
  let second_sha = common.sha256_file(second)?
  let first_size = fs.stat(first, follow_symlinks: true)?.size
  let second_size = fs.stat(second, follow_symlinks: true)?.size
  let entries: List[Map[Any]] = [
    {name: "one", version: "1.0", url: "https://example.invalid/one", sha256: first_sha, size: first_size, role: "source", target: "all"},
    {name: "two", version: "2.0", url: "https://example.invalid/two", sha256: second_sha, size: second_size, role: "source", target: "aarch64-apple-darwin"},
  ]
  write_sources(mini, entries)?
  let objects = mini / ".work/cache/objects"
  objects.mkdir(parents: true)?
  let _ = fs.copy_file(first, cached_blob(mini, first_sha))?
  let _ = fs.copy_file(second, cached_blob(mini, second_sha))?
  let warm = support.run_repo_build(mini, ["fetch", "--target", "aarch64-apple-darwin"])?
  assert warm.code == 0, warm.stderr
  assert "one 1.0 cached " + f"{first_size}" + " B" in warm.stdout, warm.stdout
  assert "two 2.0 cached " + f"{second_size}" + " B" in warm.stdout, warm.stdout
  assert f"2 inputs, {first_size + second_size} B" in warm.stdout, warm.stdout
  cached_blob(mini, first_sha).write("firsT")?
  let wrong_digest = support.run_repo_build(mini, ["fetch", "--target", "aarch64-apple-darwin"])?
  assert wrong_digest.code == 2, wrong_digest.stdout
  assert "one" in wrong_digest.stderr or "cache object" in wrong_digest.stderr, wrong_digest.stderr
  let _ = fs.copy_file(first, cached_blob(mini, first_sha), overwrite: true)?
  let wrong_size_entries: List[Map[Any]] = [
    {name: "one", version: "1.0", url: "https://example.invalid/one", sha256: first_sha, size: first_size + 1, role: "source", target: "all"},
    {name: "two", version: "2.0", url: "https://example.invalid/two", sha256: second_sha, size: second_size, role: "source", target: "aarch64-apple-darwin"},
  ]
  write_sources(mini, wrong_size_entries)?
  let wrong_size = support.run_repo_build(mini, ["fetch", "--target", "aarch64-apple-darwin"])?
  assert wrong_size.code == 2, wrong_size.stdout
  assert "one" in wrong_size.stderr or "size" in wrong_size.stderr, wrong_size.stderr
  let direct_cache = inputs_lib.Cache(root: mini / ".work/cache", offline: true)
  let item = locks.Input(
    name: "one", version: "1.0", sha256: first_sha, urls: ["https://example.invalid/one"],
    size: first_size, role: "source", target: "all", license: null, purpose: null, extra: {},
  )
  let _ = inputs_lib.cache_require(direct_cache, item)?
  cached_blob(mini, first_sha).write("evil")?
  match inputs_lib.cache_require(direct_cache, item) {
    Ok(_) => test.fail("wrong size accepted from cache"),
    Err(failure) => assert "size" in failure.message, failure.message
  }
  cached_blob(mini, first_sha).write("firsT")?
  match inputs_lib.cache_require(direct_cache, item) {
    Ok(_) => test.fail("wrong digest accepted from cache"),
    Err(failure) => assert "sha256" in failure.message, failure.message
  }
}

test package_refuses_dirty_checkout_and_qualify_refuses_bad_candidates { |ctx|
  let mini = support.mini_repo(ctx, "admission")?
  let commit = git_init_repo(mini)?
  let archive = mini / ".work/artifacts/x86_64-unknown-linux-musl/cmake-4.4.5-x86_64-unknown-linux-musl.tar.xz"
  archive.parent().mkdir(parents: true)?
  archive.write("fixture artifact")?
  let archive_size = fs.stat(archive, follow_symlinks: true)?.size
  let archive_sha = common.sha256_file(archive)?
  let candidate = archive.parent() / "candidate.json"
  var record: Map[Any] = {}
  record = record.set("archive", archive.name())
  record = record.set("commit", commit)
  record = record.set("size", archive_size)
  record = record.set("sha256", archive_sha)
  common.write_json_sorted(candidate, record)?
  (mini / "build.xsh").write((mini / "build.xsh").read_text()? + "\n## dirty\n")?
  let dirty = support.run_repo_build(mini, ["package", "--target", "aarch64-apple-darwin"])?
  assert dirty.code == 2, dirty.stdout
  assert "packaging requires committed build and qualification inputs" in dirty.stderr, dirty.stderr
  let restored = common.run_capture(["git", "checkout", "--", "build.xsh"], cwd: mini)?
  assert restored.code == 0, restored.stderr
  let runtime_lock = mini / "bootstrap/buildlib-tasks.lock"
  runtime_lock.parent().mkdir()?
  runtime_lock.write("changed runtime pin\n")?
  let changed_runtime = support.run_repo_build(mini, ["package", "--target", "aarch64-apple-darwin"])?
  assert changed_runtime.code == 2, changed_runtime.stdout
  assert "packaging requires committed build and qualification inputs" in changed_runtime.stderr, changed_runtime.stderr
  runtime_lock.parent().remove()?
  candidate.write("{")?
  let malformed = support.run_repo_build(mini, ["qualify", "--target", "x86_64-unknown-linux-musl"])?
  assert malformed.code == 2, malformed.stdout
  assert "candidate record is missing or invalid" in malformed.stderr, malformed.stderr
  candidate.write("[]")?
  let invalid = support.run_repo_build(mini, ["qualify", "--target", "x86_64-unknown-linux-musl"])?
  assert invalid.code == 2, invalid.stdout
  assert "candidate record does not match the archive or repository commit" in invalid.stderr, invalid.stderr
  let mutations: List[Map[Any]] = [
    {field: "archive", value: "other.tar.xz"},
    {field: "commit", value: support.repeated("f", 40)},
    {field: "sha256", value: support.repeated("e", 63)},
    {field: "size", value: -1},
  ]
  for mutation in mutations {
    let field_name = mutation.get("field")?.require(Str)?
    let field_value = mutation.get("value") ?? null
    let changed = record.set(field_name, field_value)
    common.write_json_sorted(candidate, changed)?
    let refused = support.run_repo_build(mini, ["qualify", "--target", "x86_64-unknown-linux-musl"])?
    assert refused.code == 2, refused.stdout
    assert "candidate record does not match the archive or repository commit" in refused.stderr, refused.stderr
  }
  let tampered = record.set("sha256", support.repeated("f", 64))
  common.write_json_sorted(candidate, tampered)?
  let modified = support.run_repo_build(mini, ["qualify", "--target", "x86_64-unknown-linux-musl"])?
  assert modified.code == 2, modified.stdout
  assert "candidate archive has been modified" in modified.stderr, modified.stderr
  common.write_json_sorted(candidate, record)?
  archive.remove()?
  let missing = support.run_repo_build(mini, ["qualify", "--target", "x86_64-unknown-linux-musl"])?
  assert missing.code == 2, missing.stdout
  assert "candidate record does not match the archive or repository commit" in missing.stderr, missing.stderr
}

test prepare_rejects_wrong_machine_and_unsupported_options { |ctx|
  let repo = support.repo_root()?
  let native = targets_lib.native_target()?
  let other = if native.triple == "x86_64-unknown-linux-musl" {
    "aarch64-unknown-linux-musl"
  } else if native.triple == "aarch64-unknown-linux-musl" {
    "x86_64-unknown-linux-musl"
  } else {
    "x86_64-unknown-linux-musl"
  }
  if native.triple != other {
    let wrong = support.run_build(ctx, ["prepare", "--target", other], repo)?
    assert wrong.code == 2, wrong.stderr
    assert "does not match the running machine" in wrong.stderr, wrong.stderr
  }
  let vendor = support.run_build(ctx, ["fetch", "--target", "x86_64-unknown-linux-musl", "--vendor-in-container"], repo)?
  assert vendor.code == 2, vendor.stderr
  assert "Rust vendoring requires a native builder container" in vendor.stderr, vendor.stderr
  let reproduction = support.run_build(ctx, ["reproduce", "--target", other], repo)?
  assert reproduction.code == 2, reproduction.stderr
  assert "does not match the running machine" in reproduction.stderr, reproduction.stderr
}
