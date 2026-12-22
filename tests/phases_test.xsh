##! Phase records, package archives, generations, reproduction and staging.

use benchmark_lib
use cmake_lib
use common
use inputs_lib
use package_lib
use phases_lib
use release_assets
use reproduce_lib
use support

proc make_stage(root: Path) -> Result[Path, Error] {
  let stage = root / "stage"
  (stage / "bin").mkdir(parents: true)?
  (stage / "bin/cmake").write("cmake")?
  (stage / "bin/cmake").chmod(0o755)?
  (stage / "share").mkdir()?
  (stage / "share/link").symlink(to: Path("../bin/cmake"))?
  Ok(stage)
}

proc extract_package(archive_path: Path, destination: Path) -> Result[Path, Error] {
  let _ = archive.extract(archive_path, destination, .Tar, compression: .Xz)?
  Ok(destination)
}

proc debris_list(store: Path, prefix: Str) -> Result[List[Str], Error] {
  var names: List[Str] = []
  for child in fs.children(store)? {
    if child.name.starts_with(prefix) {
      names += [child.name]
    }
  }
  Ok(names)
}

proc test_phase_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let fields = match context {
    value is Map[Any] => value,
    else => { fail "invalid phase test context" }
  }
  let mode = match fields.get("mode") ?? null { text is Str => text, else => "ok" }
  let counter_path = Path(fields.get("counter")?.require(Str)?)
  let previous = match counter_path.read_text() {
    Ok(text) => text.trim().parse_int() ?? 0,
    Err(_) => 0
  }
  let count = previous + 1
  counter_path.write(f"{count}")?
  if mode == "fail" {
    (directory / "partial").write("half")?
    fail "interrupted"
  }
  (directory / "output").write(f"{count}")?
  Ok(())
}

proc test_qualify_action(tree: Path, context: Any) -> Result[Any, Error] {
  let fields = match context {
    value is Map[Any] => value,
    else => { fail "invalid qualify test context" }
  }
  let mode = match fields.get("mode") ?? null { text is Str => text, else => "seed" }
  if mode == "fail" {
    fail "qualification failed"
  }
  var results: Map[Any] = {}
  if mode == "empty" {
    return Ok(results)
  }
  if mode == "corrupt" {
    (tree / "usr/bin/cmake").write("modified")?
    results = results.set("basic", "passed")
    return Ok(results)
  }
  if mode == "refresh" {
    results = results.set("basic", "passed")
    results = results.set("projects", "passed")
    return Ok(results)
  }
  if mode == "budget" {
    let limits = fields.get("limits")?.require(Map[Any])?
    let sizes = benchmark_lib.check_size(limits, "example", tree, tree.parent() / "artifact.tar.xz")?
    var any_sizes: Map[Any] = {}
    for entry in sizes {
      any_sizes = any_sizes.set(entry.key, entry.value)
    }
    return Ok(any_sizes)
  }
  results = results.set("basic", "passed")
  Ok(results)
}

