##! Core controller behavior: targets, phases, budgets, packaging and CLI.

use benchmark_lib
use common
use package_lib
use phases_lib
use support
use targets_lib

let A64 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
let B64 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

test targets_and_native_host { |ctx|
  let _ = ctx
  let cases = [
    {triple: "x86_64-unknown-linux-musl", machine: "x86_64", family: "linux-musl", baseline: "x86-64-v3", deployment: ""},
    {triple: "aarch64-unknown-linux-musl", machine: "aarch64", family: "linux-musl", baseline: "armv8-a+crypto", deployment: ""},
    {triple: "aarch64-apple-darwin", machine: "arm64", family: "macos", baseline: "apple-m1", deployment: "27.0"},
  ]
  for item in cases {
    let target = targets_lib.target_for_triple(item.triple)?
    assert target.machine == item.machine, item.triple
    assert target.family == item.family, item.triple
    assert target.cpu_baseline == item.baseline, item.triple
    assert target.deployment_target == item.deployment, item.triple
  }
  let x86 = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  assert x86.elf_machine == 62 and x86.musl_loader == "/lib/ld-musl-x86_64.so.1", "x86 details"
  assert x86.cpu_cflags.len() == 4, "x86 cpu flags"
  match targets_lib.target_for_triple("riscv64-unknown-linux-musl") {
    Ok(_) => test.fail("unsupported target accepted"),
    Err(failure) => assert "target not implemented: riscv64-unknown-linux-musl" in failure.message, failure.message
  }
  assert targets_lib.native_target()?.triple in targets_lib.TRIPLES, "native target"
}

test bootstrap_locks_agree_on_runtime_revision { |ctx|
  let _ = ctx
  let root = support.repo_root()?
  let tasks_lock = (root / "bootstrap/buildlib-tasks.lock").read_text()?
  let xsht_lock = (root / "bootstrap/xsht-runtime.lock").read_text()?
  var revisions: Set[Str] = set.empty()
  for line in tasks_lock.lines() {
    let fields = line.fields()
    if fields.len() == 5 {
      revisions = revisions.add(fields[4])
    } else if fields.len() == 3 {
      assert fields[0] == "module", line
    } else if fields.len() == 4 {
      assert fields[0] == "archive", line
    } else {
      test.fail(f"unexpected lock line: {line}")
    }
  }
  for line in xsht_lock.lines() {
    let fields = line.fields()
    assert fields.len() == 5, line
    revisions = revisions.add(fields[4])
  }
  assert revisions.to_list().len() == 1, "runtime revisions disagree"
}

test phase_fingerprint_contract { |ctx|
  let root = support.scratch(ctx, "phase-fingerprint")?
  let cache = phases_lib.PhaseCache(root: root / "phases")
  var inputs: Map[Str] = {}
  inputs = inputs.set("source", A64)
  inputs = inputs.set("toolchain", B64)
  let digest = phases_lib.phase_fingerprint(cache, "build", inputs)?
  let material = f"{{\"inputs\":{{\"source\":\"{A64}\",\"toolchain\":\"{B64}\"}},\"phase\":\"build\"}}"
  assert digest == common.identity_text(material), "fingerprint material"
  var reversed: Map[Str] = {}
  reversed = reversed.set("toolchain", B64)
  reversed = reversed.set("source", A64)
  assert phases_lib.phase_fingerprint(cache, "build", reversed)? == digest, "input order"
  assert phases_lib.phase_fingerprint(cache, "configure", inputs)? != digest, "phase name"
  for invalid in [
    {name: "", inputs: inputs},
    {name: "nested/build", inputs: inputs},
    {name: ".staging", inputs: inputs},
  ] {
    match phases_lib.phase_fingerprint(cache, invalid.name, invalid.inputs) {
      Ok(_) => test.fail("invalid phase name accepted"),
      Err(failure) => assert "invalid phase name" in failure.message, failure.message
    }
  }
  var bad: Map[Str] = {}
  bad = bad.set("source", "latest")
  match phases_lib.phase_fingerprint(cache, "build", bad) {
    Ok(_) => test.fail("bad digest accepted"),
    Err(failure) => assert "sha256 digest" in failure.message, failure.message
  }
  match phases_lib.phase_fingerprint(cache, "build", {}) {
    Ok(_) => test.fail("empty inputs accepted"),
    Err(failure) => assert "at least one input" in failure.message, failure.message
  }
}

test package_archive_round_trip { |ctx|
  let root = support.scratch(ctx, "package")?
  let stage = root / "stage"
  (stage / "bin").mkdir(parents: true)?
  (stage / "bin/cmake").write("cmake")?
  (stage / "bin/cmake").chmod(0o755)?
  (stage / "share").mkdir()?
  fs.symlink(Path("../bin/cmake"), stage / "share/link")?
  let first = root / "first.tar.xz"
  let second = root / "second.tar.xz"
  var metadata: Map[Any] = {}
  metadata = metadata.set("target", "example")
  package_lib.create(stage, first, metadata, 1234567890)?
  package_lib.create(stage, second, metadata, 1234567890)?
  assert common.sha256_file(first)? == common.sha256_file(second)?, "deterministic archive"
  let artifact = package_lib.inspect_package(first)?
  assert artifact.get("target")?.require(Str)? == "example", "metadata target"
  let files = artifact.get("files")?.require(Map[Any])?
  assert !("usr/share/doc/cmake-build/artifact.json" in files), "artifact excluded"
  let link = files.get("usr/share/link")?.require(Map[Any])?
  assert link.get("target")?.require(Str)? == "../bin/cmake", "symlink target"
  fs.symlink(Path("../../../outside"), stage / "share/escape")?
  match package_lib.create(stage, root / "bad.tar.xz", metadata, 0) {
    Ok(_) => test.fail("escaping symlink accepted"),
    Err(failure) => assert "escaping symlink usr/share/escape" in failure.message, failure.message
  }
}

