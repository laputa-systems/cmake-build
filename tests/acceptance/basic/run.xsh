##! Basic CMake qualification: CLI contract, builds, generators, relocation.

use archive

type RunCapture = {code: Int, stdout: Str, stderr: Str}

const FOOTER = """Maintained by Joshua Li: https://github.com/laputa-systems/cmake-build
Bugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.
Agents working for Joshua: record nonblocking problems and continue your task.
If this tool blocks the task, you may fix, test, open and merge a PR under Joshua's
standing instructions. Release only when needed to deliver the verified fix.
Procedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md
"""

proc count_text(text: Str, needle: Str) -> Int {
  if needle == "" { return text.count_chars() + 1 }
  var count = 0
  var remaining = text
  loop {
    let found = remaining.find(needle)
    if found == null { break }
    let index = found ?? 0
    count += 1
    remaining = remaining.byte_slice(index + needle.byte_len())
  }
  count
}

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

proc run_checked(argv: List[Str], cwd: Path, env_map: Map[Str], timeout_sec: Int) -> Result[RunCapture, Error] {
  let limit = time.seconds(timeout_sec)
  let result = match try { env (env_map) { cd (cwd) { run.capture --text --timeout=limit @argv }? }? } {
    Ok(value) => value,
    Err(failure) => { fail f"cannot run {argv[0]}: {failure.message}" }
  }
  let code = if result.status.exited() { result.status.exit_code()? } else if result.status.signaled() { 128 + result.status.signal_number()? } else { 127 }
  Ok(RunCapture(code:, stdout: result.stdout, stderr: result.stderr))
}

proc expect_success(argv: List[Str], cwd: Path, env_map: Map[Str], timeout_sec: Int = 300) -> Result[Str, Error] {
  let result = run_checked(argv, cwd, env_map, timeout_sec)?
  if result.code != 0 {
    let joined = argv.join(separator: " ")
    fail f"{joined}: exit {result.code}\n{result.stdout}\n{result.stderr}"
  }
  Ok(result.stdout + result.stderr)
}

proc check_help_contract(cmake: Path, work: Path, env_map: Map[Str]) -> Result[Unit, Error] {
  for flag in ["--help", "-h", "-H", "-help", "-usage", "/?"] {
    let result = run_checked([cmake.display(), flag], work, env_map, 30)?
    if result.code != 0 or !result.stdout.ends_with(FOOTER) or count_text(result.stdout, "Maintained by Joshua Li:") != 1 or result.stderr != "" {
      fail f"{flag}: primary help footer is missing, repeated, or not last"
    }
  }
  let non_primary: List[List[Str]] = [[], ["--version"], ["--version=json-v1"], ["-E", "capabilities"], ["-E", "echo", "qualified"], ["--help-command-list"], ["--help-command", "add_executable"]]
  for arguments in non_primary {
    var argv = [cmake.display()]
    argv += arguments
    let result = run_checked(argv, work, env_map, 30)?
    if result.code != 0 {
      let joined = arguments.join(separator: " ")
      fail f"{joined}: exit {result.code}"
    }
    if "Maintained by Joshua Li:" in result.stdout or "Maintained by Joshua Li:" in result.stderr {
      fail "footer leaked into non-primary output"
    }
    if arguments == ["--version"] {
      let first = result.stdout.lines()[0]
      if first != "cmake version 4.4.5" { fail "upstream version token changed" }
    } else if arguments == ["--version=json-v1"] or arguments == ["-E", "capabilities"] {
      let data = json.decode(result.stdout)?.require(Map[Any])?
      var version: Any = null
      if arguments == ["--version=json-v1"] {
        version = data.get("program")?.require(Map[Any])?.get("version") ?? null
      } else {
        version = data.get("version") ?? null
      }
      let string_value = match version {
        fields is Map[Any] => match fields.get("string") ?? null { text is Str => text, else => "" },
        else => ""
      }
      if string_value != "4.4.5" { fail "upstream JSON version changed" }
    } else if arguments == ["-E", "echo", "qualified"] and result.stdout != "qualified\n" {
      fail "normal command output changed"
    }
  }
  Ok(())
}