test phase_cache_reuses_and_invalidates_records { |ctx|
  let scratch = support.scratch(ctx, "phases")?
  let cache = phases_lib.PhaseCache(root: scratch / "phases")
  let counter = scratch / "counter"
  counter.write("0")?
  var context: Map[Any] = {}
  context = context.set("mode", "ok")
  context = context.set("counter", counter.display())
  let action: phases_lib.PhaseAction = test_phase_action
  var inputs: Map[Str] = {}
  inputs = inputs.set("source", support.repeated("a", 64))
  let first = phases_lib.phase_run(cache, "configure", inputs, context, action)?
  assert !first.reused, "first run"
  let second = phases_lib.phase_run(cache, "configure", inputs, context, action)?
  assert second.reused and second.fingerprint == first.fingerprint, "reuse"
  assert (first.directory / "output").read_text()? == "1", "first output"
  var changed_inputs: Map[Str] = {}
  changed_inputs = changed_inputs.set("source", support.repeated("b", 64))
  let changed = phases_lib.phase_run(cache, "configure", changed_inputs, context, action)?
  assert !changed.reused and changed.fingerprint != first.fingerprint, "fingerprint change"
  assert (changed.directory / "output").read_text()? == "2", "second output"
  (changed.directory / "output").write("tampered")?
  let tampered = phases_lib.phase_run(cache, "configure", changed_inputs, context, action)?
  assert !tampered.reused, "tampered output"
  (tampered.directory / "phase.json").write(bytes.from_ints([255])?)?
  let recovered = phases_lib.phase_run(cache, "configure", changed_inputs, context, action)?
  assert !recovered.reused and recovered.fingerprint == changed.fingerprint, "invalid UTF-8 record"
  (recovered.directory / "phase.json").write("{")?
  let malformed = phases_lib.phase_run(cache, "configure", changed_inputs, context, action)?
  assert !malformed.reused, "malformed record"
  var record = common.read_json(malformed.directory / "phase.json")?.require(Map[Any])?
  record = record.set("schema_version", 2)
  common.write_json_sorted(malformed.directory / "phase.json", record)?
  let wrong_version = phases_lib.phase_run(cache, "configure", changed_inputs, context, action)?
  assert !wrong_version.reused, "wrong schema version"
  let reused_again = phases_lib.phase_run(cache, "configure", changed_inputs, context, action)?
  assert reused_again.reused, "completed phase reuse"
  assert !common.exists(reused_again.directory / "state.json"), "state removed"
}

test phase_cache_rejects_invalid_names_and_digests { |ctx|
  let scratch = support.scratch(ctx, "phase-invalid")?
  let cache = phases_lib.PhaseCache(root: scratch / "phases")
  var inputs: Map[Str] = {}
  inputs = inputs.set("source", support.repeated("a", 64))
  for name in ["", "nested/build", ".staging"] {
    match phases_lib.phase_fingerprint(cache, name, inputs) {
      Ok(_) => test.fail(f"invalid phase name accepted: {name}"),
      Err(failure) => assert "invalid phase name" in failure.message, failure.message
    }
  }
  for digest in ["latest", support.repeated("A", 64), support.repeated("g", 64), support.repeated("a", 64) + "a"] {
    var bad: Map[Str] = {}
    bad = bad.set("source", digest)
    match phases_lib.phase_fingerprint(cache, "build", bad) {
      Ok(_) => test.fail(f"invalid digest accepted: {digest}"),
      Err(failure) => assert "sha256 digest" in failure.message, failure.message
    }
  }
  match phases_lib.phase_fingerprint(cache, "build", {}) {
    Ok(_) => test.fail("empty inputs accepted"),
    Err(failure) => assert "at least one input" in failure.message, failure.message
  }
}

test phase_interruption_is_recorded_and_never_complete { |ctx|
  let scratch = support.scratch(ctx, "phase-interrupt")?
  let cache = phases_lib.PhaseCache(root: scratch / "phases")
  var inputs: Map[Str] = {}
  inputs = inputs.set("source", support.repeated("a", 64))
  let counter = scratch / "interrupt-counter"
  counter.write("0")?
  var failing_context: Map[Any] = {}
  failing_context = failing_context.set("mode", "fail")
  failing_context = failing_context.set("counter", counter.display())
  let failing: phases_lib.PhaseAction = test_phase_action
  match phases_lib.phase_run(cache, "build", inputs, failing_context, failing) {
    Ok(_) => test.fail("failed phase reported success"),
    Err(failure) => assert failure.message == "interrupted", failure.message
  }
  let directory = cache.root / "build"
  let state = common.read_json(directory / "state.json")?.require(Map[Any])?
  assert state.get("status")?.require(Str)? == "interrupted", "interrupted state"
  assert !common.exists(directory / "phase.json"), "interrupted phase wrote a record"
  var succeeding_context: Map[Any] = {}
  succeeding_context = succeeding_context.set("mode", "ok")
  succeeding_context = succeeding_context.set("counter", counter.display())
  let succeeding: phases_lib.PhaseAction = test_phase_action
  let result = phases_lib.phase_run(cache, "build", inputs, succeeding_context, succeeding)?
  assert !result.reused, "retry after interruption"
  assert !common.exists(result.directory / "partial"), "partial output remains"
  assert !common.exists(result.directory / "state.json"), "state remains"
  let record = common.read_json(result.directory / "phase.json")?.require(Map[Any])?
  assert record.get("phase")?.require(Str)? == "build", "record phase"
  assert record.get("inputs")?.require(Map[Any])?.get("source")?.require(Str)? == inputs.get("source")?.require(Str)?, "record inputs"
}

