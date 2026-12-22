##! Benchmark admission, budgets, accounting, reporting and workload selection.

use common
use hashing
use inputs_lib
use locks
use package_lib
use phases_lib
use sandbox_lib
use targets_lib
use time
use toolchain_lib

## The RSS measurement scope written to budgets and evidence.
export const RSS_SCOPE = "cmake-image-v1"

type BudgetEntry = {entry: Map[Any], metrics: Map[Any]}
type MetricPair = {value: Float, allowance: Float}
type MemoryApply = {document: Map[Any], initialized: Bool}
type ProcessMeasurement = {returncode: Int, cpu_seconds: Float, max_rss_kib: Int}
type Exclusion = {name: Str, reason: Str}
type BenchSelection = {selected: List[BenchWorkload], excluded: List[Exclusion]}

proc map_of_value(value: Any, message: Str) -> Result[Map[Any], Error] {
  match value {
    fields is Map[Any] => Ok(fields)
    else => { fail message }
  }
}

proc list_of_value(value: Any, message: Str) -> Result[List[Any], Error] {
  match value {
    items is List[Any] => Ok(items)
    else => { fail message }
  }
}

proc record_text(record: Map[Any], key: Str, fallback: Str = "") -> Str {
  match record.get(key) ?? null {
    text is Str => text
    else => fallback
  }
}

proc record_int(record: Map[Any], key: Str) -> Int? {
  let value = record.get(key) ?? null
  match value {
    flag is Bool => null
    number is Int => number
    else => null
  }
}

proc nonnegative_float(value: Any) -> Bool {
  match value {
    flag is Bool => false
    number is Int => number >= 0
    number is Float => number == number and number >= 0.0 and number <= 1.7976931348623157e308
    else => false
  }
}

proc as_float(value: Any) -> Float {
  match value {
    number is Int => number.float()
    number is Float => number
    else => 0.0
  }
}

proc max_float(left: Float, right: Float) -> Float {
  if left >= right { left } else { right }
}

proc format_g(value: Float) -> Str {
  value.format_number(conversion: "g") ?? ""
}

## Read and validate the release budget document.
export proc read_budgets(path: Path) -> Result[Map[Any], Error] {
  match locks.load_budgets(path) {
    Ok(_) => {}
    Err(failure) => { fail f"cannot read release budgets: {failure.message}" }
  }
  let value = match common.read_json(path) {
    Ok(parsed) => parsed
    Err(failure) => { fail f"cannot read release budgets: {failure.message}" }
  }
  match value {
    fields is Map[Any] => Ok(fields)
    else => { fail "cannot read release budgets: expected a JSON object" }
  }
}

proc budget_entry(document: Map[Any], target: Str) -> Result[BudgetEntry, Error] {
  let targets = match document.get("targets") ?? null {
    fields is Map[Any] => fields
    else => { fail f"release budgets lack target {target}" }
  }
  let entry = match targets.get(target) ?? null {
    fields is Map[Any] => fields
    else => { fail f"release budgets lack target {target}" }
  }
  let metrics = match entry.get("metrics") ?? null {
    fields is Map[Any] => fields
    else => { fail f"release budgets lack target {target}" }
  }
  Ok(BudgetEntry(entry:, metrics:))
}

proc metric_value(value: Any, target: Str, name: Str) -> Result[Float, Error] {
  match value {
    flag is Bool => { fail f"release budget is invalid: {target} {name}" }
    number is Int => {
      if number < 0 { fail f"release budget is invalid: {target} {name}" }
      Ok(number.float())
    }
    number is Float => {
      if number != number or number < 0.0 or number > 1.7976931348623157e308 {
        fail f"release budget is invalid: {target} {name}"
      }
      Ok(number)
    }
    else => { fail f"release budget is invalid: {target} {name}" }
  }
}

proc metric_values(metrics: Map[Any], target: Str, name: Str) -> Result[MetricPair, Error] {
  let metric = match metrics.get(name) ?? null {
    fields is Map[Any] => fields
    else => { fail f"release budgets lack {target} {name}" }
  }
  let value = metric_value(metric.get("value") ?? null, target, name)?
  let allowance = metric_value(metric.get("allowed_regression") ?? null, target, name)?
  Ok(MetricPair(value:, allowance:))
}

proc total_unpacked_bytes(tree: Path) -> Result[Int, Error] {
  var total = 0
  for entry in fs.walk(tree, gitignore: false, hidden: true, stat: true)? {
    if entry.kind == "file" {
      total += entry.size
    }
  }
  Ok(total)
}

## Check a package tree and archive against the target's size budgets.
export proc check_size(
  document: Map[Any],
  target: Str,
  tree: Path,
  archive_path: Path,
) -> Result[Map[Any], Error] {
  let budget = budget_entry(document, target)?
  var limits: Map[Float] = {}
  for name in ["executable_bytes", "unpacked_bytes", "archive_bytes"] {
    let metric = metric_values(budget.metrics, target, name)?
    limits = limits.set(name, metric.value + metric.allowance)
  }
  let executable = tree / "usr/bin/cmake"
  if common.is_symlink(executable) or !common.is_file(executable) {
    fail "packaged CMake executable is missing or not a regular file"
  }
  let executable_size = fs.stat(executable, follow_symlinks: true)?.size
  let unpacked_size = total_unpacked_bytes(tree)?
  let archive_size = fs.stat(archive_path, follow_symlinks: true)?.size
  var measurements: Map[Any] = {}
  measurements = measurements.set("executable_bytes", executable_size)
  measurements = measurements.set("unpacked_bytes", unpacked_size)
  measurements = measurements.set("archive_bytes", archive_size)
  var exceeded: List[Str] = []
  for name in ["executable_bytes", "unpacked_bytes", "archive_bytes"] {
    let measured = match measurements.get(name) ?? null {
      number is Int => number.float()
      else => 0.0
    }
    let limit = limits.get(name) ?? 0.0
    if measured > limit {
      let measured_text = format_g(measured)
      let limit_text = format_g(limit)
      exceeded += [f"{name}: {measured_text} > {limit_text}"]
    }
  }
  if exceeded.len() > 0 {
    let listed = exceeded.join(separator: ", ")
    fail f"{target} size budget exceeded: {listed}"
  }
  Ok(measurements)
}

proc inclusive_quartile(sorted: List[Int], quarter: Int) -> Float {
  let count = sorted.len()
  let position = quarter * (count - 1)
  let lower = position / 4
  let remainder = position % 4
  if remainder == 0 or lower + 1 >= count {
    return sorted[lower].float()
  }
  let left = sorted[lower].float()
  let right = sorted[lower + 1].float()
  left + (right - left) * (remainder.float() / 4.0)
}

proc median_int(samples: List[Int]) -> Any {
  let ordered = samples |> sort |> collect()
  let count = ordered.len()
  let middle = count / 2
  if count % 2 == 1 {
    ordered[middle]
  } else {
    (ordered[middle - 1] + ordered[middle]).float() / 2.0
  }
}

