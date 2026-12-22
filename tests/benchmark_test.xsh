##! Release budgets, benchmark summaries, admission refusals and bench selection.

use benchmark_lib
use common
use inputs_lib
use locks
use package_lib
use support
use targets_lib

proc metric(value: Int, allowance: Int) -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("value", value)
  entry = entry.set("allowed_regression", allowance)
  entry
}

proc budget_document(executable: Int, unpacked: Int, archive: Int) -> Map[Any] {
  var metrics: Map[Any] = {}
  metrics = metrics.set("executable_bytes", metric(executable, 0))
  metrics = metrics.set("unpacked_bytes", metric(unpacked, 0))
  metrics = metrics.set("archive_bytes", metric(archive, 0))
  var entry: Map[Any] = {}
  entry = entry.set("metrics", metrics)
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set("test", entry)
  var document: Map[Any] = {}
  document = document.set("schema_version", 1)
  document = document.set("targets", targets_map)
  document
}

proc number_value(value: Any) -> Float {
  match value {
    number is Int => number.float(),
    number is Float => number,
    else => -1.0
  }
}

test budgets_read_and_size_checks { |ctx|
  let repo = support.repo_root()?
  let original = (repo / "release-budgets.json").read_text()?
  let valid = benchmark_lib.read_budgets(repo / "release-budgets.json")?
  let scratch = support.scratch(ctx, "budgets")?
  let budget_file = scratch / "release-budgets.json"
  match benchmark_lib.read_budgets(budget_file) {
    Ok(_) => test.fail("missing budget document accepted"),
    Err(failure) => assert "cannot read release budgets" in failure.message, failure.message
  }
  budget_file.write(original)?
  let loaded = benchmark_lib.read_budgets(budget_file)?
  assert common.json_same(loaded, valid), "budget document round trip"
  for malformed in ["{", "[]", f"{{}}"] {
    budget_file.write(malformed)?
    match benchmark_lib.read_budgets(budget_file) {
      Ok(_) => test.fail(f"malformed budget accepted: {malformed}"),
      Err(failure) => assert "cannot read release budgets" in failure.message, failure.message
    }
  }
  let tree = scratch / "tree"
  (tree / "usr/bin").mkdir(parents: true)?
  let executable = tree / "usr/bin/cmake"
  executable.write("x")?
  (tree / "usr/metadata").write("y")?
  let archive = scratch / "package.tar.xz"
  archive.write("z")?
  var document = budget_document(1, 2, 1)
  let sizes = benchmark_lib.check_size(document, "test", tree, archive)?
  assert sizes.get("executable_bytes")?.require(Int)? == 1, "executable size"
  assert sizes.get("unpacked_bytes")?.require(Int)? == 2, "unpacked size"
  assert sizes.get("archive_bytes")?.require(Int)? == 1, "archive size"
  executable.write("xx")?
  match benchmark_lib.check_size(document, "test", tree, archive) {
    Ok(_) => test.fail("exceeded size accepted"),
    Err(failure) => assert "test size budget exceeded: executable_bytes: 2 > 1, unpacked_bytes: 3 > 2" in failure.message, failure.message
  }
  executable.remove()?
  match benchmark_lib.check_size(document, "test", tree, archive) {
    Ok(_) => test.fail("missing executable accepted"),
    Err(failure) => assert "packaged CMake executable is missing or not a regular file" in failure.message, failure.message
  }
  executable.symlink(to: archive)?
  match benchmark_lib.check_size(document, "test", tree, archive) {
    Ok(_) => test.fail("symlink executable accepted"),
    Err(failure) => assert "packaged CMake executable is missing or not a regular file" in failure.message, failure.message
  }
  executable.remove()?
  executable.write("x")?
  document = budget_document(1, 2, 1)
  var target_entry = document.get("targets")?.require(Map[Any])?.get("test")?.require(Map[Any])?
  var metrics = target_entry.get("metrics")?.require(Map[Any])?
  metrics = metrics.remove("executable_bytes")
  target_entry = target_entry.set("metrics", metrics)
  var targets_map = document.get("targets")?.require(Map[Any])?
  targets_map = targets_map.set("test", target_entry)
  document = document.set("targets", targets_map)
  match benchmark_lib.check_size(document, "test", tree, archive) {
    Ok(_) => test.fail("missing metric accepted"),
    Err(failure) => assert "release budgets lack test executable_bytes" in failure.message, failure.message
  }
  var invalid = budget_document(1, 2, 1)
  var invalid_entry = invalid.get("targets")?.require(Map[Any])?.get("test")?.require(Map[Any])?
  var invalid_metrics = invalid_entry.get("metrics")?.require(Map[Any])?
  invalid_metrics = invalid_metrics.set("executable_bytes", metric(-1, 0))
  invalid_entry = invalid_entry.set("metrics", invalid_metrics)
  var invalid_targets = invalid.get("targets")?.require(Map[Any])?
  invalid_targets = invalid_targets.set("test", invalid_entry)
  invalid = invalid.set("targets", invalid_targets)
  match benchmark_lib.check_size(invalid, "test", tree, archive) {
    Ok(_) => test.fail("negative budget accepted"),
    Err(failure) => assert "release budget is invalid: test executable_bytes" in failure.message, failure.message
  }
  let _ = invalid
}

