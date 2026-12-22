##! Qualification report sections, JUnit parsing, baseline failures and preflight refusals.

use archive
use common
use inputs_lib
use package_lib
use phases_lib
use qualify_lib
use support
use targets_lib

proc project_extract_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let fields = match context {
    value is Map[Any] => value,
    else => { fail "invalid project extraction context" }
  }
  let source = fields.get("source")?.require(Str)?
  let _ = inputs_lib.safe_extract(Path(source), directory / "source")?
  Ok(())
}

test report_section_replacement_and_junit_parsing { |ctx|
  let scratch = support.scratch(ctx, "qualify")?
  let report = scratch / "docs/qualification.md"
  report.parent().mkdir(parents: true)?
  let marker = "## Latest automated parity differences: example"
  let original = f"# Qualification\n\n{marker}\n\nstale results\n\n## Other scope\n\nkeep\n"
  report.write(original)?
  qualify_lib.write_section(scratch, marker, "fresh results")?
  assert report.read_text()? == f"# Qualification\n\n{marker}\n\nfresh results\n\n## Other scope\n\nkeep\n", report.read_text()?
  qualify_lib.write_section(scratch, "## Latest upstream subset: test", "line one\n\nline two")?
  let updated = report.read_text()?
  assert "## Latest upstream subset: test\n\nline one\n\nline two" in updated, updated
  assert "## Other scope\n\nkeep" in updated, updated
  let debris = fs.children(scratch / ".work/tmp")? |> collect()
  assert debris.len() == 0, "report scratch remains"

  let valid = "<testsuite><testcase name=\"one\" status=\"run\"/><testcase name=\"two &amp; three\" status=\"fail\"/></testsuite>"
  let cases = qualify_lib.parse_junit(valid)?
  assert cases.get("one")?.require(Str)? == "run", "run case"
  assert cases.get("two & three")?.require(Str)? == "fail", "failed case unescaped"
  for invalid in [
    "<testsuite></testsuite>",
    "<testcase name=\"one\" status=\"run\"/><testcase name=\"one\" status=\"run\"/>",
    "<testcase name=\"one\" status=\"skip\"/>",
    "<testcase status=\"run\"/>",
    "<testcase name=\"one\"/>",
  ] {
    match qualify_lib.parse_junit(invalid) {
      Ok(_) => test.fail(f"invalid JUnit accepted: {invalid}"),
      Err(failure) => assert "upstream report" in failure.message, failure.message
    }
  }
  var baseline: Map[Any] = {}
  baseline = baseline.set("two", "fail")
  qualify_lib.check_baseline_failures(["two"], baseline)?
  qualify_lib.check_baseline_failures([], {})?
  match qualify_lib.check_baseline_failures(["two", "extra"], baseline) {
    Ok(_) => test.fail("candidate-only failure accepted"),
    Err(failure) => assert "candidate-only upstream failures: extra" in failure.message, failure.message
  }
}