test package_archive_is_deterministic_and_inspected { |ctx|
  let scratch = support.scratch(ctx, "package")?
  let stage = make_stage(scratch)?
  let first = scratch / "first.tar.xz"
  let second = scratch / "second.tar.xz"
  var metadata: Map[Any] = {}
  metadata = metadata.set("target", "example")
  var features: Map[Any] = {}
  features = features.set("b", false)
  features = features.set("a", true)
  metadata = metadata.set("features", features)
  package_lib.create(stage, first, metadata, 1234567890)?
  (stage / "bin/cmake").chmod(0o777)?
  var reordered: Map[Any] = {}
  reordered = reordered.set("target", "example")
  var reversed_features: Map[Any] = {}
  reversed_features = reversed_features.set("a", true)
  reversed_features = reversed_features.set("b", false)
  reordered = reordered.set("features", reversed_features)
  package_lib.create(stage, second, reordered, 1234567890)?
  assert common.sha256_file(first)? == common.sha256_file(second)?, "deterministic bytes"
  let entries = archive.list(first, .Tar, compression: .Xz)? |> collect()
  var names: List[Str] = []
  for entry in entries {
    names += [entry.path.display()]
    assert (entry.uid ?? -1) == 0 and (entry.gid ?? -1) == 0, "owner"
    assert (entry.modified ?? -1) == 1234567890, "mtime"
  }
  let sorted = names |> sort |> collect()
  assert common.json_same(names, sorted), "member order"
  var found_mode = false
  for entry in entries {
    if entry.path.display() == "usr/bin/cmake" {
      assert (entry.mode ?? 0) == 0o755, "executable mode"
      found_mode = true
    }
  }
  assert found_mode, "executable member"
  let artifact = package_lib.inspect_package(first)?
  assert artifact.get("target")?.require(Str)? == "example", "target metadata"
  let files = artifact.get("files")?.require(Map[Any])?
  let cmake_sha = common.sha256_file(stage / "bin/cmake")?
  assert files.get("usr/bin/cmake")?.require(Map[Any])?.get("sha256")?.require(Str)? == cmake_sha, "inventory hash"
  assert files.get("usr/share/link")?.require(Map[Any])?.get("target")?.require(Str)? == "../bin/cmake", "inventory link"
  assert !("usr/share/doc/cmake-build/artifact.json" in files), "artifact not inventoried"
  let extracted = extract_package(first, scratch / "extracted")?
  let manifest = extracted / "usr/share/doc/cmake-build/artifact.json"
  let decoded = json.decode(manifest.read_text()?)?.require(Map[Any])?
  assert manifest.read_text()? == json.encode(decoded, pretty: true)? + "\n", "artifact formatting"
}

