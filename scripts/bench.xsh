##! Tiered benchmark workload selection and execution.

use benchmark_lib
use common
use targets_lib
use time

let root = common.root()?

proc parse(arguments: List[Str]) -> Result[Map[Any], Error] {
  var result: Map[Any] = {}
  result = result.set("tier", "full")
  result = result.set("workload", [])
  result = result.set("area", [])
  result = result.set("skip", [])
  result = result.set("target", null)
  result = result.set("check", false)
  result = result.set("list", false)
  result = result.set("dry_run", false)
  var index = 0
  while index < arguments.len() {
    let argument = arguments[index]
    if argument == "--list" { result = result.set("list", true); index += 1 } else if argument == "--check" { result = result.set("check", true); index += 1 } else if argument == "--dry-run" { result = result.set("dry_run", true); index += 1 } else if argument == "--tier" or argument == "--workload" or argument == "--area" or argument == "--skip" or argument == "--target" {
      if index + 1 >= arguments.len() {
        fail f"argument {argument}: expected one argument"
      }
      let value = arguments[index + 1]
      if argument == "--tier" { result = result.set("tier", value) } else if argument == "--target" { result = result.set("target", value) } else {
        let key = argument.byte_slice(2)
        var items: List[Any] = match result.get(key) ?? null { list_value is List[Any] => list_value, else => [] }
        items += [value]
        result = result.set(key, items)
      }
      index += 2
    } else {
      fail f"unrecognized arguments: {argument}"
    }
  }
  Ok(result)
}

match parse(args) {
  Ok(options) => {
    let list_only = match options.get("list") ?? null { flag is Bool => flag, else => false }
    if list_only {
      for workload in benchmark_lib.bench_workloads() {
        let command_text = common.shell_join(workload.command)
        print f"{workload.name}: {workload.tier}; area={workload.area}; {workload.purpose}; estimated {workload.cost}; {command_text}"
      }
      exit 0
    }
    let tier = match options.get("tier") ?? null { text is Str => text, else => "full" }
    let names = common.strings(options.get("workload") ?? null)
    let areas = common.strings(options.get("area") ?? null)
    let skips = common.strings(options.get("skip") ?? null)
    let target = match options.get("target") ?? null { text is Str => text, else => null }
    let selection = match benchmark_lib.bench_select(tier, names, areas, skips) {
      Ok(value) => value,
      Err(failure) => { eprint f"error: {failure.message}"; exit 2 }
    }
    for item in selection.excluded {
      print f"excluded {item.name}: {item.reason}"
    }
    var chosen: List[benchmark_lib.BenchWorkload] = []
    for workload in selection.selected {
      var command: List[Str] = workload.command
      if workload.name == "release-matrix" and target != null {
        command += ["--target", target ?? ""]
      }
      print f"{workload.name}: {common.shell_join(command)}"
      chosen += [workload]
    }
    let dry_run = match options.get("dry_run") ?? null { flag is Bool => flag, else => false }
    if dry_run {
      exit 0
    }
    let check = match options.get("check") ?? null { flag is Bool => flag, else => false }
    let failures = benchmark_lib.bench_preflight(chosen, root, target)?
    let host = system.uname()?
    print f"host: {host.sysname} {host.release}; load average: {unix.load_average()?.one}; readiness not established"
    if failures.len() > 0 {
      for failure in failures {
        eprint f"preflight: {failure}"
      }
      exit 1
    }
    print "preflight: selected requirements and coordinator admission passed; later preparation may require additional inputs"
    if check {
      exit 0
    }
    let stamp = f"{time.now()}"
    let results_root = root / ".work/benchmark-results"
    let directory = results_root / f"run-{stamp}"
    directory.mkdir(parents: true)?
    var results: Map[Any] = {}
    var any_failed = false
    for workload in chosen {
      var command: List[Str] = workload.command
      if workload.name == "release-matrix" and target != null {
        command += ["--target", target ?? ""]
      }
      let log = directory / f"{workload.name}.log"
      let started = time.monotonic()?
      let status = common.run_capture(command, cwd: root)?
      log.write(status.stdout + status.stderr)?
      let finished = time.monotonic()?
      if status.code != 0 { any_failed = true }
      if workload.name == "release-matrix" and status.code == 0 {
        let _ = fs.copy_file(root / "docs/performance.md", directory / "performance.md", overwrite: true)?
      }
      var record: Map[Any] = {}
      record = record.set("exit_status", status.code)
      record = record.set("duration_seconds", (finished - started).float() / 1000000000.0)
      record = record.set("timing_validity", if workload.name == "release-matrix" { "inconclusive: host readiness not established" } else { "not a timing measurement" })
      record = record.set("verdict", if workload.name == "release-matrix" { "see coordinator report and budget checks" } else { "completion is not a performance verdict" })
      results = results.set(workload.name, record)
    }
    var summary: Map[Any] = {}
    summary = summary.set("workloads", results)
    summary = summary.set("exclusions", selection.excluded)
    common.write_json_sorted(directory / "summary.json", summary)?
    print f"results: {directory}"
    exit if any_failed { 1 } else { 0 }
  }
  Err(failure) => {
    eprint f"error: {failure.message}"
    exit 2
  }
}
