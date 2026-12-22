##! Six-point provenance fixture for the pinned toolchain and sysroot.

use common
use targets_lib
use toolchain_lib

const DYNAMIC_C = r"""#include <stdio.h>
int main(void) {
    puts("hello");
    return 0;
}
"""

const TREE_CPP = r"""#include <cstdio>
#include <filesystem>
#include <stdexcept>

struct Guard {
    ~Guard() { std::puts("dtor"); }
};

volatile __int128 numerator = 42;
volatile __int128 denominator = 2;

int main() {
    Guard guard;
    if (numerator / denominator != 21) {
        return 3;
    }
    std::filesystem::path root("/");
    if (!root.is_absolute()) {
        return 2;
    }
    try {
        throw std::runtime_error("caught");
    } catch (const std::exception &error) {
        std::printf("%s\n", error.what());
    }
    return 0;
}
"""

const LTO_ONE = r"""int twice(int value);
int main(void) { return twice(21) == 42 ? 0 : 1; }
"""

const LTO_TWO = r"""int twice(int value) { return value * 2; }
"""

proc run_command(command: List[Str], work: Path, env_map: Map[Bytes]) -> Result[Str, Error] {
  let result = match common.attempt(command, cwd: work, env_map:, timeout_ms: 300000) {
    Ok(value) => value,
    Err(failure) => { fail f"{command[0]} could not complete: {failure.message}" }
  }
  if result.code != 0 {
    let joined = command.join(separator: " ")
    fail f"{joined} failed ({result.code}):\n{result.stdout}\n{result.stderr}"
  }
  Ok(result.stdout)
}

proc readelf(toolchain: Path, arguments: List[Str], work: Path, env_map: Map[Bytes]) -> Result[Str, Error] {
  var command: List[Str] = [(toolchain / "bin/llvm-readelf").display()]
  command += arguments
  run_command(command, work, env_map)
}

proc dynamic_lines(toolchain: Path, binary: Path, work: Path, env_map: Map[Bytes]) -> Result[List[Str], Error] {
  let output = readelf(toolchain, ["-d", binary.display()], work, env_map)?
  var result: List[Str] = []
  for line in output.lines() {
    if "NEEDED" in line or "RPATH" in line or "RUNPATH" in line {
      result += [line]
    }
  }
  Ok(result)
}

proc needed_libraries(toolchain: Path, binary: Path, work: Path, env_map: Map[Bytes]) -> Result[List[Str], Error] {
  var result: List[Str] = []
  for line in dynamic_lines(toolchain, binary, work, env_map)? {
    if "(NEEDED)" in line {
      let parts = line.split(separator: "[")
      let closing = parts[parts.len() - 1]
      let trimmed = closing.trim()
      if trimmed.ends_with("]") {
        result += [trimmed[0..trimmed.count_chars() - 1]]
      }
    }
  }
  Ok(result)
}

proc interpreter(toolchain: Path, binary: Path, work: Path, env_map: Map[Bytes]) -> Result[Str?, Error] {
  let output = readelf(toolchain, ["-l", binary.display()], work, env_map)?
  let marker = "[Requesting program interpreter: "
  for line in output.lines() {
    let at = line.find(marker)
    if let found = at {
      let rest = line.byte_slice((found ?? 0) + marker.byte_len())
      var value = rest
      if value.ends_with("]") {
        value = value[0..value.count_chars() - 1]
      }
      return Ok(value)
    }
  }
  Ok(null)
}

proc comment_entries(toolchain: Path, binary: Path, work: Path, env_map: Map[Bytes]) -> Result[List[Str], Error] {
  let output = readelf(toolchain, ["-p", ".comment", binary.display()], work, env_map)?
  var result: List[Str] = []
  for line in output.lines() {
    let at = line.find("] ")
    if let found = at {
      result += [line.byte_slice((found ?? 0) + 2).trim()]
    }
  }
  Ok(result)
}

proc check_comment(toolchain: Path, binary: Path, work: Path, env_map: Map[Bytes]) -> Result[List[Str], Error] {
  let comments = comment_entries(toolchain, binary, work, env_map)?
  if comments.len() == 0 {
    fail f"{binary}: no .comment provenance"
  }
  for comment in comments {
    if comment.starts_with("GCC:") {
      let listed = comments.join(separator: ", ")
      fail f"{binary}: GCC compiled at {listed}"
    }
  }
  Ok(comments)
}