test package_preserves_nested_links_and_refuses_unsafe_stage { |ctx|
  let scratch = support.scratch(ctx, "package-links")?
  let stage = make_stage(scratch)?
  (stage / "share/component/deep").mkdir(parents: true)?
  (stage / "share/configuration").write("fixture config")?
  (stage / "share/default").symlink(to: Path("component/deep/../../configuration"))?
  let destination = scratch / "cmake.tar.xz"
  package_lib.create(stage, destination, {}, 0)?
  let _ = package_lib.inspect_package(destination)?
  let entries = archive.list(destination, .Tar, compression: .Xz)? |> collect()
  var link_target = ""
  for entry in entries {
    if entry.path.display() == "usr/share/default" {
      link_target = entry.link_name?.display() ?? ""
    }
  }
  assert link_target == "component/deep/../../configuration", link_target
  assert (stage / "share/default").read_text()? == "fixture config", "link source content"

  let escaping = make_stage(support.scratch(ctx, "package-escape")?)?
  (escaping / "share/escape").symlink(to: Path("../../../outside"))?
  match package_lib.create(escaping, scratch / "invalid.tar.xz", {}, 0) {
    Ok(_) => test.fail("escaping symlink accepted"),
    Err(failure) => assert "escaping symlink usr/share/escape" in failure.message, failure.message
  }
  assert !common.exists(scratch / "invalid.tar.xz"), "failed package left archive"

  let special = make_stage(support.scratch(ctx, "package-special")?)?
  let fifo_path = special / "share/pipe"
  let made = common.run_capture(["mkfifo", fifo_path.display()])?
  assert made.code == 0, made.stderr
  match package_lib.create(special, scratch / "special.tar.xz", {}, 0) {
    Ok(_) => test.fail("special file accepted"),
    Err(failure) => assert "unsupported file type: usr/share/pipe" in failure.message, failure.message
  }
  assert !common.exists(scratch / "special.tar.xz"), "special package left archive"

  let alias_root = support.scratch(ctx, "package-alias")?
  let alias = alias_root / "alias"
  alias.symlink(to: stage)?
  match package_lib.create(alias, scratch / "alias.tar.xz", {}, 0) {
    Ok(_) => test.fail("symlink staging directory accepted"),
    Err(failure) => assert "staging directory is missing or a symlink" in failure.message, failure.message
  }
  var self_inventory: Map[Any] = {}
  self_inventory = self_inventory.set("files", {})
  match package_lib.create(stage, scratch / "inventory.tar.xz", self_inventory, 0) {
    Ok(_) => test.fail("metadata file inventory accepted"),
    Err(failure) => assert "metadata must not supply its own file inventory" in failure.message, failure.message
  }
}

test package_inspection_rejects_tampering_and_bad_members { |ctx|
  let scratch = support.scratch(ctx, "package-inspect")?
  let stage = make_stage(scratch)?
  let original = scratch / "original.tar.xz"
  package_lib.create(stage, original, {}, 0)?
  let plain = scratch / "plain.tar"
  let _ = archive.create(plain, stage, [Path("bin"), Path("share")], .Tar, compression: .Plain)?
  match package_lib.inspect_package(plain) {
    Ok(_) => test.fail("plain tar package accepted"),
    Err(failure) => assert "invalid package" in failure.message, failure.message
  }
  let outside_root = scratch / "outside-root"
  let _ = extract_package(original, outside_root)?
  (outside_root / "README").write("extra")?
  let root_changed = scratch / "root-changed.tar.xz"
  let _ = release_assets.create_archive(outside_root, root_changed, 0)?
  match package_lib.inspect_package(root_changed) {
    Ok(_) => test.fail("archive member outside usr accepted"),
    Err(failure) => assert "invalid or duplicate archive member: README" in failure.message, failure.message
  }
  let payload_changed = scratch / "payload-changed"
  let _ = extract_package(original, payload_changed)?
  (payload_changed / "usr/bin/cmake").write("cmakE")?
  let payload_archive = scratch / "payload-changed.tar.xz"
  let _ = release_assets.create_archive(payload_changed, payload_archive, 0)?
  match package_lib.inspect_package(payload_archive) {
    Ok(_) => test.fail("payload change accepted"),
    Err(failure) => assert "package inventory does not match its contents" in failure.message, failure.message
  }
  let malformed = scratch / "malformed"
  let _ = extract_package(original, malformed)?
  (malformed / "usr/share/doc/cmake-build/artifact.json").write("{")?
  let malformed_archive = scratch / "malformed.tar.xz"
  let _ = release_assets.create_archive(malformed, malformed_archive, 0)?
  match package_lib.inspect_package(malformed_archive) {
    Ok(_) => test.fail("malformed artifact accepted"),
    Err(failure) => assert "invalid package" in failure.message, failure.message
  }
  let repo = support.repo_root()?
  let fixtures = repo / "tests/fixtures/inputs"
  for item in [
    {name: "package-duplicate.tar.xz", message: "invalid or duplicate archive member: usr/bin/cmake"},
    {name: "package-parent.tar.xz", message: "invalid or duplicate archive member: usr/share/../README"},
    {name: "package-outside.tar.xz", message: "invalid or duplicate archive member: README"},
    {name: "package-empty-link.tar.xz", message: "link"},
  ] {
    match package_lib.inspect_package(fixtures / item.name) {
      Ok(_) => test.fail(f"invalid package accepted: {item.name}"),
      Err(failure) => assert item.message in failure.message, f"{item.name}: {failure.message}"
    }
  }
}

