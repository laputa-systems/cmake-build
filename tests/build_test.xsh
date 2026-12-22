##! Targets, bootstrap, reference and CMake build command lines and inventory.

use archive
use cmake_lib
use common
use inputs_lib
use support
use targets_lib

const FAKE_CMAKE = r"""#!/bin/sh
dir=${0%/*}
{
  printf 'BEGIN\n'
  printf 'CWD=%s\n' "$PWD"
  printf 'ARGV'
  for arg in "$@"; do printf ' <%s>' "$arg"; done
  printf '\n'
  for name in CC CXX AR RANLIB NM STRIP OBJCOPY READELF TARGET CFLAGS CXXFLAGS LDFLAGS BOOTSTRAP_FIXTURE KACHE_CC_PATH_NORMALIZE XDG_CACHE_HOME XDG_CONFIG_HOME; do
    eval "value=\${$name-}"
    printf '%s=%s\n' "$name" "$value"
  done
} >> "$dir/log"
if [ "$1" = "--version" ]; then
  cat "$dir/version"
fi
if [ "$1" = "-E" ] && [ "$2" = "capabilities" ]; then
  cat "$dir/capabilities" 2>/dev/null || true
fi
exit 0
"""

const FAKE_EXECUTABLE = r"""#!/bin/sh
dir=${0%/*}
{
  printf 'BEGIN\n'
  printf 'CWD=%s\n' "$PWD"
  printf 'ARGV'
  for arg in "$@"; do printf ' <%s>' "$arg"; done
  printf '\n'
  for name in CC CXX AR RANLIB NM STRIP OBJCOPY READELF TARGET CFLAGS CXXFLAGS LDFLAGS; do
    eval "value=\${$name-}"
    printf '%s=%s\n' "$name" "$value"
  done
} >> "$dir/log"
exit 0
"""

proc write_executable(path: Path, text: Str) -> Result[Unit, Error] {
  path.write(text)?
  path.chmod(0o755)?
  Ok(())
}

proc read_lines(path: Path) -> Result[List[Str], Error] {
  if !common.is_file(path) {
    return Ok([])
  }
  Ok(path.read_text()?.lines())
}

proc log_contains(log: List[Str], needle: Str, label: Str) -> Result[Unit, Error] {
  for line in log {
    if needle in line {
      return Ok(())
    }
  }
  let shown = log.join(separator: " | ")
  fail f"{label} missing: {needle} not in {shown}"
}

proc log_prefix(log: List[Str], prefix: Str, label: Str) -> Result[Str, Error] {
  for line in log {
    if line.starts_with(prefix) {
      return Ok(line.byte_slice(prefix.byte_len()))
    }
  }
  fail f"{label} missing: no line starts with {prefix}"
}

proc make_source_archive(scratch: Path, label: Str, wrapper: Str, files: List[Map[Any]]) -> Result[Path, Error] {
  let root = scratch / f"{label}-root"
  let inner = root / wrapper
  inner.mkdir(parents: true)?
  for item in files {
    let relative = item.get("path")?.require(Str)?
    let location = inner / relative
    location.parent().mkdir(parents: true)?
    location.write(item.get("content")?.require(Str)?)?
    if item.get("exec")?.require(Bool)? ?? false {
      location.chmod(0o755)?
    }
  }
  let destination = scratch / f"{label}.tar.gz"
  let _ = archive.create(destination, root, [Path(wrapper)], .Tar, compression: .Gzip)?
  Ok(destination)
}