test memory_baseline_check_apply_and_evidence {
  let workloads = ["fmt", "zstd", "libjpeg-turbo", "llvm-clang"]
  var records: List[Map[Any]] = []
  let sample_sets = [
    {name: "fmt", samples: [120, 122, 124, 125, 127]},
    {name: "zstd", samples: [100, 100, 100, 100, 100]},
    {name: "libjpeg-turbo", samples: [1, 2, 3, 4, 5]},
    {name: "llvm-clang", samples: [100, 100, 100, 100, 100]},
  ]
  for group in sample_sets {
    for value in group.samples {
      var record: Map[Any] = {}
      record = record.set("variant", "product")
      record = record.set("workload", group.name)
      record = record.set("scenario", "initial")
      record = record.set("max_rss_kib", value)
      records += [record]
    }
  }
  let baseline = benchmark_lib.memory_baseline(records)?
  let fmt_baseline = baseline.get("fmt_initial_rss_kib")?.require(Map[Any])?
  assert number_value(fmt_baseline.get("value") ?? null) == 124.0, "fmt median"
  assert number_value(fmt_baseline.get("spread") ?? null) == 7.0, "fmt spread"
  assert number_value(fmt_baseline.get("central_spread") ?? null) == 3.0, "fmt central spread"
  assert number_value(fmt_baseline.get("allowed_regression") ?? null) == 14.0, "fmt allowance"
  let turbo_baseline = baseline.get("libjpeg-turbo_initial_rss_kib")?.require(Map[Any])?
  assert number_value(turbo_baseline.get("value") ?? null) == 3.0, "turbo median"
  assert number_value(turbo_baseline.get("central_spread") ?? null) == 2.0, "turbo central spread"
  assert number_value(turbo_baseline.get("allowed_regression") ?? null) == 8.0, "turbo allowance"

  var metrics: Map[Any] = {}
  for name in workloads {
    metrics = metrics.set(f"{name}_initial_rss_kib", metric(100, 24))
  }
  var entry: Map[Any] = {}
  entry = entry.set("rss_scope", benchmark_lib.RSS_SCOPE)
  entry = entry.set("metrics", metrics)
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set("test", entry)
  var document: Map[Any] = {}
  document = document.set("targets", targets_map)
  let measured = benchmark_lib.check_memory(document, "test", records)?
  assert number_value(measured.get("fmt_initial_rss_kib") ?? null) == 124.0, "checked memory"

  var bad_scope_entry = entry.set("rss_scope", "different-scope")
  var bad_targets = targets_map.set("test", bad_scope_entry)
  var bad_document = document.set("targets", bad_targets)
  match benchmark_lib.check_memory(bad_document, "test", records) {
    Ok(_) => test.fail("incompatible RSS scope accepted"),
    Err(failure) => assert "test memory baseline has an incompatible RSS scope" in failure.message, failure.message
  }
  var changed = records
  changed[0] = changed[0].set("max_rss_kib", 200)
  match benchmark_lib.check_memory(document, "test", changed) {
    Ok(_) => test.fail("memory budget exceeded accepted"),
    Err(failure) => assert "test memory budget exceeded: fmt_initial_rss_kib:" in failure.message, failure.message
  }
  var invalid_record: Map[Any] = {}
  invalid_record = invalid_record.set("variant", "product")
  invalid_record = invalid_record.set("workload", "fmt")
  invalid_record = invalid_record.set("scenario", "initial")
  match benchmark_lib.memory_baseline([invalid_record]) {
    Ok(_) => test.fail("missing RSS sample accepted"),
    Err(failure) => assert "insufficient memory samples: fmt" in failure.message, failure.message
  }

  let archive_sha = support.repeated("a", 64)
  var unmeasured_entry: Map[Any] = {}
  unmeasured_entry = unmeasured_entry.set("archive_sha256", archive_sha)
  unmeasured_entry = unmeasured_entry.set("memory_archive_bytes", 1000)
  unmeasured_entry = unmeasured_entry.set("memory_status", "unmeasured")
  var empty_metrics: Map[Any] = {}
  unmeasured_entry = unmeasured_entry.set("metrics", empty_metrics)
  var unmeasured_targets: Map[Any] = {}
  unmeasured_targets = unmeasured_targets.set("test", unmeasured_entry)
  var unmeasured: Map[Any] = {}
  unmeasured = unmeasured.set("targets", unmeasured_targets)
  match benchmark_lib.apply_memory(unmeasured, "test", support.repeated("b", 64), 1000, records) {
    Ok(_) => test.fail("wrong archive memory baseline accepted"),
    Err(failure) => assert "memory baseline must be measured on the recorded test archive" in failure.message, failure.message
  }
  match benchmark_lib.release_evidence(unmeasured, "test", archive_sha, 1000, support.repeated("b", 64), 5, records) {
    Ok(_) => test.fail("unmeasured release evidence accepted"),
    Err(failure) => assert "release memory acceptance requires a measured baseline and five repetitions" in failure.message, failure.message
  }
  let applied = benchmark_lib.apply_memory(unmeasured, "test", archive_sha, 1000, records)?
  assert applied.initialized, "memory baseline initialized"
  let applied_targets = applied.document.get("targets")?.require(Map[Any])?
  let applied_entry = applied_targets.get("test")?.require(Map[Any])?
  assert applied_entry.get("memory_status")?.require(Str)? == "measured", "memory status"
  assert applied_entry.get("memory_repetitions")?.require(Int)? == 5, "memory repetitions"
  assert applied_entry.get("rss_scope")?.require(Str)? == benchmark_lib.RSS_SCOPE, "rss scope"
  match benchmark_lib.release_evidence(applied.document, "test", archive_sha, 1000, support.repeated("c", 64), 4, records) {
    Ok(_) => test.fail("four repetitions accepted"),
    Err(failure) => assert "requires a measured baseline and five repetitions" in failure.message, failure.message
  }
  let evidence = benchmark_lib.release_evidence(applied.document, "test", archive_sha, 1000, support.repeated("c", 64), 5, records)?
  assert evidence.get("result")?.require(Str)? == "passed", "evidence result"
  let measurements = evidence.get("measurements")?.require(Map[Any])?
  assert number_value(measurements.get("fmt_initial_rss_kib") ?? null) == 124.0, "evidence measurements"
  let reapply = benchmark_lib.apply_memory(applied.document, "test", support.repeated("b", 64), 999, records)?
  assert !reapply.initialized, "measured baseline retained"
}