## Compute the memory baseline metrics from product benchmark records.
export proc memory_baseline(records: List[Map[Any]]) -> Result[Map[Any], Error] {
  var metrics: Map[Any] = {}
  var counts: Set[Int] = set.empty()
  for workload in ["fmt", "zstd", "libjpeg-turbo", "llvm-clang"] {
    let name = f"{workload}_initial_rss_kib"
    var samples: List[Int] = []
    for record in records {
      if record_text(record, "variant") != "product" or record_text(record, "workload") != workload or record_text(record, "scenario") != "initial" {
        continue
      }
      let value = record_int(record, "max_rss_kib")
      if value == null or (value ?? 0) <= 0 {
        fail f"insufficient memory samples: {workload}"
      }
      samples += [value ?? 0]
    }
    if samples.len() < 5 {
      fail f"insufficient memory samples: {workload}"
    }
    counts = counts.add(samples.len())
    let ordered = samples |> sort |> collect()
    let measured = median_int(ordered)
    let spread = ordered[ordered.len() - 1] - ordered[0]
    let lower = inclusive_quartile(ordered, 1)
    let upper = inclusive_quartile(ordered, 3)
    let central_spread = upper - lower
    let measured_float = as_float(measured)
    let allowance = max_float(measured_float * 0.03, (spread * 2).float())
    var metric: Map[Any] = {}
    metric = metric.set("value", measured)
    metric = metric.set("spread", spread)
    metric = metric.set("central_spread", central_spread)
    metric = metric.set("allowed_regression", allowance)
    metrics = metrics.set(name, metric)
  }
  if counts.to_list().len() != 1 {
    fail "memory workloads have different sample counts"
  }
  Ok(metrics)
}

## Check memory measurements against the baseline and limits.
export proc check_memory(document: Map[Any], target: Str, records: List[Map[Any]]) -> Result[Map[Any], Error] {
  let budget = budget_entry(document, target)?
  let scope = budget.entry.get("rss_scope") ?? null
  if scope != RSS_SCOPE {
    fail f"{target} memory baseline has an incompatible RSS scope"
  }
  let measured_metrics = memory_baseline(records)?
  var measurements: Map[Any] = {}
  for entry in measured_metrics {
    let name = entry.key
    let sample = map_of_value(entry.value, f"release budgets lack {target} {name}")?
    let baseline = metric_values(budget.metrics, target, name)?
    let measured_value = as_float(sample.get("value") ?? null)
    let central_spread = as_float(sample.get("central_spread") ?? null)
    let limit = baseline.value + max_float(baseline.allowance, central_spread * 2.0)
    if measured_value > limit {
      let measured_text = format_g(measured_value)
      let limit_text = format_g(limit)
      fail f"{target} memory budget exceeded: {name}: {measured_text} > {limit_text}"
    }
    measurements = measurements.set(name, measured_value)
  }
  Ok(measurements)
}

proc metric_keys(metrics: Map[Any]) -> List[Str] {
  var result: List[Str] = []
  for entry in metrics {
    result += [entry.key]
  }
  result
}

proc has_metric(keys: List[Str]) -> Bool {
  for key in keys {
    if key.ends_with("_initial_rss_kib") {
      return true
    }
  }
  false
}

## Validate how the memory baseline identifies its recorded archive.
export proc validate_memory_source(
  document: Map[Any],
  target: Str,
  archive_sha256: Str,
  archive_size: Int,
) -> Result[Str, Error] {
  let budget = budget_entry(document, target)?
  let status = match budget.entry.get("memory_status") ?? null {
    text is Str => text
    else => ""
  }
  if status == "measured" {
    if (budget.entry.get("rss_scope") ?? null) != RSS_SCOPE {
      fail f"{target} memory baseline has an incompatible RSS scope"
    }
    let repetitions = match budget.entry.get("memory_repetitions") ?? null {
      number is Int => number
      else => 0
    }
    if repetitions < 5 {
      fail f"{target} memory baseline has insufficient repetitions"
    }
    let valid_sha = match budget.entry.get("archive_sha256") ?? null {
      text is Str => hashing.is_sha256(text)
      else => false
    }
    if !valid_sha {
      fail f"{target} memory baseline has invalid archive identity"
    }
    let baseline_size = match budget.entry.get("memory_archive_bytes") ?? null {
      flag is Bool => 0
      number is Int => number
      else => 0
    }
    if baseline_size <= 0 {
      fail f"{target} memory baseline has invalid archive identity"
    }
    for workload in ["fmt", "zstd", "libjpeg-turbo", "llvm-clang"] {
      let _ = metric_values(budget.metrics, target, f"{workload}_initial_rss_kib")?
    }
    return Ok("measured")
  }
  let same_sha = match budget.entry.get("archive_sha256") ?? null {
    text is Str => text == archive_sha256
    else => false
  }
  let stored_size = match budget.entry.get("memory_archive_bytes") ?? null {
    flag is Bool => -1
    number is Int => number
    else => -1
  }
  if status == "unmeasured" and same_sha and stored_size == archive_size {
    let partial = "rss_scope" in budget.entry or "memory_repetitions" in budget.entry or has_metric(metric_keys(budget.metrics))
    if partial {
      fail f"partial memory baseline is invalid: {target}"
    }
    return Ok("unmeasured")
  }
  fail f"memory baseline must be measured on the recorded {target} archive"
}

## Apply a measured memory baseline to the budget document, returning its new value.
export proc apply_memory(
  document: Map[Any],
  target: Str,
  archive_sha256: Str,
  archive_size: Int,
  records: List[Map[Any]],
) -> Result[MemoryApply, Error] {
  let status = validate_memory_source(document, target, archive_sha256, archive_size)?
  if status == "measured" {
    let _ = check_memory(document, target, records)?
    return Ok(MemoryApply(document:, initialized: false))
  }
  let budget = budget_entry(document, target)?
  let baseline = memory_baseline(records)?
  var metrics = budget.metrics
  for entry in baseline {
    metrics = metrics.set(entry.key, entry.value)
  }
  var entry = budget.entry
  entry = entry.set("metrics", metrics)
  entry = entry.set("rss_scope", RSS_SCOPE)
  var repetitions = 0
  for record in records {
    if record_text(record, "variant") == "product" and record_text(record, "workload") == "fmt" and record_text(record, "scenario") == "initial" {
      repetitions += 1
    }
  }
  entry = entry.set("memory_repetitions", repetitions)
  entry = entry.set("memory_status", "measured")
  let targets = match document.get("targets") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  let updated_targets = targets.set(target, entry)
  let updated = document.set("targets", updated_targets)
  Ok(MemoryApply(document: updated, initialized: true))
}

## Build the release memory evidence record.
export proc release_evidence(
  document: Map[Any],
  target: Str,
  archive_sha256: Str,
  archive_size: Int,
  budget_sha256: Str,
  repetitions: Int,
  records: List[Map[Any]],
) -> Result[Map[Any], Error] {
  if repetitions < 5 {
    fail "release memory acceptance requires a measured baseline and five repetitions"
  }
  if validate_memory_source(document, target, archive_sha256, archive_size)? != "measured" {
    fail "release memory acceptance requires a measured baseline and five repetitions"
  }
  let measurements = check_memory(document, target, records)?
  var evidence: Map[Any] = {}
  evidence = evidence.set("target", target)
  evidence = evidence.set("archive_sha256", archive_sha256)
  evidence = evidence.set("archive_size", archive_size)
  evidence = evidence.set("budget_sha256", budget_sha256)
  evidence = evidence.set("repetitions", repetitions)
  evidence = evidence.set("rss_scope", RSS_SCOPE)
  evidence = evidence.set("measurements", measurements)
  evidence = evidence.set("result", "passed")
  Ok(evidence)
}