test targets_preserve_architecture_and_cpu_baselines {
  let cases = [
    {triple: "x86_64-unknown-linux-musl", machine: "x86_64", family: "linux-musl", format: "elf", arch: "x86_64", platform: "linux/amd64", loader: "/lib/ld-musl-x86_64.so.1", machine_id: 62, baseline: "x86-64-v3", deployment: "", cflags: ["-march=x86-64-v3", "-madx", "-maes", "-mpclmul"], rustflags: ["-C", "target-cpu=x86-64-v3", "-C", "target-feature=+adx,+aes,+pclmulqdq"]},
    {triple: "aarch64-unknown-linux-musl", machine: "aarch64", family: "linux-musl", format: "elf", arch: "aarch64", platform: "linux/arm64", loader: "/lib/ld-musl-aarch64.so.1", machine_id: 183, baseline: "armv8-a+crypto", deployment: "", cflags: ["-march=armv8-a+crypto"], rustflags: ["-C", "target-feature=+aes,+sha2"]},
    {triple: "aarch64-apple-darwin", machine: "arm64", family: "macos", format: "mach-o", arch: "", platform: "", loader: "", machine_id: 0, baseline: "apple-m1", deployment: "27.0", cflags: ["-mcpu=apple-m1"], rustflags: ["-C", "target-cpu=apple-m1"]},
  ]
  for item in cases {
    let description = targets_lib.target_for_triple(item.triple)?
    assert description.triple == item.triple, item.triple
    assert description.machine == item.machine and description.family == item.family, item.triple
    assert description.executable_format == item.format, item.triple
    assert description.alpine_arch == item.arch, item.triple
    assert description.docker_platform == item.platform, item.triple
    assert description.musl_loader == item.loader, item.triple
    assert description.elf_machine == item.machine_id, item.triple
    assert description.cpu_baseline == item.baseline, item.triple
    assert description.deployment_target == item.deployment, item.triple
    assert common.json_same(description.cpu_cflags, item.cflags), item.triple
    assert common.json_same(description.cpu_rustflags, item.rustflags), item.triple
  }
  for triple in ["riscv64-unknown-linux-musl", "x86_64-apple-darwin"] {
    match targets_lib.target_for_triple(triple) {
      Ok(_) => test.fail(f"unsupported target accepted: {triple}"),
      Err(failure) => assert f"target not implemented: {triple}" in failure.message, failure.message
    }
  }
  let native = targets_lib.native_target()?
  assert native.triple in targets_lib.TRIPLES, native.triple
}

test flag_values_do_not_start_and_end_with_quotes {
  assert common.shell_join(["-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=libunwind"]) == "-fuse-ld=lld --rtlib=compiler-rt --unwindlib=libunwind", "flags"
  assert common.shell_join(["--sysroot=/a b", "", "it's"]) == r"""'--sysroot=/a b' '' 'it'"'"'s'""", "quoting"
}