test generation_qualification_activates_and_preserves_on_failure { |ctx|
  let scratch = support.scratch(ctx, "generations")?
  let stage = make_stage(scratch)?
  let archive_file = scratch / "artifact.tar.xz"
  package_lib.create(stage, archive_file, {}, 1)?
  let store = scratch / "generations"
  let digest = common.sha256_file(archive_file)?
  let seed_action: phases_lib.QualifyAction = test_qualify_action
  var seed_context: Map[Any] = {}
  seed_context = seed_context.set("mode", "seed")
  let generation = phases_lib.qualify_generation(store, archive_file, digest, seed_context, seed_action)?
  let results = common.read_json(generation / "results.json")?.require(Map[Any])?
  assert results.get("archive_sha256")?.require(Str)? == digest, "archive digest"
  assert support.file_sha256(store / "active/usr/bin/cmake")? == support.file_sha256(stage / "bin/cmake")?, "active generation"

  (stage / "bin/cmake").write("second")?
  package_lib.create(stage, archive_file, {}, 1)?
  let second_digest = common.sha256_file(archive_file)?
  let failing: phases_lib.QualifyAction = test_qualify_action
  var failing_context: Map[Any] = {}
  failing_context = failing_context.set("mode", "fail")
  match phases_lib.qualify_generation(store, archive_file, second_digest, failing_context, failing) {
    Ok(_) => test.fail("failed qualification succeeded"),
    Err(failure) => assert failure.message == "qualification failed", failure.message
  }
  assert (store / "active/usr/bin/cmake").read_text()? == "cmake", "active preserved after failure"
  let empty: phases_lib.QualifyAction = test_qualify_action
  var empty_context: Map[Any] = {}
  empty_context = empty_context.set("mode", "empty")
  match phases_lib.qualify_generation(store, archive_file, second_digest, empty_context, empty) {
    Ok(_) => test.fail("empty qualification result accepted"),
    Err(failure) => assert "qualification produced no results" in failure.message, failure.message
  }
  assert (store / "active/usr/bin/cmake").read_text()? == "cmake", "active preserved after empty"
  let corrupt: phases_lib.QualifyAction = test_qualify_action
  var corrupt_context: Map[Any] = {}
  corrupt_context = corrupt_context.set("mode", "corrupt")
  match phases_lib.qualify_generation(store, archive_file, second_digest, corrupt_context, corrupt) {
    Ok(_) => test.fail("qualification modification accepted"),
    Err(failure) => assert "qualification changed the candidate" in failure.message, failure.message
  }
  assert (store / "active/usr/bin/cmake").read_text()? == "cmake", "active preserved after modification"
  let second_generation = phases_lib.qualify_generation(store, archive_file, second_digest, seed_context, seed_action)?
  assert second_generation != generation, "second generation directory"
  assert (store / "active/usr/bin/cmake").read_text()? == "second", "active switched"
  let refreshed: phases_lib.QualifyAction = test_qualify_action
  var refreshed_context: Map[Any] = {}
  refreshed_context = refreshed_context.set("mode", "refresh")
  let same = phases_lib.qualify_generation(store, archive_file, second_digest, refreshed_context, refreshed)?
  assert same == second_generation, "same generation reused"
  let updated = common.read_json(same / "results.json")?.require(Map[Any])?
  let qualification = updated.get("qualification")?.require(Map[Any])?
  assert qualification.get("projects")?.require(Str)? == "passed", "results refreshed"
  let debris = debris_list(store, ".candidate-")?
  assert debris.len() == 0, "candidate debris remains"
  archive_file.write(bytes.concat([archive_file.read_bytes()?, bytes.from_text("tampered")]))?
  match phases_lib.qualify_generation(store, archive_file, second_digest, seed_context, seed_action) {
    Ok(_) => test.fail("tampered archive accepted"),
    Err(failure) => assert "archive digest does not match the candidate" in failure.message, failure.message
  }
  assert (store / "active/usr/bin/cmake").read_text()? == "second", "active preserved after tamper"
  let inconsistent = common.read_json(second_generation / "results.json")?.require(Map[Any])?
  assert inconsistent.get("archive_size")?.require(Int)? > 0, "archive size recorded"
  let tree_file = second_generation / "tree/usr/bin/cmake"
  tree_file.write("changed after activation")?
  match phases_lib.qualify_generation(store, archive_file, second_digest, seed_context, seed_action) {
    Ok(_) => test.fail("inconsistent generation accepted"),
    Err(failure) => assert "archive digest" in failure.message or "existing generation is inconsistent" in failure.message, failure.message
  }
}