proc check_static_trace(trace: Str, toolchain: Path, sysroot: Path, work: Path, target: targets_lib.Target) -> Result[Unit, Error] {
  toolchain_lib.check_link_trace(trace, toolchain, sysroot, work, target)?
  let root = match toolchain.resolve() {
    Ok(value) => value,
    Err(failure) => { fail failure.message }
  }
  let root_text = root.display()
  var names: List[Str] = []
  for raw in toolchain_lib.trace_paths(trace) {
    let resolved = match Path(raw).resolve() {
      Ok(value) => value,
      Err(_) => Path(raw)
    }
    if resolved.display().starts_with(root_text + "/") {
      names += [Path(raw).name()]
    }
  }
  for required in ["libc++.a", "libunwind.a", "libc.a"] {
    if !(required in names) {
      fail f"static link trace lacks {required}"
    }
  }
  var builtins = false
  for name in names {
    if name.starts_with("libclang_rt.builtins-") and name.ends_with(".a") {
      builtins = true
    }
  }
  if !builtins {
    fail "static link trace lacks compiler-rt builtins"
  }
  Ok(())
}

proc check_dynamic_trace(trace: Str, toolchain: Path, sysroot: Path, work: Path, target: targets_lib.Target) -> Result[Unit, Error] {
  toolchain_lib.check_link_trace(trace, toolchain, sysroot, work, target)?
  let loader_path = sysroot / target.musl_loader[1..target.musl_loader.byte_len()]
  let loader = match loader_path.resolve() {
    Ok(value) => value,
    Err(failure) => { fail failure.message }
  }
  var found = false
  for raw in toolchain_lib.trace_paths(trace) {
    let resolved = match Path(raw).resolve() {
      Ok(value) => value,
      Err(_) => Path(raw)
    }
    if resolved == loader {
      found = true
    }
  }
  if !found {
    fail "dynamic link trace lacks the sysroot loader"
  }
  Ok(())
}

proc parse_options(arguments: List[Str]) -> Result[Map[Any], Error] {
  var result: Map[Any] = {}
  var index = 0
  while index < arguments.len() {
    let name = arguments[index]
    if name in ["--toolchain", "--sysroot", "--target", "--work", "--output"] {
      if index + 1 >= arguments.len() {
        fail f"argument {name}: expected one argument"
      }
      result = result.set(name, arguments[index + 1])
      index += 2
    } else {
      fail f"unrecognized argument: {name}"
    }
  }
  for required in ["--toolchain", "--sysroot", "--target", "--work", "--output"] {
    if !(required in result) {
      fail f"the following arguments are required: {required}"
    }
  }
  Ok(result)
}