## Compile the Linux peak-RSS measurement helper with the pinned toolchain.
export proc compile_measure_peak(
  source: Path,
  clang: Path,
  destination: Path,
  target: targets_lib.Target? = null,
  sysroot: Path? = null,
) -> Result[Path, Error] {
  if !common.is_file(source) {
    fail f"{source}: missing measurement source"
  }
  if !common.is_file(clang) {
    fail f"{clang}: missing measurement compiler"
  }
  destination.parent().mkdir(parents: true)?
  var command: List[Str] = [clang.display()]
  var trailing: List[Str] = [source.display()]
  if let description = target {
    let sysroot_path = if let provided = sysroot {
      provided
    } else {
      fail "measurement compiler requires a sysroot"
    }
    command += toolchain_lib.flags(description, sysroot_path)
    command += ["-static-pie", "-Wl,-z,relro,-z,now,-z,noexecstack"]
    let compiler_root = clang.parent().parent()
    trailing += [f"-L{(compiler_root / "lib").display()}", "-lunwind", "-ldl", "-lm", "-lpthread"]
  }
  command += ["-std=c11", "-O2", "-Wall", "-Wextra", "-o", destination.display()]
  command += trailing
  let result = common.attempt(command, timeout_ms: 120000)?
  if result.code != 0 {
    fail f"cannot compile {source}: {result.stderr.trim()}"
  }
  if !common.is_file(destination) {
    fail f"{destination}: measurement helper was not produced"
  }
  Ok(destination)
}

## Run the peak-RSS helper and decode its measurement record.
export proc run_measure_peak(
  helper: Path,
  command: List[Str],
  cwd: Path,
  env_map: Map[Bytes],
  output: Path,
) -> Result[ProcessMeasurement, Error] {
  if command.len() == 0 {
    fail "cannot measure an empty command"
  }
  output.parent().mkdir(parents: true)?
  output.write("")?
  let nonce = hash.sha256(random.bytes(16)?).hex()[0..12]
  let result_path = output.parent() / f".measure-peak-{nonce}.json"
  defer result_path.remove(missing_ok: true)
  var argv: List[Str] = [helper.display(), output.display(), result_path.display()]
  argv += command
  let result = common.run_capture(argv, cwd:, env_map:, timeout_ms: 1800000)?
  if result.code != 0 {
    let message = result.stderr.trim()
    fail if message == "" { "benchmark process could not be traced" } else { message }
  }
  let text = match result_path.read_text() {
    Ok(value) => value,
    Err(failure) => { fail f"benchmark process did not write a measurement: {failure.message}" }
  }
  let decoded = match json.decode(text) {
    Ok(value) => value.require(Map[Any])?,
    Err(failure) => { fail f"invalid measurement result: {failure.message}" }
  }
  let returncode = match decoded.get("returncode") ?? null {
    number is Int => number,
    else => { fail "invalid measurement result" }
  }
  let cpu_seconds = match decoded.get("cpu_seconds") ?? null {
    number is Float => number,
    number is Int => number.float(),
    else => { fail "invalid measurement result" }
  }
  let max_rss_kib = match decoded.get("max_rss_kib") ?? null {
    number is Int => number,
    else => { fail "invalid measurement result" }
  }
  if max_rss_kib <= 0 {
    fail "process image peak RSS was unavailable at exit"
  }
  Ok(ProcessMeasurement(returncode:, cpu_seconds:, max_rss_kib:))
}

## Measure one command's output, CPU time and peak RSS.
export proc measure_process(
  command: List[Str],
  cwd: Path,
  env_map: Map[Bytes],
  output: Path,
  helper: Path? = null,
) -> Result[ProcessMeasurement, Error] {
  if command.len() == 0 {
    fail "cannot measure an empty command"
  }
  if let peak_helper = helper {
    return run_measure_peak(peak_helper, command, cwd, env_map, output)
  }
  output.parent().mkdir(parents: true)?
  output.write("")?
  let plan = process.command_argv(
    command[0], command, cwd:, env: env_map, env_clear: true,
    stdout: output, stderr: output, stdout_append: true, stderr_append: true,
    new_session: true, timeout: 1800s,
  )
  let measured = match time.measure(plan) {
    Ok(value) => value
    Err(failure) => {
      if "timed out" in failure.message {
        fail f"{command[0]} exceeded its deadline"
      }
      fail "benchmark process could not be traced"
    }
  }
  let status = measured.status
  var returncode = 0
  if status.exited() {
    returncode = status.exit_code()?
  } else if status.signaled() {
    returncode = 0 - status.signal_number()?
  } else {
    fail "unexpected benchmark process status"
  }
  let usage = match status.usage() {
    Ok(value) => value
    Err(_) => { fail "process image peak RSS was unavailable at exit" }
  }
  if usage.max_rss_bytes <= 0 {
    fail "process image peak RSS was unavailable at exit"
  }
  Ok(ProcessMeasurement(
    returncode:, cpu_seconds: (usage.user_ns + usage.system_ns).float() / 1000000000.0,
    max_rss_kib: usage.max_rss_bytes / 1024,
  ))
}

## Interleaved variant orders for a number of repetitions.
export proc interleaved_orders(variants: List[Str], repetitions: Int) -> Result[List[List[Str]], Error] {
  if variants.len() == 0 or variants.to_set().len() != variants.len() or repetitions < 1 {
    fail "invalid benchmark variants or repetitions"
  }
  var orders: List[List[Str]] = []
  for iteration in range(repetitions) {
    let offset = iteration % variants.len()
    var order: List[Str] = []
    for index in range(variants.len()) {
      order += [variants[(offset + index) % variants.len()]]
    }
    orders += [order]
  }
  Ok(orders)
}

proc sample_median(values: List[Float]) -> Float {
  let ordered = values |> sort |> collect()
  let count = ordered.len()
  let middle = count / 2
  if count % 2 == 1 {
    ordered[middle]
  } else {
    (ordered[middle - 1] + ordered[middle]) / 2.0
  }
}

proc summary_key(record: Map[Any]) -> Str {
  let workload = record_text(record, "workload")
  let scenario = record_text(record, "scenario")
  let variant = record_text(record, "variant")
  f"{workload}/{scenario}/{variant}"
}

