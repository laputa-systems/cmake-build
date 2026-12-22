##! Peak-RSS measurement helper behavior on Linux hosts.

use benchmark_lib
use common
use support

proc build_helper(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = support.scratch(ctx, name)?
  let repo = support.repo_root()?
  let source = repo / "scripts/measure_peak.c"
  let helper = root / "measure-peak"
  let _ = support.compile_c_fixture(source, helper)?
  Ok(helper)
}

test measure_peak_preserves_status_output_and_signals { |ctx|
  let helper = build_helper(ctx, "measure-status")?
  let cwd = support.scratch(ctx, "measure-status-work")?
  let env_map = common.current_environment()?
  let cases = [
    {command: ["/bin/sh", "-c", "printf benchmark-error >&2; exit 7"], code: 7, output: "benchmark-error"},
    {command: ["/bin/sh", "-c", "kill -TERM $$"], code: -15, output: ""},
    {command: ["/bin/sh", "-c", "kill -TRAP $$"], code: -5, output: ""},
    {command: ["/bin/true"], code: 0, output: ""},
  ]
  for item in cases {
    let output = cwd / "output"
    let measured = benchmark_lib.run_measure_peak(helper, item.command, cwd, env_map, output)?
    let label = item.command.join(separator: " ")
    assert measured.returncode == item.code, label
    assert measured.max_rss_kib > 0, label
    assert measured.cpu_seconds >= 0.0, label
    assert output.read_text()? == item.output, label
  }
}

test measure_peak_excludes_a_larger_waited_child { |ctx|
  let helper = build_helper(ctx, "measure-child")?
  let cwd = support.scratch(ctx, "measure-child-work")?
  let env_map = common.current_environment()?
  let source = cwd / "workload.c"
  source.write(
    "#include <stdlib.h>\n" +
    "#include <sys/wait.h>\n" +
    "#include <unistd.h>\n" +
    "int main(int argc, char **argv) {\n" +
    "  if (argc < 2) return 2;\n" +
    "  size_t own_mb = (size_t)strtoul(argv[1], NULL, 10);\n" +
    "  size_t own = own_mb * 1024 * 1024;\n" +
    "  volatile char *memory = own ? (volatile char *)malloc(own) : NULL;\n" +
    "  if (own && memory == NULL) return 3;\n" +
    "  if (own) for (size_t index = 0; index < own; index += 4096) memory[index] = 1;\n" +
    "  if (own && memory[0] == 2) return 8;\n" +
    "  if (argc > 2) {\n" +
    "    pid_t child = fork();\n" +
    "    if (child < 0) return 4;\n" +
    "    if (child == 0) {\n" +
    "      execl(argv[0], argv[0], argv[2], (char *)NULL);\n" +
    "      _exit(5);\n" +
    "    }\n" +
    "    int status = 0;\n" +
    "    if (waitpid(child, &status, 0) < 0) return 6;\n" +
    "    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return 7;\n" +
    "  }\n" +
    "  return 0;\n" +
    "}\n"
  )?
  let workload = cwd / "workload"
  let _ = support.compile_c_fixture(source, workload)?
  let baseline_output = cwd / "baseline.out"
  let baseline = benchmark_lib.run_measure_peak(helper, [workload.display(), "24"], cwd, env_map, baseline_output)?
  assert baseline.returncode == 0, f"{baseline.returncode}"
  let child_output = cwd / "child.out"
  let with_child = benchmark_lib.run_measure_peak(helper, [workload.display(), "24", "96"], cwd, env_map, child_output)?
  assert with_child.returncode == 0, f"{with_child.returncode}"
  assert with_child.max_rss_kib > 20 * 1024, f"{with_child.max_rss_kib}"
  assert with_child.max_rss_kib < 48 * 1024, f"{with_child.max_rss_kib}"
  assert with_child.max_rss_kib < baseline.max_rss_kib + 32 * 1024, f"{with_child.max_rss_kib} {baseline.max_rss_kib}"
}

test measure_peak_reports_setup_failures_and_environment { |ctx|
  let helper = build_helper(ctx, "measure-failures")?
  let cwd = support.scratch(ctx, "measure-failures-work")?
  (cwd / "relative.txt").write("relative-content")?
  var env_map: Map[Bytes] = {}
  env_map = common.environment_set(env_map, "FIXTURE", "value")
  let output = cwd / "output"
  let relative = benchmark_lib.run_measure_peak(helper, ["/bin/sh", "-c", "cat relative.txt; printf '%s' \"$FIXTURE\""], cwd, env_map, output)?
  assert relative.returncode == 0, f"{relative.returncode}"
  assert output.read_text()? == "relative-contentvalue", output.read_text()?

  output.write("previous output")?
  match benchmark_lib.run_measure_peak(helper, [], cwd, env_map, output) {
    Ok(_) => test.fail("empty command accepted"),
    Err(failure) => assert failure.message == "cannot measure an empty command", failure.message
  }
  assert output.read_text()? == "previous output", "empty command modified output"

  let missing = benchmark_lib.run_measure_peak(helper, ["/nonexistent/measure-fixture"], cwd, env_map, output)?
  assert missing.returncode == 127, f"{missing.returncode}"
  assert "benchmark process setup failed" in output.read_text()?, output.read_text()?

  let direct = common.run_capture([helper.display(), (cwd / "direct.out").display(), (cwd / "direct.json").display()])?
  assert direct.code != 0, "helper accepted an empty command"
  assert direct.stderr.trim() == "cannot measure an empty command", direct.stderr

  let unwritable = common.run_capture([
    helper.display(), (cwd / "missing/output").display(), (cwd / "missing.json").display(), "/bin/true",
  ])?
  assert unwritable.code != 0, "helper accepted a missing output directory"

  let incorrect = common.run_capture([
    helper.display(), output.display(), (cwd / "incorrect.json").display(), "/bin/sh", "-c", "exit 3",
  ])?
  assert incorrect.code == 0, incorrect.stderr
  let record = json.decode((cwd / "incorrect.json").read_text()?)?.require(Map[Any])?
  assert record.get("returncode")?.require(Int)? == 3, "result return code"
}

