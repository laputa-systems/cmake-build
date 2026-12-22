##! Upstream CMake subset runner inside a sealed qualification container.

proc main() -> Result[Unit, Error] {
  let root = Path("/qualification")
  let host = system.uname()?
  let triple = f"{host.machine}-unknown-linux-musl"
  let phase = env.get_or("UPSTREAM_PHASE", "")?
  if phase != "cmake" and phase != "reference" {
    fail f"invalid upstream phase: {phase}"
  }
  let build = Path(f"/src/.work/build/{triple}/phases/{phase}/build")
  let ctest = build / "bin/ctest"
  let selection = Path("/selection/upstream-subset.txt").read_text()?
  var patterns: List[Str] = []
  for line in selection.lines() {
    let trimmed = line.trim()
    if trimmed != "" { patterns += [trimmed] }
  }
  if patterns.len() == 0 { fail "upstream test selection is empty" }
  var expression_parts: List[Str] = []
  for pattern in patterns { expression_parts += [f"({pattern})"] }
  let expression = expression_parts.join(separator: "|")
  let report = root / "upstream.xml"
  let argv = [ctest.display(), "--test-dir", build.display(), "--output-on-failure", "--no-tests=error",
    "--parallel", "8", "--timeout", "1200", "--output-junit", report.display(), "-R", expression]
  let outcome = try { cd (root) { run.capture --text --timeout=1200s @argv }? }?
  let result = match outcome {
    Ok(value) => value,
    Err(failure) => { fail f"ctest could not run: {failure.message}" }
  }
  let code = if result.status.exited() { result.status.exit_code()? } else { 127 }
  let output = result.stdout + result.stderr
  (root / "upstream.txt").write(output)?
  let pattern = regex.compile(r"(?:[0-9]+% tests passed(?:, [0-9]+ tests failed)? out of )([0-9]+)")?
  let captures = pattern.captures(output)
  let summary_count = if captures.len() >= 2 { captures[1].parse_int() ?? 0 } else { 0 }
  if !(report.is_file() ?? false) or fs.stat(report, follow_symlinks: true)?.size == 0 or summary_count == 0 {
    fail f"upstream subset produced no valid report:\n{output}"
  }
  print f"upstream subset: {summary_count} tests executed"
  if code != 0 {
    fail f"upstream subset failed ({code}):\n{output}"
  }
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"upstream subset failed: {failure.message}"
    exit 1
  }
}