test bootstrap_build_command_and_toolchain_file { |ctx|
  let scratch = support.scratch(ctx, "bootstrap")?
  let directory = scratch / "bootstrap"
  directory.mkdir()?
  let tool = scratch / "tools"
  tool.mkdir()?
  let fake_cmake = tool / "cmake"
  write_executable(fake_cmake, FAKE_CMAKE)?
  (tool / "version").write("cmake version 4.3.4\n")?
  let fake_samu = tool / "samu"
  write_executable(fake_samu, FAKE_EXECUTABLE)?
  let cmake_archive = make_source_archive(scratch, "cmake", "cmake-release", [
    {path: "version", content: "cmake", exec: false},
  ])?
  let samurai_archive = make_source_archive(scratch, "samurai", "samurai-release", [
    {path: "version", content: "samurai", exec: false},
    {path: "Makefile", content: "all:\n\t@true\n", exec: false},
    {path: "samu", content: FAKE_EXECUTABLE, exec: true},
  ])?
  let ninja_archive = make_source_archive(scratch, "ninja", "ninja-release", [
    {path: "version", content: "ninja", exec: false},
  ])?
  let tc = scratch / "fixture tools"
  let sysroot = scratch / "fixture sysroot"
  let description = targets_lib.target_for_triple("aarch64-unknown-linux-musl")?
  cmake_lib.bootstrap_build(cmake_archive, samurai_archive, ninja_archive, directory, tc, sysroot, description, "4.3.4", fake_cmake)?
  let log = read_lines(tool / "log")?
  var count = 0
  for line in log {
    if line == "BEGIN" { count += 1 }
  }
  assert count == 2, f"command count {count}"
  var commands: List[Str] = []
  for line in log {
    if line.starts_with("ARGV") { commands += [line] }
  }
  assert "--version" in commands[0], commands[0]
  let jobs = if cpu.count() > 0 { cpu.count() } else { 1 }
  let ninja_dir = (directory / "ninja-build").display()
  assert "<-S>" in commands[1] and "ninja-release" in commands[1], commands[1]
  let samu_log = read_lines(directory / "samurai/samurai-release/log")?
  let _ = log_contains(samu_log, f"<-C> <{ninja_dir}> <-j{jobs}>", "samurai invocation")?
  let clang_path = (tc / "bin/clang").display()
  let clangxx_path = (tc / "bin/clang++").display()
  let ar_path = (tc / "bin/llvm-ar").display()
  let ranlib_path = (tc / "bin/llvm-ranlib").display()
  let nm_path = (tc / "bin/llvm-nm").display()
  let strip_path = (tc / "bin/llvm-strip").display()
  let objcopy_path = (tc / "bin/llvm-objcopy").display()
  let readelf_path = (tc / "bin/llvm-readelf").display()
  let linker_path = (tc / "bin/ld.lld").display()
  let _ = log_prefix(log, "CC=", "CC")?
  let _ = log_contains(log, f"CC={clang_path}", "CC")?
  let _ = log_contains(log, f"CXX={clangxx_path}", "CXX")?
  let _ = log_contains(log, f"AR={ar_path}", "AR")?
  let _ = log_contains(log, "TARGET=aarch64-unknown-linux-musl", "TARGET")?
  let flag_list = ["--target=aarch64-unknown-linux-musl", f"--sysroot={sysroot.display()}", "-march=armv8-a+crypto", "-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=libunwind"]
  let cxx_list = flag_list + ["-stdlib=libc++"]
  let c_flags = common.shell_join(flag_list)
  let cxx_flags = common.shell_join(cxx_list)
  let _ = log_contains(log, f"CFLAGS={c_flags}", "CFLAGS")?
  let _ = log_contains(log, f"CXXFLAGS={cxx_flags}", "CXXFLAGS")?
  let _ = log_contains(log, f"LDFLAGS={c_flags}", "LDFLAGS")?
  let sysroot_text = sysroot.display()
  let hardening = ["-fstack-protector-strong", "-fstack-clash-protection"]
  let c_init = common.shell_join(flag_list + hardening)
  let cxx_init = common.shell_join(cxx_list + hardening)
  let expected = [
    f"set(CMAKE_C_COMPILER \"{clang_path}\")",
    f"set(CMAKE_CXX_COMPILER \"{clangxx_path}\")",
    f"set(CMAKE_AR \"{ar_path}\")",
    f"set(CMAKE_RANLIB \"{ranlib_path}\")",
    f"set(CMAKE_NM \"{nm_path}\")",
    f"set(CMAKE_STRIP \"{strip_path}\")",
    f"set(CMAKE_OBJCOPY \"{objcopy_path}\")",
    f"set(CMAKE_READELF \"{readelf_path}\")",
    f"set(CMAKE_LINKER \"{linker_path}\")",
    f"set(CMAKE_SYSROOT \"{sysroot_text}\")",
    f"set(CMAKE_C_FLAGS_INIT \"{c_init}\")",
    f"set(CMAKE_CXX_FLAGS_INIT \"{cxx_init}\")",
    "set(CMAKE_EXE_LINKER_FLAGS_INIT \"-static-pie -Wl,-z,relro,-z,now,-z,noexecstack\")",
  ]
  let toolchain = (directory / "toolchain.cmake").read_text()?
  let expected_text = expected.join(separator: "\n") + "\n"
  assert toolchain == expected_text, toolchain
  assert (directory / "source/cmake-release/version").read_text()? == "cmake", "cmake source"
  assert (directory / "samurai/samurai-release/version").read_text()? == "samurai", "samurai source"
  assert (directory / "ninja-source/ninja-release/version").read_text()? == "ninja", "ninja source"
}