test measure_peak_reports_cpu_time { |ctx|
  let helper = build_helper(ctx, "measure-cpu")?
  let cwd = support.scratch(ctx, "measure-cpu-work")?
  let env_map = common.current_environment()?
  let output = cwd / "output"
  let measured = benchmark_lib.run_measure_peak(
    helper,
    ["/bin/sh", "-c", "i=0; while [ \"$i\" -lt 100000 ]; do i=$((i+1)); done; exit 9"],
    cwd, env_map, output,
  )?
  assert measured.returncode == 9, f"{measured.returncode}"
  assert measured.cpu_seconds > 0.0, f"{measured.cpu_seconds}"
  assert measured.cpu_seconds < 30.0, f"{measured.cpu_seconds}"
}

test measure_peak_parses_vmhwm_counters { |ctx|
  let repo = support.repo_root()?
  let cwd = support.scratch(ctx, "measure-parse")?
  let source = cwd / "probe.c"
  source.write(
    "#define main measure_peak_program_main\n" +
    f"#include \"{(repo / "scripts/measure_peak.c").display()}\"\n" +
    "#undef main\n" +
    "int main(int argc, char **argv) {\n" +
    "  if (argc != 2) return 2;\n" +
    "  FILE *status = fopen(argv[1], \"r\");\n" +
    "  if (status == NULL) return 3;\n" +
    "  long long peak = 0;\n" +
    "  int result = parse_vmhwm(status, &peak);\n" +
    "  fclose(status);\n" +
    "  if (result != 0) { printf(\"error\\n\"); return 1; }\n" +
    "  printf(\"%lld\\n\", peak);\n" +
    "  return 0;\n" +
    "}\n"
  )?
  let probe = cwd / "probe"
  let _ = support.compile_c_fixture(source, probe)?
  let report = cwd / "status"
  let cases = [
    {contents: "VmRSS: 8192 kB\nVmHWM: 0 kB\nVmHWM: unknown kB\nVmHWM: 2048 bytes\nVmHWM: 1280 kB\n", code: 0, output: "1280"},
    {contents: "VmHWM: 1 kB\n", code: 0, output: "1"},
    {contents: "VmRSS: 8192 kB\n", code: 1, output: "error"},
    {contents: "VmHWM: 0 kB\n", code: 1, output: "error"},
    {contents: "VmHWM: 42 kB extra\n", code: 1, output: "error"},
  ]
  for item in cases {
    report.write(item.contents)?
    let result = common.run_capture([probe.display(), report.display()])?
    assert result.code == item.code, item.contents
    assert result.stdout.trim() == item.output, item.contents
  }
}

test measure_process_rejects_missing_or_invalid_evidence { |ctx|
  let cwd = support.scratch(ctx, "measure-evidence")?
  let env_map = common.current_environment()?
  let cases = [
    {name: "silent", body: "#!/bin/sh\nexit 0\n", output: "", message: "benchmark process did not write a measurement"},
    {name: "zero-peak", body: "#!/bin/sh\nprintf '{\"returncode\":0,\"cpu_seconds\":0.1,\"max_rss_kib\":0}\\n' > \"$2\"\n", output: "", message: "process image peak RSS was unavailable at exit"},
    {name: "invalid", body: "#!/bin/sh\nprintf 'not-json' > \"$2\"\n", output: "", message: "invalid measurement result"},
    {name: "failed", body: "#!/bin/sh\nprintf 'process image peak RSS was unavailable at exit\\n' >&2\nexit 1\n", output: "", message: "process image peak RSS was unavailable at exit"},
  ]
  for item in cases {
    let helper = cwd / item.name
    helper.write(item.body)?
    helper.chmod(0o755)?
    let output = cwd / f"{item.name}.out"
    match benchmark_lib.run_measure_peak(helper, ["/bin/true"], cwd, env_map, output) {
      Ok(_) => test.fail(f"{item.name} evidence accepted"),
      Err(failure) => assert item.message in failure.message, failure.message
    }
  }
}

test measure_peak_kills_the_traced_child_on_signal { |ctx|
  let helper = build_helper(ctx, "measure-interrupt")?
  for signal in ["TERM", "KILL"] {
    let cwd = support.scratch(ctx, f"measure-interrupt-{signal}")?
    let pid_file = cwd / "child.pid"
    let plan = process.command_argv(
      helper.display(),
      [helper.display(), (cwd / "output").display(), (cwd / "result.json").display(),
       "/bin/sh", "-c", f"echo $$ > {pid_file.display()}; exec /bin/sleep 10"],
      cwd:, new_session: true,
    )
    let child = spawn plan ?
    var tries = 0
    while tries < 500 and !(pid_file.exists() ?? false) {
      time.sleep(10ms)?
      tries += 1
    }
    assert pid_file.exists() ?? false, "traced child did not start"
    let traced = pid_file.read_text()?.trim().parse_int() ?? 0
    assert traced > 0, "traced child pid"
    process.kill(child.pid, signal: signal)?
    let status = wait child ?
    assert status.signaled(), "helper did not terminate by signal"
    var stopped = false
    tries = 0
    while tries < 500 and !stopped {
      match process.stats(traced) {
        Ok(_) => { time.sleep(10ms)? }
        Err(_) => { stopped = true }
      }
      tries += 1
    }
    assert stopped, f"traced child {traced} outlived the helper after {signal}"
  }
}