## Summarize benchmark records into per-scenario statistics.
export proc summarize(records: List[Map[Any]], repetitions: Int) -> Result[Map[Any], Error] {
  if records.len() == 0 or repetitions < 1 {
    fail "benchmark produced no measurements"
  }
  var groups: Map[List[Map[Any]]] = {}
  for record in records {
    let exit_code = record_int(record, "exit_code")
    let iteration = record_int(record, "iteration")
    let rss = record_int(record, "max_rss_kib")
    let seconds_ok = nonnegative_float(record.get("seconds") ?? null)
    let cpu_ok = nonnegative_float(record.get("cpu_seconds") ?? null)
    let before_ok = nonnegative_float(record.get("load_before") ?? null)
    let after_ok = nonnegative_float(record.get("load_after") ?? null)
    if exit_code == null or (exit_code ?? 0) != 0 or iteration == null or (iteration ?? 0) < 0
      or rss == null or (rss ?? 0) < 0 or !seconds_ok or !cpu_ok or !before_ok or !after_ok {
      fail "benchmark contains a failed or invalid measurement"
    }
    let key = summary_key(record)
    var existing: List[Map[Any]] = match groups.get(key) {
      Ok(value) => value
      Err(_) => []
    }
    existing += [record]
    groups = groups.set(key, existing)
  }
  var expected: Set[Str] = set.empty()
  for workload in ["fmt", "zstd", "libjpeg-turbo", "llvm-clang"] {
    for scenario in ["initial", "unchanged", "cmakelists-edit", "option-change"] {
      for variant in ["product", "musl", "kitware"] {
        expected = expected.add(f"{workload}/{scenario}/{variant}")
      }
    }
  }
  for scenario in ["version", "script"] {
    for variant in ["product", "musl", "kitware"] {
      expected = expected.add(f"process/{scenario}/{variant}")
    }
  }
  var missing: List[Str] = []
  let actual_list = groups.keys() |> sort |> collect()
  for key in expected.to_list() |> sort |> collect() {
    if !(key in groups) {
      missing += [key]
    }
  }
  if missing.len() > 0 or actual_list.len() != expected.to_list().len() {
    let listed = missing.join(separator: ", ")
    fail f"benchmark scenario coverage differs: missing {listed}"
  }
  var summary: Map[Any] = {}
  for entry in groups {
    let key = entry.key
    let samples = entry.value
    if samples.len() != repetitions {
      fail f"incomplete benchmark samples: {key}"
    }
    var iterations: Set[Int] = set.empty()
    for sample in samples {
      let iteration = record_int(sample, "iteration") ?? -1
      if iteration < 0 or iteration >= repetitions {
        fail f"incomplete benchmark samples: {key}"
      }
      iterations = iterations.add(iteration)
    }
    if iterations.to_list().len() != repetitions {
      fail f"incomplete benchmark samples: {key}"
    }
    var seconds: List[Float] = []
    var cpus: List[Float] = []
    var min_seconds = 0.0
    var max_seconds = 0.0
    var max_rss = 0
    for index in range(samples.len()) {
      let seconds_value = as_float(samples[index].get("seconds") ?? null)
      let cpu_value = as_float(samples[index].get("cpu_seconds") ?? null)
      seconds += [seconds_value]
      cpus += [cpu_value]
      if index == 0 or seconds_value < min_seconds { min_seconds = seconds_value }
      if index == 0 or seconds_value > max_seconds { max_seconds = seconds_value }
      let rss = record_int(samples[index], "max_rss_kib") ?? 0
      if rss > max_rss { max_rss = rss }
    }
    var item: Map[Any] = {}
    item = item.set("median_seconds", sample_median(seconds))
    item = item.set("median_cpu_seconds", sample_median(cpus))
    item = item.set("min_seconds", min_seconds)
    item = item.set("max_seconds", max_seconds)
    item = item.set("max_rss_kib", max_rss)
    summary = summary.set(key, item)
  }
  Ok(summary)
}

proc trim_trailing_newlines(value: Str) -> Str {
  var text = value
  while text.ends_with("\n") {
    text = text[0..text.count_chars() - 1]
  }
  text
}

proc format_list(items: Any) -> Str {
  match items {
    values is List[Any] => "[" + [json.encode(item) ?? "" for item in values].join(separator: ", ") + "]"
    else => "[]"
  }
}

## Render the performance report markdown from measured records.
export proc render(records: List[Map[Any]], repetitions: Int, metadata: Map[Any]) -> Result[Str, Error] {
  let summary = summarize(records, repetitions)?
  let raw_profiles = list_of_value(metadata.get("profiles") ?? null, "file and process profiles are incomplete")?
  var profiles: List[Map[Any]] = []
  for raw in raw_profiles {
    profiles += [map_of_value(raw, "file and process profiles are incomplete")?]
  }
  var seen_profiles: Set[Str] = set.empty()
  for profile in profiles {
    let workload = record_text(profile, "workload")
    let variant = record_text(profile, "variant")
    seen_profiles = seen_profiles.add(f"{workload}/{variant}")
  }
  var expected_profiles: Set[Str] = set.empty()
  for workload in ["fmt", "zstd", "libjpeg-turbo", "llvm-clang"] {
    for variant in ["product", "musl", "kitware"] {
      expected_profiles = expected_profiles.add(f"{workload}/{variant}")
    }
  }
  let expected_list = expected_profiles.to_list() |> sort |> collect()
  let seen_list = seen_profiles.to_list() |> sort |> collect()
  if profiles.len() != expected_profiles.len() or seen_list.len() != expected_list.len() or json.encode(seen_list) != json.encode(expected_list) {
    fail "file and process profiles are incomplete"
  }
  let target = record_text(metadata, "target")
  let host = record_text(metadata, "host")
  let cpu_model = record_text(metadata, "cpu_model")
  let container = record_text(metadata, "container")
  let cpus_text = format_list(metadata.get("cpus") ?? null)
  let archive_sha = record_text(metadata, "archive_sha256")
  let official_sha = record_text(metadata, "official_sha256")
  let baseline_digest = record_text(metadata, "baseline_digest")
  let cmake_sha = record_text(metadata, "cmake_sha256")
  let toolchain_sha = record_text(metadata, "toolchain_sha256")
  let strace_version = record_text(metadata, "strace_version")
  let runner_sha = record_text(metadata, "runner_sha256")
  let implementation_sha = record_text(metadata, "implementation_sha256")
  let rss_sha = record_text(metadata, "rss_implementation_sha256")
  var lines: List[Str] = ["# CMake executable performance", "",
    f"Target: `{target}`. Runs per variant: {repetitions}.", "",
    "All three binaries ran in the same native Debian container with the pinned musl toolchain.",
    "Kitware uses glibc while the product and unmodified baseline use musl; runtime and resource",
    "differences are part of the Kitware comparison. The musl baseline uses unmodified CMake with",
    "OpenSSL disabled; the product includes Rustls and patches. Their comparison includes those",
    "product differences and does not isolate an individual compiler flag.",
    "A warmup preceded measurement. Filesystem caches were not pinned; cold-cache results were not",
    "measured. Timings are not release gates.", "",
    f"Host: `{host}`. CPU: `{cpu_model}`. Container: `{container}`.",
    f"CPU affinity: `{cpus_text}`. Product archive SHA-256: `{archive_sha}`.",
    f"Official archive SHA-256: `{official_sha}`. Baseline output digest: `{baseline_digest}`.",
    f"CMake source SHA-256: `{cmake_sha}`. Toolchain SHA-256: `{toolchain_sha}`.",
    f"Tracer: `{strace_version}`. Runner SHA-256: `{runner_sha}`.",
    f"Benchmark implementation SHA-256: `{implementation_sha}`.",
    f"RSS measurement implementation SHA-256: `{rss_sha}`.",
    "See the [baseline analysis](performance-analysis.md) for the interpretation and limits of the initial run.", "",
    "| Project | Version | Source SHA-256 |", "| --- | --- | --- |",
  ]
  let raw_projects = list_of_value(metadata.get("projects") ?? null, "benchmark projects are missing")?
  for raw in raw_projects {
    let project = map_of_value(raw, "benchmark projects are invalid")?
    let name = record_text(project, "name")
    let version = record_text(project, "version")
    let sha = record_text(project, "sha256")
    lines += [f"| {name} | {version} | `{sha}` |"]
  }
  lines += ["",
    "## Size", "",
    "The official archive includes additional tools and resources, so total package sizes are not like-for-like.", "",
    "| Variant | CMake executable bytes | Regular-file bytes | Archive bytes |",
    "| --- | ---: | ---: | ---: |",
  ]
  let sizes = map_of_value(metadata.get("sizes") ?? null, "benchmark sizes are missing")?
  for variant in ["product", "musl", "kitware"] {
    let size = map_of_value(sizes.get(variant) ?? null, "benchmark sizes are missing")?
    let archive_value = match size.get("archive") ?? null {
      number is Int => f"{number}"
      text is Str => text
      else => "0"
    }
    let executable_size = record_int(size, "executable") ?? 0
    let files_size = record_int(size, "files") ?? 0
    lines += [f"| {variant} | {executable_size} | {files_size} | {archive_value} |"]
  }
  lines += ["", "## Measurements", "",
    "RSS is CMake's image high-water mark, read before exit; it excludes child processes.",
    "Configure timings include process-tracing overhead. Startup timings are untraced; their RSS",
    "comes from a separate traced invocation. CPU time includes waited child processes.", "",
    "| Workload | Operation | Variant | Median seconds | Range seconds | Median CPU seconds | Maximum RSS KiB |",
    "| --- | --- | --- | ---: | ---: | ---: | ---: |",
  ]
  for key in summary.keys() |> sort |> collect() {
    let parts = key.split(separator: "/")
    let item = map_of_value(summary.get(key)?, "benchmark summary is invalid")?
    let median_seconds = as_float(item.get("median_seconds") ?? null).format(precision: 6) ?? ""
    let min_seconds = as_float(item.get("min_seconds") ?? null).format(precision: 6) ?? ""
    let max_seconds = as_float(item.get("max_seconds") ?? null).format(precision: 6) ?? ""
    let median_cpu = as_float(item.get("median_cpu_seconds") ?? null).format(precision: 6) ?? ""
    let max_rss = record_int(item, "max_rss_kib") ?? 0
    let workload = parts[0]
    let scenario = parts[1]
    let variant = parts[2]
    lines += [f"| {workload} | {scenario} | {variant} | {median_seconds} | {min_seconds}–{max_seconds} | {median_cpu} | {max_rss} |"]
  }
  lines += ["", "## Raw samples", "",
    "Seconds, peak RSS in KiB, and one-minute host load before and after each invocation.", "",
    "| Workload | Operation | Variant | Iteration | Seconds | CPU seconds | Peak RSS KiB | Load before | Load after |",
    "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |",
  ]
  for record in records {
    let iteration = record_int(record, "iteration") ?? 0
    let seconds = as_float(record.get("seconds") ?? null).format(precision: 6) ?? ""
    let cpu = as_float(record.get("cpu_seconds") ?? null).format(precision: 6) ?? ""
    let rss = record_int(record, "max_rss_kib") ?? 0
    let before = as_float(record.get("load_before") ?? null).format(precision: 2) ?? ""
    let after = as_float(record.get("load_after") ?? null).format(precision: 2) ?? ""
    let workload = record_text(record, "workload")
    let scenario = record_text(record, "scenario")
    let variant = record_text(record, "variant")
    lines += [f"| {workload} | {scenario} | {variant} | {iteration + 1} | {seconds} | {cpu} | {rss} | {before} | {after} |"]
  }
  lines += ["", "## File and process syscall profiles", "",
    "These untimed `strace -f -c` profiles cover an unchanged reconfigure after the",
    "measured runs. They include child processes and use a host tracer, not the release binary.",
    "Tracing changes execution cost; its syscall times are not untraced wall-time shares.",
    "Kernel sampling with `perf` is not collected by this command.", "",
  ]
  for profile in profiles {
    let workload = record_text(profile, "workload")
    let variant = record_text(profile, "variant")
    let summary_text = trim_trailing_newlines(record_text(profile, "summary"))
    lines += [f"### {workload}: {variant}", "", "```text", summary_text, "```", ""]
  }
  Ok(trim_trailing_newlines(lines.join(separator: "\n")) + "\n")
}