test bootstrap_rejects_wrong_version_and_layout { |ctx|
  let scratch = support.scratch(ctx, "bootstrap-invalid")?
  let directory = scratch / "bootstrap"
  directory.mkdir()?
  let tool = scratch / "tools"
  tool.mkdir()?
  let fake_cmake = tool / "cmake"
  write_executable(fake_cmake, FAKE_CMAKE)?
  (tool / "version").write("cmake version 1.0\n")?
  let flat_root = scratch / "flat-root"
  flat_root.mkdir(parents: true)?
  (flat_root / "file").write("x")?
  let flat = scratch / "flat.tar.gz"
  let _ = archive.create(flat, flat_root, [Path("file")], .Tar, compression: .Gzip)?
  let description = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  match cmake_lib.bootstrap_build(flat, flat, flat, directory, tool, tool, description, "4.3.4", fake_cmake) {
    Ok(_) => test.fail("wrong bootstrap CMake version accepted"),
    Err(failure) => assert "bootstrap CMake version cmake version 1.0 != 4.3.4" in failure.message, failure.message
  }
  (tool / "version").write("cmake version 4.3.4\n")?
  let extra_root = scratch / "bad-cmake-extra"
  (extra_root / "first").mkdir(parents: true)?
  (extra_root / "first/file").write("x")?
  (extra_root / "second").mkdir(parents: true)?
  (extra_root / "second/file").write("y")?
  let extra = scratch / "bad-cmake-extra.tar.gz"
  let _ = archive.create(extra, extra_root, [Path("first"), Path("second")], .Tar, compression: .Gzip)?
  let good_samurai = make_source_archive(scratch, "good-samurai", "samurai-release", [
    {path: "Makefile", content: "all:\n\t@true\n", exec: false},
    {path: "samu", content: FAKE_EXECUTABLE, exec: true},
  ])?
  var case_index = 0
  for bad_source in [flat, extra] {
    case_index += 1
    let case_directory = scratch / f"invalid-case-{case_index}"
    case_directory.mkdir()?
    match cmake_lib.bootstrap_build(bad_source, good_samurai, good_samurai, case_directory, tool, tool, description, "4.3.4", fake_cmake) {
      Ok(_) => test.fail("invalid source archive accepted"),
      Err(failure) => assert "expected one source directory" in failure.message, failure.message
    }
  }
  let _ = extra_root
}

test bootstrap_configure_uses_toolchain_and_native_fixture { |ctx|
  let scratch = support.scratch(ctx, "bootstrap-configure")?
  let staged = scratch / "bootstrap"
  (staged / "source/cmake-release").mkdir(parents: true)?
  (staged / "source/cmake-release/CMakeLists.txt").write("project(fixture)\n")?
  (staged / "ninja-build").mkdir(parents: true)?
  (staged / "toolchain.cmake").write("# toolchain\n")?
  let tool = scratch / "tools"
  tool.mkdir()?
  let fake_cmake = tool / "cmake"
  write_executable(fake_cmake, FAKE_CMAKE)?
  (tool / "version").write("cmake version 4.4.5\n")?
  let config = scratch / "configure"
  config.mkdir()?
  let tcdir = scratch / "toolchain"
  let description = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  cmake_lib.bootstrap_configure(staged, config, tcdir, description, fake_cmake)?
  let log = read_lines(tool / "log")?
  var commands: List[Str] = []
  for line in log {
    if line.starts_with("ARGV") { commands += [line] }
  }
  assert commands.len() == 2, f"configure commands {commands.len()}"
  let source = (staged / "source/cmake-release").display()
  let ninja = (staged / "ninja-build/ninja").display()
  let toolchain = (staged / "toolchain.cmake").display()
  let config_text = config.display()
  assert commands[0] == f"ARGV <-S> <{source}> <-B> <{config_text}> <-G> <Ninja> <-DCMAKE_MAKE_PROGRAM={ninja}> <-DCMAKE_TOOLCHAIN_FILE={toolchain}> <-DCMAKE_BUILD_TYPE=Release> <-DCMAKE_USE_OPENSSL=OFF> <-DBUILD_CursesDialog=OFF> <-DBUILD_QtDialog=OFF> <-DCMAKE_USE_SYSTEM_LIBRARIES=OFF> <-DCMake_ENABLE_DEBUGGER=ON>", commands[0]
  let repo = support.repo_root()?
  let fixture = (repo / "tests/fixtures/native").display()
  let native_check = (config / "native-check").display()
  assert commands[1] == f"ARGV <-S> <{fixture}> <-B> <{native_check}> <-DCMAKE_TOOLCHAIN_FILE={toolchain}>", commands[1]
  let _ = log_contains(log, "CC=" + (tcdir / "bin/clang").display(), "configure CC")?
  let _ = log_contains(log, "TARGET=x86_64-unknown-linux-musl", "configure TARGET")?
}