test benchmark_summary_render_and_interleaving { |ctx|
  let orders = benchmark_lib.interleaved_orders(["product", "musl", "kitware"], 12)?
  assert orders.len() == 12, "order count"
  assert common.json_same(orders[0], ["product", "musl", "kitware"]), "order zero"
  assert common.json_same(orders[1], ["musl", "kitware", "product"]), "order one"
  assert common.json_same(orders[2], ["kitware", "product", "musl"]), "order two"
  match benchmark_lib.interleaved_orders(["product", "product"], 2) {
    Ok(_) => test.fail("duplicate variants accepted"),
    Err(failure) => assert failure.message == "invalid benchmark variants or repetitions", failure.message
  }
  let workloads = ["fmt", "zstd", "libjpeg-turbo", "llvm-clang"]
  var records: List[Map[Any]] = []
  for workload in workloads {
    for scenario in ["initial", "unchanged", "cmakelists-edit", "option-change"] {
      for variant in ["product", "musl", "kitware"] {
        var record: Map[Any] = {}
        record = record.set("workload", workload)
        record = record.set("scenario", scenario)
        record = record.set("variant", variant)
        record = record.set("iteration", 0)
        record = record.set("seconds", 1.0)
        record = record.set("cpu_seconds", 0.5)
        record = record.set("max_rss_kib", 42)
        record = record.set("exit_code", 0)
        record = record.set("load_before", 0.12)
        record = record.set("load_after", 0.34)
        records += [record]
      }
    }
  }
  for scenario in ["version", "script"] {
    for variant in ["product", "musl", "kitware"] {
      var record: Map[Any] = {}
      record = record.set("workload", "process")
      record = record.set("scenario", scenario)
      record = record.set("variant", variant)
      record = record.set("iteration", 0)
      record = record.set("seconds", 1.0)
      record = record.set("cpu_seconds", 0.5)
      record = record.set("max_rss_kib", 42)
      record = record.set("exit_code", 0)
      record = record.set("load_before", 0.12)
      record = record.set("load_after", 0.34)
      records += [record]
    }
  }
  let summary = benchmark_lib.summarize(records, 1)?
  assert summary.len() == 54, f"summary size {summary.len()}"
  var invalid: Map[Any] = records[0].set("seconds", -0.5)
  match benchmark_lib.summarize([invalid], 1) {
    Ok(_) => test.fail("negative sample accepted"),
    Err(failure) => assert failure.message == "benchmark contains a failed or invalid measurement", failure.message
  }
  invalid = records[0].set("exit_code", 1)
  match benchmark_lib.summarize([invalid], 1) {
    Ok(_) => test.fail("failed sample accepted"),
    Err(failure) => assert failure.message == "benchmark contains a failed or invalid measurement", failure.message
  }
  match benchmark_lib.summarize([records[0].set("iteration", 1)] + records[1..54], 1) {
    Ok(_) => test.fail("sample from an undeclared repetition accepted"),
    Err(failure) => assert "incomplete benchmark samples" in failure.message, failure.message
  }
  match benchmark_lib.summarize(records[0..53], 1) {
    Ok(_) => test.fail("missing scenario accepted"),
    Err(failure) => assert "benchmark scenario coverage differs: missing process/script/kitware" in failure.message, failure.message
  }
  match benchmark_lib.summarize([], 5) {
    Ok(_) => test.fail("empty measurements accepted"),
    Err(failure) => assert failure.message == "benchmark produced no measurements", failure.message
  }
  var profiles: List[Map[Any]] = []
  for workload in workloads {
    for variant in ["product", "musl", "kitware"] {
      var profile: Map[Any] = {}
      profile = profile.set("workload", workload)
      profile = profile.set("variant", variant)
      profile = profile.set("summary", f"trace for {workload}/{variant}\n\n")
      profiles += [profile]
    }
  }
  var projects: List[Map[Any]] = []
  var project: Map[Any] = {}
  project = project.set("name", "fmt")
  project = project.set("version", "1")
  project = project.set("sha256", "e")
  projects += [project]
  var sizes_map: Map[Any] = {}
  var product_size: Map[Any] = {}
  product_size = product_size.set("executable", 10)
  product_size = product_size.set("files", 20)
  product_size = product_size.set("archive", 5)
  sizes_map = sizes_map.set("product", product_size)
  var musl_size: Map[Any] = {}
  musl_size = musl_size.set("executable", 12)
  musl_size = musl_size.set("files", 22)
  musl_size = musl_size.set("archive", "not packaged")
  sizes_map = sizes_map.set("musl", musl_size)
  var kitware_size: Map[Any] = {}
  kitware_size = kitware_size.set("executable", 15)
  kitware_size = kitware_size.set("files", 26)
  kitware_size = kitware_size.set("archive", 9)
  sizes_map = sizes_map.set("kitware", kitware_size)
  var cpus: List[Any] = [0, 2]
  var metadata: Map[Any] = {}
  metadata = metadata.set("target", "aarch64-unknown-linux-musl")
  metadata = metadata.set("host", "Linux arm64")
  metadata = metadata.set("cpu_model", "fixture CPU")
  metadata = metadata.set("container", "fixture image")
  metadata = metadata.set("cpus", cpus)
  metadata = metadata.set("archive_sha256", "product-hash")
  metadata = metadata.set("official_sha256", "kitware-hash")
  metadata = metadata.set("baseline_digest", "musl-hash")
  metadata = metadata.set("cmake_sha256", "source-hash")
  metadata = metadata.set("toolchain_sha256", "tools-hash")
  metadata = metadata.set("strace_version", "fixture strace")
  metadata = metadata.set("runner_sha256", "runner-hash")
  metadata = metadata.set("implementation_sha256", "impl-hash")
  metadata = metadata.set("rss_implementation_sha256", "rss-hash")
  metadata = metadata.set("profiles", profiles)
  metadata = metadata.set("projects", projects)
  metadata = metadata.set("sizes", sizes_map)
  let report = benchmark_lib.render(records, 1, metadata)?
  assert report.starts_with("# CMake executable performance\n\nTarget: `aarch64-unknown-linux-musl`. Runs per variant: 1.\n\n"), "report prefix"
  assert "Host: `Linux arm64`. CPU: `fixture CPU`. Container: `fixture image`." in report, "host line"
  assert "RSS measurement implementation SHA-256: `rss-hash`." in report, "rss hash line"
  assert "| fmt | initial | product | 1 | 1.000000 | 0.500000 | 42 | 0.12 | 0.34 |" in report, "raw row"
  assert "### fmt: product\n\n```text\ntrace for fmt/product\n```" in report, "profile"
  assert report.ends_with("```\n"), "report ending"
  var extra_profiles = profiles
  extra_profiles += [profiles[0]]
  metadata = metadata.set("profiles", extra_profiles)
  match benchmark_lib.render(records, 1, metadata) {
    Ok(_) => test.fail("duplicate profiles accepted"),
    Err(failure) => assert failure.message == "file and process profiles are incomplete", failure.message
  }
  metadata = metadata.set("profiles", profiles[0..profiles.len() - 1])
  match benchmark_lib.render(records, 1, metadata) {
    Ok(_) => test.fail("missing profile accepted"),
    Err(failure) => assert failure.message == "file and process profiles are incomplete", failure.message
  }
  let _ = ctx
}

