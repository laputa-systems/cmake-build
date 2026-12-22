##! Real-project qualification: fmt, zstd, libjpeg-turbo and LLVM/Clang.

proc child_environment(work: Path) -> Result[Map[Str], Error] {
  var result: Map[Str] = {}
  for entry in env.entries()? {
    result = result.set(entry.name.decode_lossy(), entry.value.decode_lossy())
  }
  result = result.set("PATH", "/usr/bin:/bin")
  result = result.set("HOME", work.display())
  result = result.set("TMPDIR", work.display())
  Ok(result)
}

type CommandResult = {code: Int, output: Str}

proc run_command(argv: List[Str], cwd: Path, env_map: Map[Str], timeout_sec: Int = 1800) -> Result[CommandResult, Error] {
  let limit = time.seconds(timeout_sec)
  let outcome = try { env (env_map) { cd (cwd) { run.capture --text --timeout=limit @argv }? }? }
  let result = match outcome {
    Ok(value) => value,
    Err(failure) => { fail f"{argv[0]}: cannot run: {failure.message}" }
  }
  let code = if result.status.exited() { result.status.exit_code()? } else { 127 }
  let output = result.stdout + result.stderr
  if code != 0 {
    let joined = argv.join(separator: " ")
    fail f"{joined}: exit {code}\n{tail_text(output, 6000)}"
  }
  Ok(CommandResult(code:, output:))
}

proc tail_text(value: Str, limit: Int) -> Str {
  let size = value.count_chars()
  if size <= limit { value } else { value[size - limit..size] }
}

proc repeat_text(value: Str, count: Int) -> Str {
  var result = ""
  for _ in range(count) { result += value }
  result
}

proc source_directory(name: Str) -> Result[Path, Error] {
  let root = Path("/inputs") / name
  let entries = fs.children(root)? |> collect()
  if entries.len() != 1 or entries[0].kind != "dir" {
    fail f"{name}: invalid source layout"
  }
  Ok(entries[0].path)
}

proc configure(cmake: Path, work: Path, env_map: Map[Str], name: Str, project: Path, options: List[Str]) -> Result[Path, Error] {
  let build = work / name
  var argv = [cmake.display(), "-S", project.display(), "-B", build.display(), "-G", "Ninja",
    "-DCMAKE_MAKE_PROGRAM=/tools/ninja", "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake", "-DCMAKE_BUILD_TYPE=Release"]
  argv += options
  let _ = run_command(argv, work, env_map)?
  Ok(build)
}

proc main() -> Result[Unit, Error] {
  let root = Path("/qualification")
  let cmake = root / "relocated cmake/bin/cmake"
  let ctest = root / "relocated cmake/bin/ctest"
  let work = root / "real projects"
  work.mkdir(parents: true)?
  let env_map = child_environment(work)?
  var failures: List[Str] = []

  match try {
    let fmt_source = work / "fmt-source"
    let _ = fs.copy_tree(source_directory("fmt-source")?, fmt_source, parents: true, follow_symlinks: false)?
    let _ = run_command(["patch", "--batch", "--forward", "-p1", "-i", "/suite/fmt-missing-locale.patch"], fmt_source, env_map)?
    let build = configure(cmake, work, env_map, "fmt", fmt_source, ["-DFMT_TEST=ON", "-DFMT_DOC=OFF"])?
    let _ = run_command([cmake.display(), "--build", build.display(), "--parallel", "8"], work, env_map)?
    let report = run_command([ctest.display(), "--test-dir", build.display(), "--output-on-failure", "--parallel", "8", "--timeout", "120"], work, env_map)?
    let pattern = regex.compile(r"100% tests passed out of ([0-9]+)")?
    let captures = pattern.captures(report.output)
    if captures.len() < 2 or (captures[1].parse_int() ?? 0) == 0 {
      fail f"fmt ran no passing tests:\n{report.output}"
    }
    let locale = if env.get_or("MUSL_LOCPATH", "")? == "" { "; locale-specific assertions skipped without locale data" } else { "" }
    let count = captures[1]
    print f"fmt: built and passed {count} tests{locale}"
    Ok(())
  } {
    Ok(_) => {}
    Err(failure) => {
      failures += [f"test_fmt: {failure.message}"]
      print "test_fmt: failed; continuing with other projects"
    }
  }

  match try {
    let source = source_directory("zstd-source")? / "build/cmake"
    let build = configure(cmake, work, env_map, "zstd", source, ["-DZSTD_BUILD_PROGRAMS=ON", "-DZSTD_BUILD_SHARED=OFF"])?
    let _ = run_command([cmake.display(), "--build", build.display(), "--parallel", "8", "--target", "zstd"], work, env_map)?
    let program = build / "programs/zstd"
    let payload = work / "zstd-input"
    payload.write(repeat_text("locked real-project compression fixture\n", 100))?
    let compressed = work / "zstd-output.zst"
    let restored = work / "zstd-restored"
    let _ = run_command([program.display(), "-f", payload.display(), "-o", compressed.display()], work, env_map)?
    let _ = run_command([program.display(), "-d", "-f", compressed.display(), "-o", restored.display()], work, env_map)?
    if restored.read_bytes()? != payload.read_bytes()? {
      fail "zstd round trip changed the payload"
    }
    print "zstd: built and passed a compression round trip"
    Ok(())
  } {
    Ok(_) => {}
    Err(failure) => {
      failures += [f"test_zstd: {failure.message}"]
      print "test_zstd: failed; continuing with other projects"
    }
  }

  match try {
    let build = configure(cmake, work, env_map, "jpeg", source_directory("libjpeg-turbo-source")?, ["-DWITH_SIMD=OFF", "-DENABLE_SHARED=OFF"])?
    let _ = run_command([cmake.display(), "--build", build.display(), "--parallel", "8", "--target", "tjunittest-static"], work, env_map)?
    let report = run_command([(build / "tjunittest-static").display()], build, env_map, 600)?
    if !("Testing 8-bit precision" in report.output) or !("Done." in report.output) {
      fail f"tjunittest did not report exercised checks:\n{tail_text(report.output, 6000)}"
    }
    print "libjpeg-turbo: built and passed tjunittest"
    Ok(())
  } {
    Ok(_) => {}
    Err(failure) => {
      failures += [f"test_jpeg: {failure.message}"]
      print "test_jpeg: failed; continuing with other projects"
    }
  }

  match try {
    let _ = configure(cmake, work, env_map, "llvm", source_directory("llvm-project-source")? / "llvm", ["-DLLVM_ENABLE_PROJECTS=clang"])?
    print "LLVM with Clang: configured and generated"
    Ok(())
  } {
    Ok(_) => {}
    Err(failure) => {
      failures += [f"test_llvm: {failure.message}"]
      print "test_llvm: failed; continuing with other projects"
    }
  }

  if failures.len() > 0 {
    let listed = failures.join(separator: "\n")
    fail listed
  }
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"real project qualification failed: {failure.message}"
    exit 1
  }
}