test reference_build_uses_unmodified_source_and_reports_version { |ctx|
  let scratch = support.scratch(ctx, "reference")?
  let tool = scratch / "tools"
  tool.mkdir()?
  let fake_cmake = tool / "cmake"
  write_executable(fake_cmake, FAKE_CMAKE)?
  (tool / "version").write("cmake version 4.4.5\n")?
  let bootstrap = scratch / "bootstrap"
  (bootstrap / "source/cmake-release").mkdir(parents: true)?
  (bootstrap / "source/cmake-release/CMakeLists.txt").write("upstream source")?
  (bootstrap / "source/cmake-release/alias.txt").symlink(to: Path("CMakeLists.txt"))?
  (bootstrap / "ninja-build").mkdir(parents: true)?
  let fake_ninja = bootstrap / "ninja-build/ninja"
  write_executable(fake_ninja, FAKE_EXECUTABLE)?
  let prepared = scratch / "prepared"
  (prepared / "toolchain").mkdir(parents: true)?
  let output = scratch / "reference output"
  (output / "build/bin").mkdir(parents: true)?
  let built_cmake = output / "build/bin/cmake"
  write_executable(built_cmake, FAKE_CMAKE)?
  (output / "build/bin/version").write("cmake version 4.4.5\n")?
  (output / "build/bin/log").write("")?
  let description = targets_lib.target_for_triple("aarch64-unknown-linux-musl")?
  cmake_lib.reference_build(bootstrap, prepared, output, description, "4.4.5", fake_cmake)?
  let copied = output / "source"
  assert (copied / "CMakeLists.txt").read_text()? == "upstream source", "source copy"
  assert (copied / "alias.txt").readlink()?.display() == "CMakeLists.txt", "symlink copy"
  let log = read_lines(tool / "log")?
  var commands: List[Str] = []
  for line in log {
    if line.starts_with("ARGV") { commands += [line] }
  }
  assert commands.len() == 1, f"reference cmake commands {commands.len()}"
  let tree = (output / "build").display()
  let ninja = fake_ninja.display()
  let toolchain_file = (bootstrap / "toolchain.cmake").display()
  let jobs = if cpu.count() > 0 { cpu.count() } else { 1 }
  assert commands[0] == f"ARGV <-S> <{copied.display()}> <-B> <{tree}> <-G> <Ninja> <-DCMAKE_MAKE_PROGRAM={ninja}> <-DCMAKE_TOOLCHAIN_FILE={toolchain_file}> <-DCMAKE_BUILD_TYPE=Release> <-DCMAKE_USE_OPENSSL=OFF> <-DBUILD_CursesDialog=OFF> <-DBUILD_QtDialog=OFF> <-DCMAKE_USE_SYSTEM_LIBRARIES=OFF> <-DCMake_ENABLE_DEBUGGER=ON>", commands[0]
  let ninja_log = read_lines(bootstrap / "ninja-build/log")?
  let _ = log_contains(ninja_log, f"<-C> <{tree}> <-j{jobs}>", "ninja invocation")?
  let _ = log_contains(log, "CC=" + (prepared / "toolchain/bin/clang").display(), "reference CC")?
  let _ = log_contains(log, "TARGET=aarch64-unknown-linux-musl", "reference TARGET")?
  let invalid = scratch / "invalid"
  (invalid / "source").mkdir(parents: true)?
  (invalid / "source/file").write("x")?
  match cmake_lib.reference_build(invalid, prepared, scratch / "out-invalid", description, "4.4.5", fake_cmake) {
    Ok(_) => test.fail("invalid reference layout accepted"),
    Err(failure) => assert "reference source has an invalid layout" in failure.message, failure.message
  }
  (output / "build/bin/version").write("cmake version 4.4.4\n")?
  let wrong_output = scratch / "wrong output"
  (wrong_output / "build/bin").mkdir(parents: true)?
  write_executable(wrong_output / "build/bin/cmake", FAKE_CMAKE)?
  (wrong_output / "build/bin/version").write("cmake version 4.4.4\n")?
  (wrong_output / "build/bin/log").write("")?
  match cmake_lib.reference_build(bootstrap, prepared, wrong_output, description, "4.4.5", fake_cmake) {
    Ok(_) => test.fail("wrong reference version accepted"),
    Err(failure) => assert "unmodified reference does not report CMake 4.4.5" in failure.message, failure.message
  }
}