## One benchmark workload definition.
export type BenchWorkload = {
  name: Str,
  tier: Str,
  area: Str,
  purpose: Str,
  cost: Str,
  command: List[Str],
}

## Tier names from cheapest to fullest.
export const TIERS = ["edit", "change", "scenario", "full"]

## Every benchmark workload definition.
export proc bench_workloads() -> List[BenchWorkload] {
  [
    BenchWorkload(
      name: "controller", tier: "edit", area: "harness",
      purpose: "benchmark accounting and admission tests", cost: "seconds",
      command: ["sh", "bootstrap/xsht", "test", "bench"],
    ),
    BenchWorkload(
      name: "release-matrix", tier: "full", area: "cmake",
      purpose: "startup and project configure matrix with release budgets", cost: "over 10 minutes",
      command: ["sh", "bootstrap/buildlib-tasks", "build.xsh", "benchmark"],
    ),
  ]
}

proc tier_index(tier: Str) -> Int {
  var index = 0
  for value in TIERS {
    if value == tier { return index }
    index += 1
  }
  -1
}

## Select benchmark workloads for a tier and filters.
export proc bench_select(
  tier: Str,
  names: List[Str],
  areas: List[Str],
  skips: List[Str],
) -> Result[BenchSelection, Error] {
  let all = bench_workloads()
  var known_names: Set[Str] = set.empty()
  var known_areas: Set[Str] = set.empty()
  for workload in all {
    known_names = known_names.add(workload.name)
    known_areas = known_areas.add(workload.area)
  }
  var unknown: List[Str] = []
  for value in names {
    if !(value in known_names) { unknown += [value] }
  }
  if unknown.len() > 0 {
    let listed = common.sorted_strings(unknown).join(separator: ", ")
    fail f"unknown workload: {listed}"
  }
  unknown = []
  for value in areas {
    if !(value in known_areas) { unknown += [value] }
  }
  if unknown.len() > 0 {
    let listed = common.sorted_strings(unknown).join(separator: ", ")
    fail f"unknown area: {listed}"
  }
  unknown = []
  for value in skips {
    if !(value in known_names) { unknown += [value] }
  }
  if unknown.len() > 0 {
    let listed = common.sorted_strings(unknown).join(separator: ", ")
    fail f"unknown skip: {listed}"
  }
  let limit = tier_index(tier)
  var selected: List[BenchWorkload] = []
  var excluded: List[Exclusion] = []
  for workload in all {
    var reason = ""
    if tier_index(workload.tier) > limit {
      reason = "above tier ceiling"
    } else if names.len() > 0 and !(workload.name in names) {
      reason = "not selected by workload"
    } else if areas.len() > 0 and !(workload.area in areas) {
      reason = "not selected by area"
    } else if workload.name in skips {
      reason = "explicitly skipped"
    }
    if reason != "" {
      excluded += [Exclusion(name: workload.name, reason:)]
    } else {
      selected += [workload]
    }
  }
  if selected.len() == 0 {
    fail "selection matches no workloads"
  }
  Ok(BenchSelection(selected:, excluded:))
}

## The admitted benchmark inputs from an active qualified generation.
export type Admission = {
  phases: Path,
  archive: Path,
  archive_sha256: Str,
  budget_path: Path,
  budget_document: Map[Any],
  budget_digest: Str,
  reference_phase: Path,
  reference_record: Map[Any],
  sources: List[locks.Input],
  lock: inputs_lib.BootstrapLock,
  locked: Map[locks.Input],
  reference: locks.Input,
  version: Str,
}