test benchmark_admission_refusals { |ctx|
  let scratch = support.scratch(ctx, "admission")?
  let repo = support.repo_root()?
  let target = targets_lib.target_for_triple("aarch64-unknown-linux-musl")?
  let phases = scratch / ".work/build" / target.triple / "phases"
  let generation = scratch / ".work/generations" / target.triple / "generation"
  generation.mkdir(parents: true)?
  (generation / "usr").mkdir()?
  let active = generation.parent() / "active"
  active.symlink(to: Path("generation/usr"))?
  let stage = scratch / "stage"
  (stage / "bin").mkdir(parents: true)?
  (stage / "bin/cmake").write("candidate")?
  let archive = generation / "artifact.tar.xz"
  var target_meta: Map[Any] = {}
  target_meta = target_meta.set("triple", target.triple)
  var build_meta: Map[Any] = {}
  build_meta = build_meta.set("mode", "qualification")
  var metadata: Map[Any] = {}
  metadata = metadata.set("target", target_meta)
  metadata = metadata.set("build", build_meta)
  package_lib.create(stage, archive, metadata, 1)?
  let digest = common.sha256_file(archive)?
  let size = fs.stat(archive, follow_symlinks: true)?.size
  var suites: Map[Any] = {}
  for name in ["basic", "parity", "network", "projects", "upstream"] {
    suites = suites.set(name, "passed")
  }
  var results: Map[Any] = {}
  results = results.set("archive_sha256", digest)
  results = results.set("archive_size", size)
  results = results.set("qualification", suites)
  common.write_json_sorted(generation / "results.json", results)?
  let _ = phases
  match benchmark_lib.admit_benchmark(scratch, target, 4) {
    Ok(_) => test.fail("fewer than five repetitions accepted"),
    Err(failure) => assert "benchmarking requires at least five repetitions" in failure.message, failure.message
  }
  let wrong_results = results.set("archive_sha256", "previous")
  common.write_json_sorted(generation / "results.json", wrong_results)?
  match benchmark_lib.admit_benchmark(scratch, target, 5) {
    Ok(_) => test.fail("mismatched archive digest accepted"),
    Err(failure) => assert "qualified archive digest or size does not match results" in failure.message, failure.message
  }
  common.write_json_sorted(generation / "results.json", results)?
  var bad_suite = suites.set("basic", "")
  let bad_results = results.set("qualification", bad_suite)
  common.write_json_sorted(generation / "results.json", bad_results)?
  match benchmark_lib.admit_benchmark(scratch, target, 5) {
    Ok(_) => test.fail("unqualified archive accepted"),
    Err(failure) => assert failure.message == "archive lacks qualification for the requested target", failure.message
  }
  common.write_json_sorted(generation / "results.json", results)?
  let no_active = generation.parent() / "active"
  no_active.remove()?
  match benchmark_lib.admit_benchmark(scratch, target, 5) {
    Ok(_) => test.fail("missing active generation accepted"),
    Err(failure) => assert failure.message == "qualify a candidate before benchmarking", failure.message
  }
  active.symlink(to: Path("generation/usr"))?
  var target_budget: Map[Any] = {}
  target_budget = target_budget.set("archive_sha256", digest)
  target_budget = target_budget.set("memory_archive_bytes", size)
  target_budget = target_budget.set("memory_status", "unmeasured")
  var empty_metrics: Map[Any] = {}
  target_budget = target_budget.set("metrics", empty_metrics)
  var budget_targets: Map[Any] = {}
  budget_targets = budget_targets.set(target.triple, target_budget)
  var budget: Map[Any] = {}
  budget = budget.set("schema_version", 1)
  budget = budget.set("targets", budget_targets)
  common.write_json_sorted(scratch / "release-budgets.json", budget)?
  (scratch / "sources.lock.json").write((repo / "sources.lock.json").read_text()?)?
  (scratch / "bootstrap.lock.json").write((repo / "bootstrap.lock.json").read_text()?)?
  (scratch / "docker").mkdir()?
  let _ = fs.copy_file(repo / "docker/builder.Dockerfile", scratch / "docker/builder.Dockerfile")?
  match benchmark_lib.admit_benchmark(scratch, target, 5) {
    Ok(_) => test.fail("missing baseline accepted"),
    Err(failure) => assert "build the unmodified static-musl baseline with the upstream suite first" in failure.message, failure.message
  }
}