test capabilities_require_exact_version_tls_and_debugger {
  let valid = "{\"version\":{\"string\":\"4.4.5\"},\"tls\":true,\"debugger\":true}"
  cmake_lib.check_capabilities(valid, "4.4.5")?
  let cases = [
    {output: "not json", message: "CMake capabilities are not valid JSON"},
    {output: "[]", message: "CMake capabilities lack a version"},
    {output: "{\"version\":\"4.4.5\"}", message: "CMake capabilities lack a version"},
    {output: "{\"version\":{}}", message: "CMake version does not match 4.4.5"},
    {output: "{\"version\":{\"string\":\"4.4.4\"},\"tls\":true,\"debugger\":true}", message: "CMake version does not match 4.4.5"},
    {output: "{\"version\":{\"string\":\"4.4.5\"},\"tls\":1,\"debugger\":true}", message: "CMake must include TLS and the debugger"},
    {output: "{\"version\":{\"string\":\"4.4.5\"},\"tls\":true,\"debugger\":\"true\"}", message: "CMake must include TLS and the debugger"},
    {output: "{\"version\":{\"string\":\"4.4.5\"},\"tls\":true,\"debugger\":false}", message: "CMake must include TLS and the debugger"},
  ]
  for item in cases {
    match cmake_lib.check_capabilities(item.output, "4.4.5") {
      Ok(_) => test.fail(f"invalid capabilities accepted: {item.output}"),
      Err(failure) => assert item.message in failure.message, failure.message
    }
  }
}