test packages_over_budget_do_not_replace_active_generation { |ctx|
  let scratch = support.scratch(ctx, "generations-budget")?
  let stage = make_stage(scratch)?
  let archive_file = scratch / "artifact.tar.xz"
  package_lib.create(stage, archive_file, {}, 1)?
  let store = scratch / "generations"
  let digest = common.sha256_file(archive_file)?
  let seed: phases_lib.QualifyAction = test_qualify_action
  var seed_context: Map[Any] = {}
  seed_context = seed_context.set("mode", "seed")
  let _ = phases_lib.qualify_generation(store, archive_file, digest, seed_context, seed)?
  (stage / "bin/cmake").write("too large")?
  package_lib.create(stage, archive_file, {}, 1)?
  let size = fs.stat(archive_file, follow_symlinks: true)?.size
  var limits: Map[Any] = {}
  var target_limits: Map[Any] = {}
  var metrics: Map[Any] = {}
  for pair in [
    {name: "executable_bytes", value: 5},
    {name: "unpacked_bytes", value: 10},
    {name: "archive_bytes", value: size},
  ] {
    var metric: Map[Any] = {}
    metric = metric.set("value", pair.value)
    metric = metric.set("allowed_regression", 0)
    metrics = metrics.set(pair.name, metric)
  }
  target_limits = target_limits.set("metrics", metrics)
  limits = limits.set("targets", {})
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set("example", target_limits)
  limits = limits.set("targets", targets_map)
  let check: phases_lib.QualifyAction = test_qualify_action
  var check_context: Map[Any] = {}
  check_context = check_context.set("mode", "budget")
  check_context = check_context.set("limits", limits)
  match phases_lib.qualify_generation(store, archive_file, common.sha256_file(archive_file)?, check_context, check) {
    Ok(_) => test.fail("over-budget candidate activated"),
    Err(failure) => assert "size budget exceeded" in failure.message, failure.message
  }
  assert (store / "active/usr/bin/cmake").read_text()? == "cmake", "active preserved"
}