proc map_get_str(map: Map[Any], key: Str) -> Result[Str, Error] {
  match map.get(key) ?? null {
    text is Str => Ok(text)
    else => { fail f"missing field {key}" }
  }
}

proc header_input(lock: inputs_lib.BootstrapLock, triple: Str) -> Result[locks.Input, Error] {
  for item in inputs_lib.bootstrap_inputs(lock, triple) {
    if item.name == "linux-headers" {
      return Ok(item)
    }
  }
  fail "bootstrap lock lacks linux-headers"
}

## Admit a qualified generation and baseline for benchmarking.
export proc admit_benchmark(root: Path, target: targets_lib.Target, repetitions: Int = 5) -> Result[Admission, Error] {
  let host = system.uname()?
  if host.sysname != "Linux" {
    fail "benchmarking requires a native Linux host"
  }
  if repetitions < 5 {
    fail "benchmarking requires at least five repetitions"
  }
  let phases = root / ".work/build" / target.triple / "phases"
  let active = root / ".work/generations" / target.triple / "active"
  if !common.is_symlink(active) {
    fail "qualify a candidate before benchmarking"
  }
  let resolved_active = match active.resolve() {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let generation = resolved_active.parent()
  let archive_path = generation / "artifact.tar.xz"
  let results_text = match (generation / "results.json").read_text() {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let results = match json.decode(results_text) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail failure.message }
  }
  let archive_sha256 = common.sha256_file(archive_path)?
  let results_sha = map_get_str(results, "archive_sha256")?
  let results_size = record_int(results, "archive_size") ?? -1
  let archive_size = fs.stat(archive_path, follow_symlinks: true)?.size
  if results_sha != archive_sha256 or results_size != archive_size {
    fail "qualified archive digest or size does not match results"
  }
  let artifact = match package_lib.inspect_package(archive_path) {
    Ok(value) => value
    Err(failure) => { fail f"qualified archive is invalid: {failure.message}" }
  }
  let qualification = match results.get("qualification") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  let artifact_target = match artifact.get("target") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  let artifact_build = match artifact.get("build") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  let artifact_triple = match artifact_target.get("triple") ?? null {
    text is Str => text
    else => ""
  }
  let artifact_mode = match artifact_build.get("mode") ?? null {
    text is Str => text
    else => ""
  }
  let upstream_present = match qualification.get("upstream") ?? null {
    text is Str => text != "",
    items is List[Any] => items.len() > 0,
    else => false
  }
  var qualified = artifact_triple == target.triple and artifact_mode == "qualification" and upstream_present
  for name in ["basic", "parity", "network", "projects"] {
    let value = match qualification.get(name) ?? null {
      text is Str => text
      else => ""
    }
    if value != "passed" {
      qualified = false
    }
  }
  if !qualified {
    fail "archive lacks qualification for the requested target"
  }
  let budget_path = root / "release-budgets.json"
  let budget_document = read_budgets(budget_path)?
  let budget_digest = common.digest_file(budget_path)?.sha256
  let _ = validate_memory_source(budget_document, target.triple, archive_sha256, archive_size)?
  let reference_phase = phases / "reference"
  if !common.is_file(reference_phase / "build/bin/cmake") {
    fail "build the unmodified static-musl baseline with the upstream suite first"
  }
  let reference_record = match json.decode((reference_phase / "phase.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(_) => { fail "unmodified baseline phase record is invalid" }
  }
  let reference_digest = map_get_str(reference_record, "output_digest")?
  if reference_digest != common.tree_digest(reference_phase, exclude: ["phase.json", "state.json"])? {
    fail "unmodified baseline output does not match its phase record"
  }
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  let lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
  var locked: Map[locks.Input] = {}
  for item in sources {
    if item.target == "all" or item.target == target.triple {
      locked = locked.set(item.name, item)
    }
  }
  let header_item = header_input(lock, target.triple)?
  let image_digest = sandbox_lib.image_fingerprint(lock, target, root / "docker/builder.Dockerfile")?
  let toolchain_input = locked.get(f"llvm-toolchain-{target.machine}")?
  let musl_input = locked.get("musl-source")?
  let cmake_input = locked.get("cmake-source")?
  let ninja_input = locked.get("ninja-source")?
  let samurai_input = locked.get("samurai-source")?
  var prepare_expected: Map[Any] = {}
  prepare_expected = prepare_expected.set("toolchain", toolchain_input.sha256)
  prepare_expected = prepare_expected.set("musl", musl_input.sha256)
  prepare_expected = prepare_expected.set("linux-headers", header_item.sha256)
  prepare_expected = prepare_expected.set("image", image_digest)
  var bootstrap_expected: Map[Any] = {}
  bootstrap_expected = bootstrap_expected.set("cmake", cmake_input.sha256)
  bootstrap_expected = bootstrap_expected.set("ninja", ninja_input.sha256)
  bootstrap_expected = bootstrap_expected.set("samurai", samurai_input.sha256)
  bootstrap_expected = bootstrap_expected.set("image", image_digest)
  let reference_inputs = match reference_record.get("inputs") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  if (reference_inputs.get("image") ?? null) != image_digest {
    fail "unmodified baseline builder image has changed"
  }
  for name in ["prepare", "bootstrap"] {
    let directory = phases / name
    let record = match json.decode((directory / "phase.json").read_text()?) {
      Ok(value) => value.require(Map[Any])?
      Err(_) => { fail f"unmodified baseline {name} phase record is invalid" }
    }
    let digest = common.tree_digest(directory, exclude: ["phase.json", "state.json"])?
    if (record.get("output_digest") ?? null) != digest or (reference_inputs.get(name) ?? null) != digest {
      fail f"unmodified baseline {name} input has changed"
    }
    let expected = if name == "prepare" { prepare_expected } else { bootstrap_expected }
    let record_inputs = match record.get("inputs") ?? null {
      fields is Map[Any] => fields
      else => {
        var empty: Map[Any] = {}
        empty
      }
    }
    for entry in expected {
      if (record_inputs.get(entry.key) ?? null) != entry.value {
        fail f"unmodified baseline {name} lock inputs have changed"
      }
    }
  }
  let reference_name = f"cmake-reference-{target.machine}"
  var reference_item: locks.Input? = null
  var version = ""
  for item in sources {
    if item.name == reference_name {
      reference_item = item
    }
    if item.name == "cmake-source" {
      version = item.version
    }
  }
  let reference = if let item = reference_item {
    item
  } else {
    fail "source lock lacks the reference CMake"
  }
  Ok(Admission(
    phases:, archive: archive_path, archive_sha256:, budget_path:, budget_document:, budget_digest:,
    reference_phase:, reference_record:, sources:, lock:, locked:, reference:, version:,
  ))
}

## Check host prerequisites for the selected benchmark workloads.
export proc bench_preflight(selected: List[BenchWorkload], root: Path, target: Str?) -> Result[List[Str], Error] {
  var failures: List[Str] = []
  for workload in selected {
    if workload.name == "release-matrix" {
      let host = system.uname()?
      let machine = if host.machine == "aarch64" or host.machine == "arm64" {
        "aarch64"
      } else if host.machine == "x86_64" {
        "x86_64"
      } else {
        ""
      }
      let native = if machine == "" { null } else { f"{machine}-unknown-linux-musl" }
      let triple = if let given = target { given } else { native ?? "" }
      if host.sysname != "Linux" or native == null or triple != (native ?? "") {
        failures += ["release-matrix: use a native Linux host matching --target; no emulation"]
      }
      for tool in ["docker", "strace"] {
        let found = match common.which(tool) {
          Ok(value) => value
          Err(_) => null
        }
        if found == null {
          failures += [f"release-matrix: install {tool} on the native host"]
        }
      }
      if triple != "" {
        let admitted = match admit_benchmark(root, targets_lib.target_for_triple(triple)?, 5) {
          Ok(_) => null
          Err(failure) => failure.message
        }
        if admitted != null {
          let detail = admitted ?? ""
          failures += [f"release-matrix: admission failed: {detail}; prepare or qualify the named input"]
        }
      } else {
        failures += ["release-matrix: specify a supported native --target"]
      }
    }
  }
  Ok(failures)
}

proc write_atomic_text(path: Path, content: Str) -> Result[Unit, Error] {
  path.parent().mkdir(parents: true)?
  path.write_atomic(content)?
  Ok(())
}

proc artifact_sizes(prefix: Path, compressed: Any) -> Map[Any] {
  let executable = prefix / "bin/cmake"
  let executable_size = match fs.stat(executable, follow_symlinks: true) {
    Ok(info) => info.size
    Err(_) => 0
  }
  var files_size = 0
  match fs.walk(prefix, gitignore: false, hidden: true, stat: true) {
    Ok(entries) => {
      for entry in entries {
        if entry.kind == "file" {
          files_size += entry.size
        }
      }
    }
    Err(_) => {}
  }
  var record: Map[Any] = {}
  record = record.set("executable", executable_size)
  record = record.set("files", files_size)
  record = record.set("archive", compressed)
  record
}

proc extract_project_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let fields = match context {
    value is Map[Any] => value
    else => { fail "invalid project extraction context" }
  }
  let source_text = fields.get("source")?.require(Str)?
  let _ = inputs_lib.safe_extract(Path(source_text), directory / "source")?
  Ok(())
}