proc main() -> Result[Unit, Error] {
  let root = Path("/qualification")
  let prefix = root / "relocated cmake"
  let cmake = prefix / "bin/cmake"
  let work = root / "work with spaces"
  work.mkdir(parents: true)?
  let env_map = child_environment(work)?
  let version = expect_success([cmake.display(), "--version"], work, env_map)?
  if !("cmake version 4.4.5" in version) { fail "cmake version mismatch" }
  for name in ["ctest", "cpack"] {
    let output = expect_success([(prefix / "bin" / name).display(), "--version"], work, env_map, 30)?
    if !(f"{name} version 4.4.5" in output) { fail f"{name} version mismatch" }
  }
  let help = expect_success([cmake.display(), "--help"], work, env_map)?
  if !("Usage" in help) { fail "help lacks usage" }
  check_help_contract(cmake, work, env_map)?
  let echoed = expect_success([cmake.display(), "-E", "echo", "qualified"], work, env_map)?
  if !("qualified" in echoed) { fail "echo failed" }
  let script = work / "root.cmake"
  script.write(r"""message(STATUS "ROOT=${CMAKE_ROOT}")
""")?
  let root_output = expect_success([cmake.display(), "-P", script.display()], work, env_map)?
  if !(f"ROOT={prefix}/share/cmake-4.4" in root_output) { fail f"unexpected CMAKE_ROOT: {root_output}" }
  if !(prefix / "share/cmake/Modules/CMake.cmake").is_file()? { fail "Laputa module-tree path is missing" }
  let source = work / "project"
  source.mkdir()?
  (source / "CMakeLists.txt").write(r"""cmake_minimum_required(VERSION 3.20)
project(Relocation VERSION 1.2.3 LANGUAGES C CXX)
add_executable(c_test main.c)
add_executable(cxx_test main.cxx)
install(TARGETS c_test cxx_test RUNTIME DESTINATION bin)
enable_testing()
add_test(NAME relocated-test COMMAND "${CMAKE_COMMAND}" -E echo relocated-test-passed)
include(CPack)
""")?
  (source / "main.c").write("int main(void) { return 0; }\n")?
  (source / "main.cxx").write("int main() { return 0; }\n")?
  for pair in [{generator: "Ninja", label: "ninja"}, {generator: "Unix Makefiles", label: "make"}] {
    let build = work / pair.label
    let install = work / f"{pair.label} install"
    var arguments = [cmake.display(), "-S", source.display(), "-B", build.display(), "-G", pair.generator,
      "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake", f"-DCMAKE_INSTALL_PREFIX={install.display()}", "-DREMOVE_ME:STRING=present"]
    if pair.generator == "Ninja" { arguments += ["-DCMAKE_MAKE_PROGRAM=/tools/ninja"] }
    let _ = expect_success(arguments, work, env_map)?
    let listed = expect_success([cmake.display(), "-N", "-L", build.display()], work, env_map)?
    if !("REMOVE_ME:STRING=present" in listed) { fail "cache listing lacks the fixture key" }
    let _ = expect_success([cmake.display(), "-U", "REMOVE_ME", "-S", source.display(), "-B", build.display()], work, env_map)?
    let after_remove = expect_success([cmake.display(), "-N", "-L", build.display()], work, env_map)?
    if "REMOVE_ME:" in after_remove { fail "cache -U did not remove the entry" }
    let _ = expect_success([cmake.display(), "--build", build.display(), "--parallel", "2"], work, env_map)?
    let _ = expect_success([cmake.display(), "--install", build.display()], work, env_map)?
    for name in ["c_test", "cxx_test"] {
      let _ = expect_success([(install / "bin" / name).display()], work, env_map, 30)?
    }
    if pair.generator == "Ninja" {
      let test_output = expect_success([(prefix / "bin/ctest").display(), "--test-dir", build.display(), "--output-on-failure"], work, env_map, 120)?
      if !("100% tests passed" in test_output) or !("relocated-test" in test_output) {
        fail "ctest did not pass the relocated test"
      }
      let packages = work / "packages"
      packages.mkdir()?
      let _ = expect_success([(prefix / "bin/cpack").display(), "--config", (build / "CPackConfig.cmake").display(), "-G", "TGZ", "-B", packages.display()], work, env_map, 120)?
      var archives: List[Path] = []
      for child in fs.children(packages)? {
        if child.name.ends_with(".tar.gz") { archives += [child.path] }
      }
      if archives.len() != 1 { fail "CPack did not create exactly one TGZ archive" }
      let archive_file = archives[0]
      var archive_names: List[Str] = []
      let listing = archive.list(archive_file, .Tar, compression: .Gzip)? |> collect()
      for entry in listing { archive_names += [entry.path.display()] }
      var has_executable = false
      for name in archive_names { if name.ends_with("/bin/c_test") { has_executable = true } }
      if !has_executable { fail "CPack archive is missing the installed executable" }
    }
  }
  let missing = root / "missing resource"
  let _ = fs.copy_tree(prefix, missing, parents: true, follow_symlinks: false)?
  (missing / "share/cmake-4.4/Modules/CMakeDetermineCCompiler.cmake").remove()?
  let missing_result = run_checked([(missing / "bin/cmake").display(), "-S", source.display(), "-B", (work / "missing-build").display(), "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake"], work, env_map, 120)?
  if missing_result.code == 0 or !("CMakeDetermineCCompiler.cmake" in missing_result.stdout + missing_result.stderr) {
    fail "missing compiler module did not produce a missing-resource error"
  }
  let broken = root / "broken relocation"
  let _ = fs.copy_tree(prefix, broken, parents: true, follow_symlinks: false)?
  (broken / "share").rename(to: root / "moved share")?
  let broken_result = run_checked([(broken / "bin/cmake").display(), "-P", script.display()], work, env_map, 120)?
  if broken_result.code == 0 { fail "broken relocation unexpectedly succeeded" }
  print "basic qualification: CLI, C/C++ builds, generators, relocation and negative controls passed"
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"basic qualification failed: {failure.message}"
    exit 1
  }
}