test reproduce_tree_comparison_reports_every_difference { |ctx|
  let scratch = support.scratch(ctx, "reproduce")?
  let first = scratch / "first"
  let second = scratch / "second"
  first.mkdir()?
  second.mkdir()?
  (first / "a-without-second").write("")?
  (second / "b-without-first").write("")?
  let made = common.run_capture(["mkfifo", (first / "channel").display()])?
  assert made.code == 0, made.stderr
  let made_second = common.run_capture(["mkfifo", (second / "channel").display()])?
  assert made_second.code == 0, made_second.stderr
  (first / "content").write("first")?
  (second / "content").write("second")?
  (first / "mode").write("same")?
  (second / "mode").write("same")?
  (first / "mode").chmod(0o644)?
  (second / "mode").chmod(0o755)?
  (first / "link").symlink(to: Path("content"))?
  (second / "link").symlink(to: Path("mode"))?
  (first / "kind").mkdir()?
  (second / "kind").write("file")?
  let differences = reproduce_lib.compare_trees(first, second)?
  let expected = [
    "a-without-second: missing from second build",
    "b-without-first: missing from first build",
    "channel: unsupported file type",
    "content: content differs",
    "kind: type differs",
    "link: symlink target differs",
    "mode: mode differs",
  ]
  assert common.json_same(differences, expected), json.encode(differences)?
  (first / "channel").remove()?
  (second / "channel").remove()?
  assert reproduce_lib.compare_trees(first, first)?.len() == 0, "same tree"
}