## Run the benchmark measurement matrix and update the report and budgets.
export proc benchmark_run(root: Path, target: targets_lib.Target, repetitions: Int = 5) -> Result[Unit, Error] {
  let admitted = admit_benchmark(root, target, repetitions)?
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let directory = common.mkdtemp("benchmark-", scratch)?
  defer directory.remove(missing_ok: true)
  let workspace = directory / "work"
  workspace.mkdir()?
  let tracer = match common.which("strace") {
    Ok(value) => value
    Err(_) => null
  }
  if tracer == null {
    fail "strace is required for file and process profiles"
  }
  let tracer_path = tracer ?? ""
  let tracer_version_result = common.run_capture([tracer_path, "--version"])?
  if tracer_version_result.code != 0 {
    fail "cannot run strace --version"
  }
  let tracer_version = tracer_version_result.stdout.split(separator: "\n")[0]
  let trace_root = workspace / "trace"
  let trace_lib = trace_root / "lib"
  trace_lib.mkdir(parents: true)?
  let _ = fs.copy_file(Path(tracer_path), trace_root / "strace", overwrite: true)?
  let dependencies = common.run_capture(["ldd", tracer_path])?
  if dependencies.code != 0 {
    fail f"cannot identify strace libraries: {dependencies.stderr}"
  }
  var loaders: List[Str] = []
  for line in dependencies.stdout.split(separator: "\n") {
    let trimmed = line.trim()
    if trimmed.starts_with("/") and !("=>" in trimmed) {
      loaders += [trimmed.split(separator: " ", maxsplit: 1)[0]]
    }
  }
  if loaders.len() != 1 or !common.is_file(Path(loaders[0])) {
    fail "cannot identify the host strace dynamic loader"
  }
  let _ = fs.copy_file(Path(loaders[0]), trace_root / "loader", overwrite: true)?
  for line in dependencies.stdout.split(separator: "\n") {
    if "=>" in line {
      let pieces = line.trim().split(separator: "=>", maxsplit: 1)
      let name = pieces[0].trim()
      let library_text = pieces[1].trim().split(separator: " ", maxsplit: 1)[0]
      if !common.is_file(Path(library_text)) {
        fail f"strace library is missing: {name}"
      }
      let _ = fs.copy_file(Path(library_text), trace_lib / name, overwrite: true)?
    }
  }
  let cache = inputs_lib.Cache(root: root / ".work/cache", offline: true)
  let candidate_tree = inputs_lib.safe_extract(admitted.archive, directory / "candidate")?
  let candidate = candidate_tree / "usr"
  let _ = check_size(admitted.budget_document, target.triple, candidate_tree, admitted.archive)?
  let official_archive = inputs_lib.cache_require(cache, admitted.reference)?
  let official_source = inputs_lib.safe_extract(official_archive, directory / "official")?
  let official_entries = fs.children(official_source)? |> collect()
  if official_entries.len() != 1 or !common.is_dir(official_entries[0].path) {
    fail "official archive has an invalid layout"
  }
  let baseline = directory / "baseline"
  baseline.mkdir()?
  package_lib.stage(admitted.reference_phase, baseline, target.triple, admitted.version, root / "licenses", root / "NOTICE")?
  let runtime = directory / "runtime"
  let image = sandbox_lib.image_tag(admitted.lock, target, root / "docker/builder.Dockerfile")?
  sandbox_lib.copy_reference_runtime(image, target, runtime)?
  let names = ["fmt-source", "zstd-source", "libjpeg-turbo-source", "llvm-project-source"]
  let phase_cache = phases_lib.PhaseCache(root: admitted.phases)
  let qualify_digest = common.digest_file(root / "scripts/qualify_lib.xsh")?.sha256
  var project_mounts: List[sandbox_lib.Mount] = []
  for name in names {
    var item: locks.Input? = null
    for source_item in admitted.sources {
      if source_item.name == name { item = source_item }
    }
    if let found = item {
      let source_archive = inputs_lib.cache_require(cache, found)?
      var project_inputs: Map[Str] = {}
      project_inputs = project_inputs.set("source", found.sha256)
      project_inputs = project_inputs.set("implementation", qualify_digest)
      var context_map: Map[Any] = {}
      context_map = context_map.set("source", source_archive.display())
      let result = phases_lib.phase_run(phase_cache, f"project-{name}", project_inputs, context_map, extract_project_action)?
      project_mounts += [sandbox_lib.Mount(host: result.directory / "source", container: f"/inputs/{name}")]
    }
  }
  let measure_helper = workspace / "measure-peak"
  let prepare_phase = admitted.phases / "prepare"
  let measure_clang = prepare_phase / "toolchain/bin/clang"
  let measure_sysroot = prepare_phase / "sysroot"
  if !common.is_file(measure_clang) or !common.is_dir(measure_sysroot) {
    fail "prepared toolchain lacks the pinned clang or sysroot"
  }
  let _ = compile_measure_peak(root / "scripts/measure_peak.c", measure_clang, measure_helper, target, measure_sysroot)?
  let runner_sha256 = common.digest_file(root / "tests/benchmark/run.xsh")?.sha256
  let implementation_sha256 = common.digest_file(root / "scripts/benchmark_lib.xsh")?.sha256
  let rss_implementation_sha256 = common.digest_file(root / "scripts/measure_peak.c")?.sha256
  let loader_parts = target.musl_loader.split(separator: "/")
  let loader_basename = loader_parts[loader_parts.len() - 1]
  var mounts: List[sandbox_lib.Mount] = [
    {host: workspace, container: "/benchmark"},
    {host: root / "tests/benchmark", container: "/suite"},
    {host: root / "scripts", container: "/controller/scripts"},
    {host: candidate, container: "/variants/product"},
    {host: baseline, container: "/variants/musl"},
    {host: official_entries[0].path, container: "/variants/kitware"},
    {host: runtime, container: "/opt/alpine"},
    {host: runtime / "lib" / loader_basename, container: target.musl_loader},
    {host: runtime / "etc" / f"ld-musl-{target.machine}.path", container: f"/etc/ld-musl-{target.machine}.path"},
    {host: runtime / "usr/make", container: "/usr/bin/make"},
    {host: admitted.phases / "prepare", container: f"/src/.work/build/{target.triple}/phases/prepare"},
    {host: admitted.phases / "bootstrap/toolchain.cmake", container: "/tools/toolchain.cmake"},
    {host: admitted.phases / "bootstrap/ninja-build/ninja", container: "/tools/ninja"},
  ]
  mounts += project_mounts
  var read_only: List[Str] = []
  for item in mounts {
    if item.container != "/benchmark" {
      read_only += [item.container]
    }
  }
  var env_vars: List[sandbox_lib.EnvVar] = [
    {name: "TMPDIR", value: "/benchmark"},
    {name: "PYTHONHOME", value: "/opt/alpine/usr"},
    {name: "XSH_MODULE_PATH", value: "/controller/scripts:/opt/buildlib"},
  ]
  let result = sandbox_lib.run_sealed(
    admitted.lock.reference_image,
    ["/opt/xsh/xsh", "/suite/run.xsh", f"{repetitions}"],
    target, mounts, env_vars, workdir: "/benchmark", timeout_sec: 28800, read_only:,
  )?
  if result.returncode != 0 {
    let out_tail = common.tail_text(result.stdout, 4000)
    let err_tail = common.tail_text(result.stderr, 4000)
    fail f"benchmark failed ({result.returncode}):\n{out_tail}\n{err_tail}"
  }
  if common.digest_file(root / "tests/benchmark/run.xsh")?.sha256 != runner_sha256
    or common.digest_file(root / "scripts/benchmark_lib.xsh")?.sha256 != implementation_sha256
    or common.digest_file(root / "scripts/measure_peak.c")?.sha256 != rss_implementation_sha256 {
    fail "benchmark implementation changed during measurement"
  }
  if common.digest_file(admitted.budget_path)?.sha256 != admitted.budget_digest {
    fail "release budgets changed during measurement"
  }
  if common.sha256_file(admitted.archive)? != admitted.archive_sha256 {
    fail "qualified archive changed during measurement"
  }
  let data = match json.decode((workspace / "results.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(_) => { fail "benchmark results are invalid" }
  }
  let scope = data.get("rss_scope") ?? null
  if scope != RSS_SCOPE {
    fail "benchmark produced an incompatible RSS measurement"
  }
  let raw_records = list_of_value(data.get("records") ?? null, "benchmark results lack records")?
  var records: List[Map[Any]] = []
  for raw in raw_records {
    records += [map_of_value(raw, "benchmark results contain an invalid record")?]
  }
  let raw_profiles = list_of_value(data.get("profiles") ?? null, "benchmark results lack profiles")?
  let cpus = data.get("cpus") ?? null
  let cpu_lines = match p"/proc/cpuinfo".read_text() {
    Ok(value) => value.split(separator: "\n")
    Err(_) => []
  }
  var cpu_model = "not reported"
  for line in cpu_lines {
    let pieces = line.split(separator: ":", maxsplit: 1)
    if pieces.len() == 2 {
      let key = pieces[0].trim()
      if key == "model name" or key == "Hardware" {
        cpu_model = pieces[1].trim()
      }
    }
  }
  let host = system.uname()?
  let host_text = f"{host.sysname} {host.release} {host.machine}"
  var size_data: Map[Any] = {}
  let archive_size = fs.stat(admitted.archive, follow_symlinks: true)?.size
  let official_size = fs.stat(official_archive, follow_symlinks: true)?.size
  size_data = size_data.set("product", artifact_sizes(candidate, archive_size))
  size_data = size_data.set("musl", artifact_sizes(baseline, "not packaged"))
  size_data = size_data.set("kitware", artifact_sizes(official_entries[0].path, official_size))
  var projects: List[Map[Any]] = []
  for name in names {
    for source_item in admitted.sources {
      if source_item.name == name {
        var project: Map[Any] = {}
        project = project.set("name", source_item.name)
        project = project.set("version", source_item.version)
        project = project.set("sha256", source_item.sha256)
        projects += [project]
      }
    }
  }
  let baseline_digest = map_get_str(admitted.reference_record, "output_digest")?
  let cmake_input = admitted.locked.get("cmake-source")?
  let toolchain_input = admitted.locked.get(f"llvm-toolchain-{target.machine}")?
  var metadata: Map[Any] = {}
  metadata = metadata.set("target", target.triple)
  metadata = metadata.set("cpus", cpus)
  metadata = metadata.set("archive_sha256", admitted.archive_sha256)
  metadata = metadata.set("profiles", raw_profiles)
  metadata = metadata.set("baseline_digest", baseline_digest)
  metadata = metadata.set("official_sha256", admitted.reference.sha256)
  metadata = metadata.set("sizes", size_data)
  metadata = metadata.set("strace_version", tracer_version)
  metadata = metadata.set("host", host_text)
  metadata = metadata.set("cpu_model", cpu_model)
  metadata = metadata.set("container", admitted.lock.reference_image)
  metadata = metadata.set("projects", projects)
  metadata = metadata.set("cmake_sha256", cmake_input.sha256)
  metadata = metadata.set("toolchain_sha256", toolchain_input.sha256)
  metadata = metadata.set("runner_sha256", runner_sha256)
  metadata = metadata.set("implementation_sha256", implementation_sha256)
  metadata = metadata.set("rss_implementation_sha256", rss_implementation_sha256)
  let document = render(records, repetitions, metadata)?
  let applied = match apply_memory(admitted.budget_document, target.triple, admitted.archive_sha256, archive_size, records) {
    Ok(value) => value
    Err(failure) => {
      let rejected = scratch / "benchmark-rejected.md"
      write_atomic_text(rejected, document)?
      fail f"{failure.message}; rejected report: {rejected}"
    }
  }
  write_atomic_text(root / "docs/performance.md", document)?
  if applied.initialized {
    common.write_json_sorted(admitted.budget_path, applied.document)?
    print f"memory baseline established for {target.triple}; review and commit the budget"
  } else {
    let evidence = release_evidence(applied.document, target.triple, admitted.archive_sha256, archive_size, admitted.budget_digest, repetitions, records)?
    let results_dir = root / ".work/benchmark-results"
    results_dir.mkdir(parents: true)?
    common.write_json_sorted(results_dir / f"{target.triple}.json", evidence)?
    print f"size and memory budgets passed for {target.triple}; existing baseline retained"
  }
  Ok(())
}