test dependency_inventory_matches_graph_and_link_evidence { |ctx|
  let scratch = support.scratch(ctx, "dependencies")?
  let graph = r"""
  "node0" [ label = "cmake" ];
  "node1" [ label = "ctest" ];
  "node2" [ label = "cpack" ];
  "node3" [ label = "cmcurl\n(vendor)\n(curl)" ];
  "node4" [ label = "CURL::rustls" ];
  "node5" [ label = "cmcppdap" ];
  "node6" [ label = "cmstd" ];
  "node7" [ label = "cmlibuv" ];
  "node8" [ label = "unconnected" ];
  "node0" -> "node3";
  "node3" -> "node4";
  "node0" -> "node6";
  "node1" -> "node6";
  "node1" -> "node5";
  "node1" -> "node4";
  "node2" -> "node7";
  "node2" -> "node6";
  "node6" -> "node7";
"""
  let version_files = [
    {path: "Utilities/cmcurl/include/curl/curlver.h", content: "  # define LIBCURL_VERSION \"8.17.3\"\n"},
    {path: "Utilities/Scripts/update-cppdap.bash", content: "# update\nreadonly tag=\"v2026.10-rc2\"\n"},
    {path: "Utilities/cmlibuv/include/uv/version.h", content: "#define UV_VERSION_PATCH 14\n#define UV_VERSION_MAJOR 1\n#define UV_VERSION_MINOR 51\n"},
    {path: "Utilities/KWIML/include/kwiml/version.h", content: "#define KWIML_VERSION_STRING \"1.0.2\"\n"},
    {path: "Source/cmFileCommand.cxx", content: "#include <cm3p/kwiml/int.h>\n"},
  ]
  for item in version_files {
    let location = scratch / item.path
    location.parent().mkdir(parents: true)?
    location.write(item.content)?
  }
  let graph_file = scratch / "graph.dot"
  graph_file.write(graph)?
  let archives = [
    "/phase/libCMakeLib.a(cmFileCommand.cxx.o) definition",
    "relative/libcmcurl.a(curl_easy.o) definition",
    "librustls_ffi.a(init.o) dependency",
    "build/libcmstd.a(types.o) ordinary",
  ]
  let link_file = scratch / "link.map"
  link_file.write(archives.join(separator: "\n"))?
  let report = cmake_lib.dependencies_inventory(scratch, graph_file, link_file, "4.4.5", "0.15.4")?
  let expected = """# Bundled dependency inventory

Reachability comes from CMake's target graph. The final column records archive members in the `cmake` link map.

| Target | Version | License | Reachable from | In cmake link map |
| --- | --- | --- | --- | --- |
| `cmcppdap` | v2026.10-rc2 | Apache-2.0 | ctest | no |
| `cmcurl` | 8.17.3 | curl | cmake | yes |
| `cmlibuv` | 1.51.14 | MIT | cmake, cpack, ctest | no |
| `cmstd` | unversioned; bundled in CMake 4.4.5 | BSD-3-Clause | cmake, cpack, ctest | yes |
| `rustls-ffi` | 0.15.4 | Apache-2.0 OR ISC OR MIT | cmake, ctest | yes |
| `KWIML` (headers) | 1.0.2 | BSD-3-Clause | cmake | yes, via CMakeLib |
"""
  assert report == expected, report
  for missing in archives[0..3] {
    var kept: List[Str] = []
    for line in archives {
      if line != missing { kept += [line] }
    }
    link_file.write(kept.join(separator: "\n"))?
    match cmake_lib.dependencies_inventory(scratch, graph_file, link_file, "4.4.5", "0.15.4") {
      Ok(_) => test.fail("inventory accepted missing link member"),
      Err(failure) => assert "cmake link map lacks required CMake, curl, or Rustls archive members" in failure.message, failure.message
    }
  }
  link_file.write(archives.join(separator: "\n"))?
  let unresolved = scratch / "unresolved.dot"
  unresolved.write(graph + "\n  \"node0\" -> \"node99\";\n")?
  match cmake_lib.dependencies_inventory(scratch, unresolved, link_file, "4.4.5", "0.15.4") {
    Ok(_) => test.fail("unresolved graph target accepted"),
    Err(failure) => assert "unresolved target" in failure.message, failure.message
  }
  let cycle = scratch / "cycle.dot"
  cycle.write(graph + "\n  \"node7\" -> \"node6\";\n  \"node3\" -> \"node3\";\n  \"node5\" -> \"node5\";\n  \"node0\" -> \"node5\";\n")?
  let _ = cmake_lib.dependencies_inventory(scratch, cycle, link_file, "4.4.5", "0.15.4")?
  let missing_kwiml = scratch / "missing-kwiml"
  for item in version_files {
    let location = missing_kwiml / item.path
    location.parent().mkdir(parents: true)?
    location.write(item.content)?
  }
  (missing_kwiml / "Source/cmFileCommand.cxx").write("#include <memory>\n")?
  let graph_copy = missing_kwiml / "graph.dot"
  graph_copy.write(graph)?
  let link_copy = missing_kwiml / "link.map"
  link_copy.write(archives.join(separator: "\n"))?
  match cmake_lib.dependencies_inventory(missing_kwiml, graph_copy, link_copy, "4.4.5", "0.15.4") {
    Ok(_) => test.fail("missing KWIML usage accepted"),
    Err(failure) => assert "does not establish KWIML usage" in failure.message, failure.message
  }
  let wrong_version = scratch / "wrong-version"
  for item in version_files {
    let location = wrong_version / item.path
    location.parent().mkdir(parents: true)?
    location.write(item.content)?
  }
  (wrong_version / "Utilities/cmcurl/include/curl/curlver.h").write("# no version")?
  let graph_copy2 = wrong_version / "graph.dot"
  graph_copy2.write(graph)?
  let link_copy2 = wrong_version / "link.map"
  link_copy2.write(archives.join(separator: "\n"))?
  match cmake_lib.dependencies_inventory(wrong_version, graph_copy2, link_copy2, "4.4.5", "0.15.4") {
    Ok(_) => test.fail("missing LIBCURL_VERSION accepted"),
    Err(failure) => assert "cannot identify LIBCURL_VERSION" in failure.message, failure.message
  }
}