test license_closure_and_distribution_staging { |ctx|
  let scratch = support.scratch(ctx, "licenses")?
  let licenses = scratch / "licenses"
  for pair in [{group: "rustls", name: "tls-1.0.0"}, {group: "rust-std", name: "std-0.0.0"}, {group: "rust-std", name: "empty-0.1.0"}] {
    let folder = licenses / pair.group / pair.name
    folder.mkdir(parents: true)?
    if pair.name != "empty-0.1.0" {
      (folder / "LICENSE").write("terms")?
    }
  }
  cmake_lib.verify_license_closure("tls v1.0.0\n", "std v0.0.0\n", licenses)?
  match cmake_lib.verify_license_closure("tls v1.0.0\nnew-dependency v2.0.0\n", "std v0.0.0\n", licenses) {
    Ok(_) => test.fail("new dependency without license accepted"),
    Err(failure) => assert "new-dependency-2.0.0" in failure.message, failure.message
  }
  for pair in [
    {rustls: "invalid dependency\n", std: "std v0.0.0\n", message: "invalid rustls dependency entry: invalid dependency"},
    {rustls: "tls v1.0.0\n", std: "sample-crate 1.2.3\n", message: "invalid rust-std dependency entry: sample-crate 1.2.3"},
    {rustls: "", std: "std v0.0.0\n", message: "rustls dependency closure is empty"},
    {rustls: "tls v1.0.0\n", std: "", message: "rust-std dependency closure is empty"},
    {rustls: "tls v1.0.0\n", std: "empty v0.1.0\n", message: "rust-std dependency lacks license texts: empty-0.1.0"},
  ] {
    match cmake_lib.verify_license_closure(pair.rustls, pair.std, licenses) {
      Ok(_) => test.fail(f"invalid license closure accepted: {pair.message}"),
      Err(failure) => assert pair.message in failure.message, failure.message
    }
  }
  let outside = scratch / "outside"
  outside.mkdir()?
  (outside / "LICENSE").write("terms")?
  let escaped = scratch / "escaped"
  (escaped / "rustls").mkdir(parents: true)?
  (escaped / "rustls/tls-1.0.0").symlink(to: outside)?
  (escaped / "rust-std/std-0.0.0").mkdir(parents: true)?
  (escaped / "rust-std/std-0.0.0/LICENSE").write("terms")?
  match cmake_lib.verify_license_closure("tls v1.0.0\n", "std v0.0.0\n", escaped) {
    Ok(_) => test.fail("escaping license link accepted"),
    Err(failure) => assert "tls-1.0.0" in failure.message, failure.message
  }

  for missing in ["cmake", "ctest", "cpack"] {
    let phase = scratch / f"phase-{missing}"
    (phase / "build/bin").mkdir(parents: true)?
    for name in ["cmake", "ctest", "cpack"] {
      if name != missing {
        (phase / "build/bin" / name).write(name)?
      }
    }
    match package_lib.stage(phase, scratch / f"out-{missing}", "target", "4.4.5", licenses, scratch / "NOTICE") {
      Ok(_) => test.fail(f"missing {missing} executable accepted"),
      Err(failure) => assert failure.message == f"built {missing} executable is missing", failure.message
    }
  }

  let phase = scratch / "stage-phase"
  (phase / "build/bin").mkdir(parents: true)?
  for name in ["cmake", "ctest", "cpack"] {
    let executable = phase / "build/bin" / name
    executable.write(name)?
    executable.chmod(0o751)?
  }
  let source = phase / "source"
  for name in ["Help", "Modules", "Templates"] {
    (source / name / "nested").mkdir(parents: true)?
    (source / name / "nested/resource").write(name)?
    (source / name / "entry").symlink(to: Path("nested/resource"))?
  }
  (source / "LICENSE.rst").write("LICENSE.rst")?
  (source / "CONTRIBUTORS.rst").write("CONTRIBUTORS.rst")?
  let stage_licenses = scratch / "stage-licenses"
  (stage_licenses / "library/LICENSE").parent().mkdir(parents: true)?
  (stage_licenses / "library/LICENSE").write("license terms")?
  (stage_licenses / "library/COPYING").symlink(to: Path("LICENSE"))?
  let notice = scratch / "NOTICE"
  notice.write("third-party notice")?
  let output = scratch / "stage-output"
  output.mkdir()?
  package_lib.stage(phase, output, "target", "4.4.5", stage_licenses, notice)?
  for name in ["cmake", "ctest", "cpack"] {
    let executable = output / "bin" / name
    assert executable.read_text()? == name, f"{name} content"
    let info = fs.stat(executable, follow_symlinks: true)?
    assert info.mode.bit_and(0o777) == 0o751, f"{name} mode"
  }
  let top_children: List[Str] = [child.name for child in fs.children(output)?]
  assert common.json_same(top_children |> sort |> collect(), ["bin", "share"]), "top layout"
  let share_children: List[Str] = [child.name for child in fs.children(output / "share")?]
  assert common.json_same(share_children |> sort |> collect(), ["cmake", "cmake-4.4", "doc"]), "share layout"
  assert (output / "share/cmake").readlink()?.display() == "cmake-4.4", "resource link"
  for name in ["Help", "Modules", "Templates"] {
    let resource = output / "share/cmake-4.4" / name
    assert (resource / "entry").readlink()?.display() == "nested/resource", f"{name} link"
    assert (resource / "entry").read_text()? == name, f"{name} content"
  }
  let docs = output / "share/doc/cmake-build"
  let docs_children: List[Str] = [child.name for child in fs.children(docs)?]
  assert common.json_same(docs_children |> sort |> collect(), ["CONTRIBUTORS.rst", "LICENSE.rst", "NOTICE", "artifact.json", "licenses"]), "doc layout"
  assert (docs / "LICENSE.rst").read_text()? == "LICENSE.rst", "license copy"
  assert (docs / "NOTICE").read_text()? == "third-party notice", "notice copy"
  assert (docs / "licenses/library/LICENSE").read_text()? == "license terms", "license tree"
  assert (docs / "licenses/library/COPYING").readlink()?.display() == "LICENSE", "license link"
  let expected_artifact = "{\n  \"cmake_version\": \"4.4.5\",\n  \"qualification\": \"pending\",\n  \"target\": \"target\"\n}\n"
  assert (docs / "artifact.json").read_text()? == expected_artifact, (docs / "artifact.json").read_text()?
}

test recorded_digest_refuses_records_without_one {
  var record: Map[Any] = {}
  record = record.set("output_digest", support.repeated("a", 64))
  assert phases_lib.recorded_digest(record)? == support.repeated("a", 64), "recorded digest"
  for broken in [{schema: 1}.require(Map[Any])?, {output_digest: ""}.require(Map[Any])?, {output_digest: 7}.require(Map[Any])?] {
    match phases_lib.recorded_digest(broken) {
      Ok(_) => test.fail("a record without a digest was accepted"),
      Err(failure) => assert failure.message == "phase record lacks an output digest", failure.message
    }
  }
}