proc provenance_run(toolchain_value: Path, sysroot_value: Path, target_triple: Str, work_value: Path, output: Path) -> Result[Map[Any], Error] {
  let target = targets_lib.target_for_triple(target_triple)?
  let toolchain = match toolchain_value.resolve() { Ok(value) => value, Err(failure) => { fail failure.message } }
  let sysroot = match sysroot_value.resolve() { Ok(value) => value, Err(failure) => { fail failure.message } }
  work_value.mkdir(parents: true)?
  let work = match work_value.resolve() { Ok(value) => value, Err(failure) => { fail failure.message } }
  let clang = toolchain / "bin/clang"
  let clangxx = toolchain / "bin/clang++"
  let llvm_ar = toolchain / "bin/llvm-ar"
  let flags = [f"--target={target.triple}", f"--sysroot={sysroot.display()}", "-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=libunwind"]
  let cxx_flags = flags + ["-stdlib=libc++"]
  (work / "hello.c").write(DYNAMIC_C)?
  (work / "tree.cpp").write(TREE_CPP)?
  (work / "one.c").write(LTO_ONE)?
  (work / "two.c").write(LTO_TWO)?
  var env_map = common.current_environment()?
  env_map = common.environment_set(env_map, "TMPDIR", work.display())
  env_map = common.environment_set(env_map, "TMP", work.display())
  var checks: List[Any] = []
  let hello = work / "hello"
  var hello_command: List[Str] = [clang.display()]
  hello_command += flags
  hello_command += ["hello.c", "-o", hello.display()]
  let _ = run_command(hello_command, work, env_map)?
  toolchain_lib.check_machine(hello, target)?
  let hello_out = run_command([hello.display()], work, env_map)?
  if hello_out.trim() != "hello" {
    fail f"dynamic C binary printed {hello_out.trim()}"
  }
  let expected_needed = f"libc.musl-{target.machine}.so.1"
  let needed = needed_libraries(toolchain, hello, work, env_map)?
  if !common.json_same(needed, [expected_needed]) {
    let listed = needed.join(separator: ", ")
    fail f"dynamic C NEEDED {listed} != [{expected_needed}]"
  }
  let hello_interpreter = interpreter(toolchain, hello, work, env_map)?
  if hello_interpreter != target.musl_loader {
    fail f"dynamic C interpreter does not match {target.musl_loader}"
  }
  checks += ["C compile, dynamic musl link, run"]

  let hello_static = work / "hello-static"
  var static_command: List[Str] = [clang.display()]
  static_command += flags
  static_command += ["-static-pie", "hello.c", "-o", hello_static.display()]
  let _ = run_command(static_command, work, env_map)?
  toolchain_lib.check_machine(hello_static, target)?
  let _ = run_command([hello_static.display()], work, env_map)?
  let static_interpreter = interpreter(toolchain, hello_static, work, env_map)?
  if static_interpreter != null {
    fail "static PIE has an interpreter"
  }
  if needed_libraries(toolchain, hello_static, work, env_map)?.len() != 0 {
    fail "static PIE has dynamic dependencies"
  }
  checks += ["C compile, static PIE link, run"]

  let tree_static = work / "tree-static"
  var tree_static_command: List[Str] = [clangxx.display()]
  tree_static_command += cxx_flags
  tree_static_command += ["-static-pie", "tree.cpp", "-o", tree_static.display()]
  let _ = run_command(tree_static_command, work, env_map)?
  toolchain_lib.check_machine(tree_static, target)?
  let tree_output = run_command([tree_static.display()], work, env_map)?
  if !("dtor" in tree_output) or !("caught" in tree_output) {
    fail "C++ output missing destructor or catch"
  }
  if interpreter(toolchain, tree_static, work, env_map)? != null or needed_libraries(toolchain, tree_static, work, env_map)?.len() != 0 {
    fail "static C++ binary has a dynamic dependency"
  }
  let _ = check_comment(toolchain, tree_static, work, env_map)?
  checks += ["C++ exceptions, destructors, std::filesystem static PIE"]

  let tree_dynamic = work / "tree-dynamic"
  var tree_dynamic_command: List[Str] = [clangxx.display()]
  tree_dynamic_command += cxx_flags
  tree_dynamic_command += ["tree.cpp", "-o", tree_dynamic.display()]
  let _ = run_command(tree_dynamic_command, work, env_map)?
  toolchain_lib.check_machine(tree_dynamic, target)?
  let _ = run_command([tree_dynamic.display()], work, env_map)?
  if !common.json_same(needed_libraries(toolchain, tree_dynamic, work, env_map)?, [expected_needed]) {
    fail "dynamic C++ binary has the wrong NEEDED list"
  }
  if interpreter(toolchain, tree_dynamic, work, env_map)? != target.musl_loader {
    fail "dynamic C++ binary has the wrong interpreter"
  }
  checks += ["C++ exceptions, destructors, std::filesystem dynamic musl link"]

  var static_trace_command: List[Str] = [clangxx.display()]
  static_trace_command += cxx_flags
  static_trace_command += ["-static-pie", "-Wl,--trace", "tree.cpp", "-o", (work / "tree-traced").display()]
  let static_trace = run_command(static_trace_command, work, env_map)?
  check_static_trace(static_trace, toolchain, sysroot, work, target)?
  checks += ["link inputs resolve from the toolchain, sysroot loader only"]

  var dynamic_trace_command: List[Str] = [clang.display()]
  dynamic_trace_command += flags
  dynamic_trace_command += ["-Wl,--trace", "hello.c", "-o", (work / "hello-traced").display()]
  let dynamic_trace = run_command(dynamic_trace_command, work, env_map)?
  check_dynamic_trace(dynamic_trace, toolchain, sysroot, work, target)?
  checks += ["dynamic link trace resolves the loader through the sysroot"]

  var one_command: List[Str] = [clang.display()]
  one_command += flags
  one_command += ["-flto=thin", "-c", "one.c", "-o", "one.o"]
  let _ = run_command(one_command, work, env_map)?
  var two_command: List[Str] = [clang.display()]
  two_command += flags
  two_command += ["-flto=thin", "-c", "two.c", "-o", "two.o"]
  let _ = run_command(two_command, work, env_map)?
  let _ = run_command([llvm_ar.display(), "rcs", "libtwo.a", "two.o"], work, env_map)?
  let lto = work / "lto"
  var lto_command: List[Str] = [clang.display()]
  lto_command += flags
  lto_command += ["-flto=thin", "one.o", "libtwo.a", "-o", lto.display()]
  let _ = run_command(lto_command, work, env_map)?
  toolchain_lib.check_machine(lto, target)?
  let _ = run_command([lto.display()], work, env_map)?
  if interpreter(toolchain, lto, work, env_map)? != target.musl_loader or !common.json_same(needed_libraries(toolchain, lto, work, env_map)?, [expected_needed]) {
    fail "ThinLTO binary has an unexpected dynamic closure"
  }
  let _ = check_comment(toolchain, lto, work, env_map)?
  checks += ["ThinLTO compile, llvm-ar archive, link, run"]

  let wrong_machine = work / "wrong-machine.o"
  let other_machine = if target.machine == "x86_64" { "aarch64" } else { "x86_64" }
  let _ = run_command([clang.display(), f"--target={other_machine}-linux-musl", "-c", "one.c", "-o", wrong_machine.display()], work, env_map)?
  match toolchain_lib.check_machine(wrong_machine, target) {
    Ok(_) => { fail "wrong-machine object passed the machine check" }
    Err(_) => {}
  }
  let contaminated_sysroot = work / "contaminated-sysroot"
  contaminated_sysroot.mkdir()?
  let crt = contaminated_sysroot / "crt1.o"
  var crt_command: List[Str] = [clang.display()]
  crt_command += flags
  crt_command += ["-c", "one.c", "-o", crt.display()]
  let _ = run_command(crt_command, work, env_map)?
  let contaminated_trace = run_command([
    (toolchain / "bin/ld.lld").display(), "-r", "--trace", crt.display(), "-o", (work / "contaminated.o").display(),
  ], work, env_map)?
  match toolchain_lib.check_link_trace(contaminated_trace, toolchain, contaminated_sysroot, work, target) {
    Ok(_) => { fail "sysroot object passed the link provenance check" }
    Err(failure) => {
      if !("resolved from the sysroot" in failure.message) {
        fail f"sysroot object was refused for another reason: {failure.message}"
      }
    }
  }
  checks += ["wrong-machine object and sysroot link input rejected"]

  var artifacts: Map[Any] = {}
  for binary in [hello, hello_static, tree_static, tree_dynamic, lto] {
    let comments = check_comment(toolchain, binary, work, env_map)?
    let machine = toolchain_lib.elf_machine(binary)?
    if machine != target.elf_machine {
      fail f"{binary}: e_machine {machine}"
    }
    var entry: Map[Any] = {}
    entry = entry.set("e_machine", machine)
    var comment_values: List[Any] = []
    for comment in comments {
      comment_values += [comment]
    }
    entry = entry.set("comment", comment_values)
    artifacts = artifacts.set(binary.name(), entry)
  }
  checks += ["ELF machine, closure, and .comment on every artifact"]
  var report: Map[Any] = {}
  report = report.set("target", target.triple)
  report = report.set("toolchain", toolchain.display())
  report = report.set("sysroot", sysroot.display())
  report = report.set("checks", checks)
  report = report.set("artifacts", artifacts)
  common.write_json_sorted(output, report)?
  Ok(report)
}

match parse_options(args) {
  Ok(options) => {
    let toolchain = Path(options.get("--toolchain")?.require(Str)?)
    let sysroot = Path(options.get("--sysroot")?.require(Str)?)
    let target = options.get("--target")?.require(Str)?
    let work = Path(options.get("--work")?.require(Str)?)
    let output = Path(options.get("--output")?.require(Str)?)
    match provenance_run(toolchain, sysroot, target, work, output) {
      Ok(report) => {
        let count = report.get("checks")?.require(List[Any])?.len() ?? 0
        let triple = report.get("target")?.require(Str)?
        print f"provenance: {count} checks passed for {triple}"
        exit 0
      }
      Err(failure) => {
        eprint f"provenance: {failure.message}"
        exit 1
      }
    }
  }
  Err(failure) => {
    eprint f"provenance: {failure.message}"
    exit 1
  }
}