test qualification_preflight_refusals_before_docker { |ctx|
  let scratch = support.scratch(ctx, "qualify-refusals")?
  let target = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  let phase = scratch / "candidate"
  (phase / "bin").mkdir(parents: true)?
  (phase / "bin/cmake").write("candidate")?
  (scratch / "docs").mkdir()?
  (scratch / "docs/qualification.md").write("# Qualification\n")?
  (scratch / "scripts").mkdir()?
  (scratch / "scripts/qualify_lib.xsh").write("# fixture\n")?
  (scratch / ".work/tmp").mkdir(parents: true)?
  (scratch / "tests/acceptance/network").mkdir(parents: true)?
  (scratch / "sources.lock.json").write("{\"schema_version\":1,\"inputs\":[]}")?
  (scratch / "bootstrap.lock.json").write((support.repo_root()? / "bootstrap.lock.json").read_text()?)?
  match qualify_lib.projects_qualify(scratch, phase, "fixture-image", target) {
    Ok(_) => test.fail("missing project source accepted"),
    Err(failure) => assert "project source fmt-source is missing from the lock" in failure.message, failure.message
  }
  match qualify_lib.network_qualify(scratch, phase, "fixture-image", target) {
    Ok(_) => test.fail("missing network input accepted"),
    Err(failure) => assert "network qualification inputs are missing from the lock" in failure.message, failure.message
  }
  match qualify_lib.parity_qualify(scratch, phase, "fixture-image", target) {
    Ok(_) => test.fail("missing reference accepted"),
    Err(failure) => assert failure.message == "reference CMake is missing from the source lock", failure.message
  }
  let reference_source = scratch / "reference-source.tar.gz"
  let ref_root = support.scratch(ctx, "reference-source")?
  let archive_root = scratch / "ref-archive"
  (archive_root / "one").mkdir(parents: true)?
  (archive_root / "two").mkdir(parents: true)?
  let tar_archive = scratch / "reference.tar.gz"
  let _ = archive.create(tar_archive, archive_root, [Path("one"), Path("two")], .Tar, compression: .Gzip)?
  let digest = common.sha256_file(tar_archive)?
  let size = fs.stat(tar_archive, follow_symlinks: true)?.size
  var entry: Map[Any] = {}
  entry = entry.set("name", "cmake-reference-x86_64")
  entry = entry.set("version", "1")
  entry = entry.set("role", "reference")
  entry = entry.set("target", target.triple)
  entry = entry.set("url", "https://example.invalid/reference.tar.gz")
  entry = entry.set("sha256", digest)
  entry = entry.set("size", size)
  var entries: List[Any] = [entry]
  var document: Map[Any] = {}
  document = document.set("schema_version", 1)
  document = document.set("inputs", entries)
  common.write_json_sorted(scratch / "sources.lock.json", document)?
  let cache = inputs_lib.Cache(root: scratch / ".work/cache", offline: true)
  let source_item = inputs_lib.load_sources(scratch / "sources.lock.json")?[0]
  let _ = inputs_lib.cache_store(cache, tar_archive, source_item)?
  (scratch / "bootstrap.lock.json").write((support.repo_root()? / "bootstrap.lock.json").read_text()?)?
  match qualify_lib.parity_qualify(scratch, phase, "fixture-image", target) {
    Ok(_) => test.fail("invalid reference layout accepted"),
    Err(failure) => assert "reference CMake archive has an invalid layout" in failure.message, failure.message
  }
  let debris = fs.children(scratch / ".work/tmp")? |> collect()
  assert debris.len() == 0, "failed qualification left scratch"
  let _ = reference_source
  let _ = ref_root
}

test project_extraction_phase_and_run_execution { |ctx|
  let scratch = support.scratch(ctx, "extract-phase")?
  let source = scratch / "source.tar.gz"
  let root = scratch / "root"
  (root / "pkg/bin").mkdir(parents: true)?
  (root / "pkg/bin/tool").write("tool")?
  let _ = archive.create(source, root, [Path("pkg")], .Tar, compression: .Gzip)?
  let phases = scratch / "phases"
  let cache = phases_lib.PhaseCache(root: phases)
  var context: Map[Any] = {}
  context = context.set("source", source.display())
  var inputs: Map[Str] = {}
  inputs = inputs.set("source", common.sha256_file(source)?)
  let action: phases_lib.PhaseAction = project_extract_action
  let result = phases_lib.phase_run(cache, "project-test", inputs, context, action)?
  assert (result.directory / "source/pkg/bin/tool").read_text()? == "tool", "project extraction"
}

test package_projects_retain_reference_sources {
  let repo = support.repo_root()?
  let lock = inputs_lib.load_sources(repo / "sources.lock.json")?
  var names: List[Str] = []
  for item in lock { names += [item.name] }
  for required in ["cmake-reference-x86_64", "cmake-reference-aarch64", "fmt-source", "zstd-source", "libjpeg-turbo-source", "llvm-project-source"] {
    assert required in names, required
  }
  let _ = package_lib.ARTIFACT
}