test bench_selection_and_dry_run { |ctx|
  let repo = support.repo_root()?
  let edit = benchmark_lib.bench_select("edit", [], [], [])?
  assert edit.selected.len() == 1 and edit.selected[0].name == "controller", "edit selection"
  assert edit.excluded[0].name == "release-matrix" and edit.excluded[0].reason == "above tier ceiling", "excluded reason"
  let full = benchmark_lib.bench_select("full", [], ["cmake"], [])?
  assert full.selected.len() == 1 and full.selected[0].name == "release-matrix", "area selection"
  match benchmark_lib.bench_select("full", ["cmake"], [], []) {
    Ok(_) => test.fail("unknown workload accepted"),
    Err(failure) => assert "unknown workload: cmake" in failure.message, failure.message
  }
  match benchmark_lib.bench_select("full", [], ["controller"], []) {
    Ok(_) => test.fail("unknown area accepted"),
    Err(failure) => assert "unknown area: controller" in failure.message, failure.message
  }
  match benchmark_lib.bench_select("edit", [], [], ["controller"]) {
    Ok(_) => test.fail("empty selection accepted"),
    Err(failure) => assert "selection matches no workloads" in failure.message, failure.message
  }
  let list = common.run_capture(["sh", "bootstrap/buildlib-tasks", "scripts/bench.xsh", "--list"], cwd: repo)?
  assert list.code == 0, list.stderr
  assert "controller:" in list.stdout and "release-matrix:" in list.stdout, list.stdout
  let dry = common.run_capture(["sh", "bootstrap/buildlib-tasks", "scripts/bench.xsh", "--dry-run"], cwd: repo)?
  assert dry.code == 0, dry.stderr
  assert "host:" not in dry.stdout, dry.stdout
  let _ = ctx
}