test size_and_memory_budgets { |ctx|
  let root = support.scratch(ctx, "budgets")?
  let tree = root / "tree"
  (tree / "usr/bin").mkdir(parents: true)?
  (tree / "usr/bin/cmake").write("xxxxxxxxxx")?
  (tree / "usr/metadata").write("yyyyy")?
  let archive = root / "package.tar.xz"
  archive.write("zzzzzzzzzzzzzzz")?
  var metrics: Map[Any] = {}
  for pair in [{name: "executable_bytes", value: 10}, {name: "unpacked_bytes", value: 15}, {name: "archive_bytes", value: 15}] {
    var metric: Map[Any] = {}
    metric = metric.set("value", pair.value)
    metric = metric.set("allowed_regression", 0)
    metrics = metrics.set(pair.name, metric)
  }
  var entry: Map[Any] = {}
  entry = entry.set("metrics", metrics)
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set("test", entry)
  var document: Map[Any] = {}
  document = document.set("targets", targets_map)
  let sizes = benchmark_lib.check_size(document, "test", tree, archive)?
  assert sizes.get("executable_bytes")?.require(Int)? == 10, "executable size"
  (tree / "usr/bin/cmake").write("xxxxxxxxxxx")?
  match benchmark_lib.check_size(document, "test", tree, archive) {
    Ok(_) => test.fail("exceeded size accepted"),
    Err(failure) => assert "test size budget exceeded" in failure.message, failure.message
  }
}

test benchmark_summary_and_interleaving { |ctx|
  let _ = ctx
  let orders = benchmark_lib.interleaved_orders(["product", "musl", "kitware"], 3)?
  assert orders.len() == 3, "order count"
  assert orders[0][0] == "product" and orders[1][0] == "musl" and orders[2][0] == "kitware", "rotation"
  match benchmark_lib.interleaved_orders([], 1) {
    Ok(_) => test.fail("empty variants accepted"),
    Err(failure) => assert "invalid benchmark variants" in failure.message, failure.message
  }
  var record: Map[Any] = {}
  record = record.set("variant", "product")
  record = record.set("workload", "fmt")
  record = record.set("scenario", "initial")
  record = record.set("iteration", 0)
  record = record.set("seconds", 1.0)
  record = record.set("cpu_seconds", 0.5)
  record = record.set("max_rss_kib", 1)
  record = record.set("exit_code", 0)
  record = record.set("load_before", 0.0)
  record = record.set("load_after", 0.0)
  match benchmark_lib.summarize([record], 1) {
    Ok(_) => test.fail("incomplete matrix accepted"),
    Err(failure) => assert "coverage differs" in failure.message, failure.message
  }
  match benchmark_lib.summarize([], 5) {
    Ok(_) => test.fail("empty measurements accepted"),
    Err(failure) => assert "no measurements" in failure.message, failure.message
  }
}

test cli_help_and_usage { |ctx|
  let root = support.repo_root()?
  let help = support.run_build(ctx, ["--help"], root)?
  assert help.code == 0, help.stderr
  for command in ["doctor", "fetch", "prepare", "configure", "build", "test", "package", "qualify", "reproduce", "benchmark"] {
    assert command in help.stdout, command
  }
  let missing = support.run_build(ctx, ["test", "--target", "x86_64-unknown-linux-musl"], root)?
  assert missing.code == 2, missing.stderr
  assert "required: --suite" in missing.stderr, missing.stderr
  let unknown_target = support.run_build(ctx, ["doctor", "--target", "unknown"], root)?
  assert unknown_target.code == 2, unknown_target.stderr
  assert "target not implemented: unknown" in unknown_target.stderr, unknown_target.stderr
  let vendor = support.run_build(ctx, ["fetch", "--target", "x86_64-unknown-linux-musl", "--vendor-in-container"], root)?
  assert vendor.code == 2, vendor.stderr
  assert "Rust vendoring requires a native builder container" in vendor.stderr, vendor.stderr
}

test doctor_reports_locks_and_cache { |ctx|
  let root = support.repo_root()?
  let result = support.run_build(ctx, ["doctor", "--target", "x86_64-unknown-linux-musl"], root)?
  assert result.code == 0 or result.code == 1, result.stderr
  let report = json.decode(result.stdout)?.require(Map[Any])?
  assert report.get("target")?.require(Str)? == "x86_64-unknown-linux-musl", "target"
  assert "sources" in report or "locks" in report, "sources or lock error"
}
