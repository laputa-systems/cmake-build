##! Bootstrap CMake, build the distribution, audit it and derive dependencies.

use audit_lib
use common
use hashing
use inputs_lib
use regex
use rust_lib
use targets_lib
use toolchain_lib

type LibraryInfo = {path: Str?, macros: List[Str], license: Str}
type GraphNode = {name: Str}
type KeyRow = {key: Str, value: Str}

proc require_map(value: Any, message: Str) -> Result[Map[Any], Error] {
  match value {
    fields is Map[Any] => Ok(fields)
    else => { fail message }
  }
}

proc require_str(value: Any, message: Str) -> Result[Str, Error] {
  match value {
    text is Str => Ok(text)
    else => { fail message }
  }
}

proc bootstrap_source(archive_path: Path, destination: Path) -> Result[Path, Error] {
  let extracted = inputs_lib.safe_extract(archive_path, destination)?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail f"{archive_path}: expected one source directory"
  }
  Ok(entries[0].path)
}

## Stage the bootstrap sources, build Samurai and configure Ninja.
export proc bootstrap_build(
  cmake_archive: Path,
  samurai_archive: Path,
  ninja_archive: Path,
  directory: Path,
  tc: Path,
  sysroot: Path,
  target: targets_lib.Target,
  bootstrap_version: Str,
  cmake: Path = Path("/usr/bin/cmake"),
) -> Result[Unit, Error] {
  let flag_list = toolchain_lib.flags(target, sysroot)
  var env_map = common.current_environment()?
  for entry in toolchain_lib.environment(tc, target) {
    env_map = common.environment_set(env_map, entry.key, entry.value)
  }
  env_map = common.environment_set(env_map, "CFLAGS", common.shell_join(flag_list))
  env_map = common.environment_set(env_map, "CXXFLAGS", common.shell_join(toolchain_lib.cxx_flags(target, sysroot)))
  env_map = common.environment_set(env_map, "LDFLAGS", common.shell_join(flag_list))
  let version_output = rust_lib.rust_run([cmake.display(), "--version"], directory, env_map)?
  let version_lines = version_output.split(separator: "\n")
  let first = if version_lines.len() > 0 { version_lines[0] } else { "missing" }
  if first != f"cmake version {bootstrap_version}" {
    fail f"bootstrap CMake version {first} != {bootstrap_version}"
  }
  let count = cpu.count()
  let jobs = if count > 0 { count } else { 1 }
  let samurai = bootstrap_source(samurai_archive, directory / "samurai")?
  var cc_command: List[Str] = [(tc / "bin/clang").display()]
  cc_command += flag_list
  let cc_value = common.shell_join(cc_command)
  let _ = rust_lib.rust_run(["make", f"-j{jobs}", f"CC={cc_value}"], samurai, env_map)?
  let source = bootstrap_source(cmake_archive, directory / "source")?
  let _ = source
  let toolchain_file = directory / "toolchain.cmake"
  var cxx_init = toolchain_lib.cxx_flags(target, sysroot)
  cxx_init += ["-fstack-protector-strong", "-fstack-clash-protection"]
  var c_init = flag_list
  c_init += ["-fstack-protector-strong", "-fstack-clash-protection"]
  let bin = tc / "bin"
  let clang_path = (bin / "clang").display()
  let clangxx_path = (bin / "clang++").display()
  let ar_path = (bin / "llvm-ar").display()
  let ranlib_path = (bin / "llvm-ranlib").display()
  let nm_path = (bin / "llvm-nm").display()
  let strip_path = (bin / "llvm-strip").display()
  let objcopy_path = (bin / "llvm-objcopy").display()
  let readelf_path = (bin / "llvm-readelf").display()
  let linker_path = (bin / "ld.lld").display()
  let sysroot_text = sysroot.display()
  let c_flags_text = common.shell_join(c_init)
  let cxx_flags_text = common.shell_join(cxx_init)
  let text = concatenate_lines([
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
    f"set(CMAKE_C_FLAGS_INIT \"{c_flags_text}\")",
    f"set(CMAKE_CXX_FLAGS_INIT \"{cxx_flags_text}\")",
    "set(CMAKE_EXE_LINKER_FLAGS_INIT \"-static-pie -Wl,-z,relro,-z,now,-z,noexecstack\")",
  ])
  toolchain_file.write(text)?
  let ninja = bootstrap_source(ninja_archive, directory / "ninja-source")?
  let ninja_build = directory / "ninja-build"
  let samu_path = (samurai / "samu").display()
  let _ = rust_lib.rust_run([
    cmake.display(), "-S", ninja.display(), "-B", ninja_build.display(), "-G", "Ninja",
    f"-DCMAKE_MAKE_PROGRAM={samu_path}", f"-DCMAKE_TOOLCHAIN_FILE={toolchain_file.display()}",
    "-DCMAKE_BUILD_TYPE=Release", "-DBUILD_TESTING=OFF",
  ], directory, env_map)?
  let _ = rust_lib.rust_run([samu_path, "-C", ninja_build.display(), f"-j{jobs}"], directory, env_map)?
  Ok(())
}

proc concatenate_lines(lines: List[Str]) -> Str {
  var text = ""
  for line in lines {
    text += line + "\n"
  }
  text
}

## Configure CMake and the native toolchain fixture.
export proc bootstrap_configure(
  bootstrap_directory: Path,
  directory: Path,
  tc: Path,
  target: targets_lib.Target,
  cmake: Path = Path("/usr/bin/cmake"),
) -> Result[Unit, Error] {
  let entries = fs.children(bootstrap_directory / "source")? |> collect()
  let source = entries[0].path
  let ninja = bootstrap_directory / "ninja-build/ninja"
  let toolchain_file = bootstrap_directory / "toolchain.cmake"
  var env_map = common.current_environment()?
  for entry in toolchain_lib.environment(tc, target) {
    env_map = common.environment_set(env_map, entry.key, entry.value)
  }
  let _ = rust_lib.rust_run([
    cmake.display(), "-S", source.display(), "-B", directory.display(), "-G", "Ninja",
    f"-DCMAKE_MAKE_PROGRAM={ninja.display()}", f"-DCMAKE_TOOLCHAIN_FILE={toolchain_file.display()}",
    "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_USE_OPENSSL=OFF", "-DBUILD_CursesDialog=OFF",
    "-DBUILD_QtDialog=OFF", "-DCMAKE_USE_SYSTEM_LIBRARIES=OFF", "-DCMake_ENABLE_DEBUGGER=ON",
  ], directory, env_map)?
  let fixture = common.root()? / "tests/fixtures/native"
  let _ = rust_lib.rust_run([
    cmake.display(), "-S", fixture.display(), "-B", (directory / "native-check").display(),
    f"-DCMAKE_TOOLCHAIN_FILE={toolchain_file.display()}",
  ], directory, env_map)?
  Ok(())
}

## Check the built CMake's capabilities JSON.
export proc check_capabilities(output: Str, expected_version: Str) -> Result[Unit, Error] {
  let decoded = match json.decode(output) {
    Ok(value) => value
    Err(_) => { fail "CMake capabilities are not valid JSON" }
  }
  let fields = match decoded {
    value is Map[Any] => value
    else => { fail "CMake capabilities lack a version" }
  }
  let version = match fields.get("version") ?? null {
    value is Map[Any] => value
    else => { fail "CMake capabilities lack a version" }
  }
  let version_string = match version.get("string") ?? null {
    value is Str => value
    else => ""
  }
  if version_string != expected_version {
    fail f"CMake version does not match {expected_version}"
  }
  let tls_ok = match fields.get("tls") ?? null {
    value is Bool => value
    else => false
  }
  let debugger_ok = match fields.get("debugger") ?? null {
    value is Bool => value
    else => false
  }
  if !tls_ok or !debugger_ok {
    fail "CMake must include TLS and the debugger"
  }
  Ok(())
}

## Build CMake from the locked source with patches and Rustls.
export proc build_cmake(
  bootstrap: Path,
  prepared: Path,
  archive_path: Path,
  inventory: List[inputs_lib.Patch],
  directory: Path,
  target: targets_lib.Target,
  cmake_version: Str,
  rustls_version: Str,
  mode: Str,
  kache: Path,
  compiler_cache: Path,
  cmake: Path = Path("/usr/bin/cmake"),
) -> Result[Unit, Error] {
  let entries = fs.children(bootstrap / "source")? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "bootstrap source has an invalid layout"
  }
  let source = directory / "source"
  let _ = fs.copy_tree(entries[0].path, source, follow_symlinks: false)?
  let tc = prepared / "toolchain"
  var env_map = common.current_environment()?
  env_map = common.environment_remove(env_map, "CFLAGS")
  env_map = common.environment_remove(env_map, "CXXFLAGS")
  env_map = common.environment_remove(env_map, "LDFLAGS")
  for entry in toolchain_lib.environment(tc, target) {
    env_map = common.environment_set(env_map, entry.key, entry.value)
  }
  for item in inventory {
    if item.name.starts_with("rustls-ffi/") {
      continue
    }
    let nonce = hash.sha256(random.bytes(16)?).hex()[0..12]
    let patch_file = directory / f".patch-{nonce}.patch"
    defer patch_file.remove(missing_ok: true)
    patch_file.write(item.content)?
    let _ = rust_lib.rust_run(["patch", "--batch", "--forward", "-p1", "-i", patch_file.display()], source, env_map)?
  }
  let runtime = applet.current_exe()?
  let root = common.root()?
  var launcher_argv: List[Str] = [runtime.display(), (root / "scripts/elf_prelink.xsh").display(), (tc / "bin").display()]
  let launcher = common.shell_join(launcher_argv)
  let evidence = directory / "link-evidence.cmake"
  let evidence_text = r"""function(cmake_build_link_evidence)
  foreach(tool cmake ctest cpack)
    if(NOT TARGET ${tool})
      message(FATAL_ERROR "${tool} target is missing")
    endif()
    target_link_options(${tool} PRIVATE "LINKER:--gc-sections" "LINKER:-Map,${CMAKE_BINARY_DIR}/${tool}.map" "LINKER:--why-extract=${CMAKE_BINARY_DIR}/${tool}.extract")
"""
    + f"    set_property(TARGET ${{tool}} PROPERTY RULE_LAUNCH_LINK \"{launcher}\")\n"
    + r"""  endforeach()
endfunction()
if(CMAKE_SOURCE_DIR STREQUAL PROJECT_SOURCE_DIR)
  cmake_language(DEFER CALL cmake_build_link_evidence)
endif()
"""
  evidence.write(evidence_text)?
  let build_tree = directory / "build"
  let graph = directory / "dependencies.dot"
  let ninja = bootstrap / "ninja-build/ninja"
  let tc_lib = (tc / "lib").display()
  let standard_libraries = f"-L{tc_lib} -lunwind -ldl -lm -lpthread"
  let source_text = source.display()
  let release_flags = common.shell_join(["-O3", "-DNDEBUG", f"-ffile-prefix-map={source_text}=/usr/src/cmake"])
  let rustls_include = parent_n(archive_path, 4) / "source/src"
  var command: List[Str] = [
    cmake.display(), f"--graphviz={graph.display()}", "-S", source_text, "-B", build_tree.display(),
    "-G", "Ninja", f"-DCMAKE_MAKE_PROGRAM={ninja.display()}",
    f"-DCMAKE_TOOLCHAIN_FILE={(bootstrap / "toolchain.cmake").display()}",
    f"-DCMAKE_PROJECT_INCLUDE={evidence.display()}", "-DCMAKE_BUILD_TYPE=Release",
    f"-DCMAKE_C_FLAGS_RELEASE={release_flags}", f"-DCMAKE_CXX_FLAGS_RELEASE={release_flags}",
    "-DBUILD_CursesDialog=OFF", "-DBUILD_QtDialog=OFF", "-DCMAKE_USE_SYSTEM_LIBRARIES=OFF",
    "-DCMake_ENABLE_DEBUGGER=ON", "-DCMAKE_USE_OPENSSL=OFF", "-DCURL_USE_RUSTLS=ON", "-DCURL_USE_LIBPSL=OFF",
    "-DCURL_CA_BUNDLE=none", "-DCURL_CA_PATH=none", f"-DRUSTLS_VERSION={rustls_version}",
    f"-DRUSTLS_INCLUDE_DIR={rustls_include.display()}",
    f"-DRUSTLS_LIBRARY={archive_path.display()}",
    f"-DCMAKE_C_STANDARD_LIBRARIES={standard_libraries}",
    f"-DCMAKE_CXX_STANDARD_LIBRARIES={standard_libraries}",
  ]
  if mode == "development" {
    compiler_cache.mkdir(parents: true)?
    env_map = common.environment_set(env_map, "XDG_CACHE_HOME", compiler_cache.display())
    env_map = common.environment_set(env_map, "XDG_CONFIG_HOME", (compiler_cache / "config").display())
    env_map = common.environment_set(env_map, "KACHE_CC_PATH_NORMALIZE", "0")
    env_map = common.environment_set(env_map, "KACHE_CC_SOURCE_DATE_EPOCH", "passthrough")
    let link_flags = ["-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=libunwind"]
    let all_flags = toolchain_lib.flags(target, prepared / "sysroot")
    var compile_flags: List[Str] = []
    var link_driver: List[Str] = []
    for flag in all_flags {
      if flag in link_flags {
        link_driver += [flag]
      } else {
        compile_flags += [flag]
      }
    }
    let hardening = ["-fstack-protector-strong", "-fstack-clash-protection"]
    var c_flags = compile_flags
    c_flags += hardening
    var cxx_flags = compile_flags
    cxx_flags += ["-stdlib=libc++"]
    cxx_flags += hardening
    var executable_link = link_driver
    executable_link += ["-static-pie", "-Wl,-z,relro,-z,now,-z,noexecstack"]
    command += [
      f"-DCMAKE_C_COMPILER_LAUNCHER={kache.display()}", f"-DCMAKE_CXX_COMPILER_LAUNCHER={kache.display()}",
      f"-DCMAKE_C_FLAGS={common.shell_join(c_flags)}", f"-DCMAKE_CXX_FLAGS={common.shell_join(cxx_flags)}",
      f"-DCMAKE_EXE_LINKER_FLAGS={common.shell_join(executable_link)}",
      f"-DCMAKE_SHARED_LINKER_FLAGS={common.shell_join(link_driver)}",
      f"-DCMAKE_MODULE_LINKER_FLAGS={common.shell_join(link_driver)}",
    ]
  } else if mode != "qualification" {
    fail f"unsupported build mode: {mode}"
  }
  for name in ["INFO", "MAN", "HTML", "SINGLEHTML", "LINKCHECK", "QTHELP", "LATEXPDF", "TEXT", "INCLUDE_IN_ALL"] {
    command += [f"-DSPHINX_{name}=OFF"]
  }
  let _ = rust_lib.rust_run(command, directory, env_map)?
  let count = cpu.count()
  let jobs = if count > 0 { count } else { 1 }
  let _ = rust_lib.rust_run([ninja.display(), "-C", build_tree.display(), f"-j{jobs}"], directory, env_map)?
  let executable = build_tree / "bin/cmake"
  let version_output = rust_lib.rust_run([executable.display(), "--version"], directory, env_map)?
  let version_first = version_output.split(separator: "\n")[0]
  if version_first != f"cmake version {cmake_version}" {
    fail f"built CMake does not report version {cmake_version}"
  }
  let capabilities = rust_lib.rust_run([executable.display(), "-E", "capabilities"], directory, env_map)?
  check_capabilities(capabilities, cmake_version)?
  for name in ["cmake", "ctest", "cpack"] {
    audit_lib.audit_elf(build_tree / "bin" / name, target, tc / "bin")?
    let extract = build_tree / f"{name}.extract"
    if !common.is_file(extract) or !extract.read_text()?.starts_with("reference\textracted\tsymbol\n") {
      fail f"linker did not produce archive extraction evidence for {name}"
    }
  }
  let link_map = build_tree / "cmake.map"
  let inventory_text = dependencies_inventory(source, graph, link_map, cmake_version, rustls_version)?
  (directory / "dependencies.md").write(inventory_text)?
  Ok(())
}

proc parent_n(location: Path, count: Int) -> Path {
  var current = location
  for _ in range(count) {
    current = current.parent()
  }
  current
}

proc libraries() -> Map[LibraryInfo] {
  var result: Map[LibraryInfo] = {}
  result = result.set("cmbzip2", LibraryInfo(path: "Utilities/cmbzip2/bzlib_private.h", macros: ["BZ_VERSION"], license: "bzip2-1.0.6"))
  result = result.set("cmcppdap", LibraryInfo(path: "Utilities/Scripts/update-cppdap.bash", macros: ["@tag"], license: "Apache-2.0"))
  result = result.set("cmcurl", LibraryInfo(path: "Utilities/cmcurl/include/curl/curlver.h", macros: ["LIBCURL_VERSION"], license: "curl"))
  result = result.set("cmexpat", LibraryInfo(path: "Utilities/cmexpat/lib/expat.h", macros: ["XML_MAJOR_VERSION", "XML_MINOR_VERSION", "XML_MICRO_VERSION"], license: "MIT"))
  result = result.set("cmjsoncpp", LibraryInfo(path: "Utilities/cmjsoncpp/include/json/version.h", macros: ["JSONCPP_VERSION_STRING"], license: "MIT OR public domain"))
  result = result.set("cmlibarchive", LibraryInfo(path: "Utilities/cmlibarchive/libarchive/archive.h", macros: ["ARCHIVE_VERSION_ONLY_STRING"], license: "BSD-2-Clause, BSD-3-Clause, public domain and exceptions; see Utilities/cmlibarchive/COPYING"))
  result = result.set("cmliblzma", LibraryInfo(path: "Utilities/cmliblzma/liblzma/api/lzma/version.h", macros: ["LZMA_VERSION_MAJOR", "LZMA_VERSION_MINOR", "LZMA_VERSION_PATCH"], license: "0BSD"))
  result = result.set("cmlibrhash", LibraryInfo(path: "Utilities/Scripts/update-librhash.bash", macros: ["@tag"], license: "0BSD"))
  result = result.set("cmlibuv", LibraryInfo(path: "Utilities/cmlibuv/include/uv/version.h", macros: ["UV_VERSION_MAJOR", "UV_VERSION_MINOR", "UV_VERSION_PATCH"], license: "MIT"))
  result = result.set("cmllpkgc", LibraryInfo(path: "Utilities/Scripts/update-llpkgc.bash", macros: ["@tag"], license: "BSD-3-Clause"))
  result = result.set("cmnghttp2", LibraryInfo(path: "Utilities/cmnghttp2/lib/includes/nghttp2/nghttp2ver.h", macros: ["NGHTTP2_VERSION"], license: "MIT"))
  result = result.set("cmstd", LibraryInfo(path: null, macros: [], license: "BSD-3-Clause"))
  result = result.set("cmsys", LibraryInfo(path: null, macros: [], license: "BSD-3-Clause; see Source/kwsys/Copyright.txt"))
  result = result.set("cmzlib", LibraryInfo(path: "Utilities/cmzlib/zlib.h", macros: ["ZLIB_VERSION"], license: "Zlib"))
  result = result.set("cmzstd", LibraryInfo(path: "Utilities/cmzstd/lib/zstd.h", macros: ["ZSTD_VERSION_MAJOR", "ZSTD_VERSION_MINOR", "ZSTD_VERSION_RELEASE"], license: "BSD-3-Clause"))
  result
}

proc match_captures(pattern: Regex, text: Str) -> List[Str] {
  pattern.captures(text)
}

proc pattern_captures_first(pattern: Regex, text: Str) -> List[Str] {
  let found = pattern.find(text)
  if found.len() == 0 {
    return []
  }
  pattern.captures(found[0].text)
}

proc graph_reachability(graph: Str) -> Result[Map[List[Str]], Error] {
  let node_pattern = regex.compile("^\\s*\"(node[0-9]+)\"\\s*\\[\\s*label\\s*=\\s*\"([^\"\\n]+)\"")?
  let edge_pattern = regex.compile("^\\s*\"(node[0-9]+)\"\\s*->\\s*\"(node[0-9]+)\"")?
  var names: Map[Str] = {}
  var edges: Map[List[Str]] = {}
  for line in graph.split(separator: "\n") {
    let node_captures = pattern_captures_first(node_pattern, line)
    if node_captures.len() >= 3 {
      let label = node_captures[2]
      let short = label.split(separator: "\\n", maxsplit: 1)[0]
      names = names.set(node_captures[1], short)
      continue
    }
    let edge_captures = pattern_captures_first(edge_pattern, line)
    if edge_captures.len() >= 3 {
      let source = edge_captures[1]
      let destination = edge_captures[2]
      if !(source in names) or !(destination in names) {
        fail "dependency graph contains an unresolved target"
      }
      var destinations: List[Str] = match edges.get(source) {
        Ok(value) => value
        Err(_) => []
      }
      if !(destination in destinations) {
        destinations += [destination]
      }
      edges = edges.set(source, destinations)
    }
  }
  var roots: Map[Str] = {}
  for target_name in ["cmake", "ctest", "cpack"] {
    var matches: List[Str] = []
    for entry in names {
      if entry.value == target_name {
        matches += [entry.key]
      }
    }
    if matches.len() != 1 {
      fail f"dependency graph requires exactly one {target_name} target"
    }
    roots = roots.set(target_name, matches[0])
  }
  var reachable: Map[List[Str]] = {}
  for entry in roots {
    let root_name = entry.key
    var pending: List[Str] = [entry.value]
    var visited: Set[Str] = set.empty()
    while pending.len() > 0 {
      let node = pending[pending.len() - 1]
      pending = pending[0..pending.len() - 1]
      if node in visited {
        continue
      }
      visited = visited.add(node)
      let label = names.get(node) ?? ""
      var labels: List[Str] = match reachable.get(label) {
        Ok(value) => value
        Err(_) => []
      }
      if !(root_name in labels) {
        labels += [root_name]
      }
      reachable = reachable.set(label, labels)
      match edges.get(node) {
        Ok(next) => { pending += next }
        Err(_) => {}
      }
    }
  }
  Ok(reachable)
}

proc dependency_version(source: Path, path: Str?, macros: List[Str], cmake_version: Str) -> Result[Str, Error] {
  if path == null {
    return Ok(f"unversioned; bundled in CMake {cmake_version}")
  }
  let relative = path ?? ""
  let text = match (source / relative).read_text() {
    Ok(value) => value
    Err(failure) => { fail f"{source / relative}: {failure.message}" }
  }
  if macros.len() == 1 and macros[0] == "@tag" {
    let pattern = regex.compile("^readonly tag=\"([^\"]+)\"")?
    var found: List[Str] = []
    for line in text.split(separator: "\n") {
      let captures = pattern_captures_first(pattern, line)
      if captures.len() >= 2 {
        found += [captures[1]]
      }
    }
    if found.len() != 1 {
      fail f"cannot identify source revision in {relative}"
    }
    return Ok(found[0])
  }
  var parts: List[Str] = []
  for macro in macros {
    let pattern = regex.compile(f"^\\s*#\\s*define\\s+{macro}\\s+\"?([0-9]+(?:\\.[0-9]+)*)")?
    var found: List[Str] = []
    for line in text.split(separator: "\n") {
      let captures = pattern_captures_first(pattern, line)
      if captures.len() >= 2 {
        found += [captures[1]]
      }
    }
    if found.len() != 1 {
      fail f"cannot identify {macro} in {relative}"
    }
    parts += [found[0]]
  }
  Ok(parts.join(separator: "."))
}

## Derive the bundled dependency inventory from graph, source and link map.
export proc dependencies_inventory(
  source: Path,
  graph: Path,
  link_map: Path,
  cmake_version: Str,
  rustls_version: Str,
) -> Result[Str, Error] {
  let graph_text = match graph.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"{graph}: {failure.message}" }
  }
  let reachable = graph_reachability(graph_text)?
  let known = libraries()
  var unknown: List[Str] = []
  for entry in reachable {
    let name = entry.key
    if name.starts_with("cm") and name != "cmake" and !(name in known) {
      unknown += [name]
    }
  }
  if unknown.len() > 0 {
    let sorted_unknown = unknown |> sort |> collect()
    let listed_unknown = sorted_unknown.join(separator: ", ")
    fail f"unclassified bundled targets: {listed_unknown}"
  }
  let map_text = match link_map.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"{link_map}: {failure.message}" }
  }
  let archive_pattern = regex.compile(r"([^\s()]+\.a)\([^()]+\)")?
  var archives: Set[Str] = set.empty()
  for found in archive_pattern.find(map_text) {
    let captures = archive_pattern.captures(found.text)
    if captures.len() >= 2 {
      let parts = captures[1].split(separator: "/")
      archives = archives.add(parts[parts.len() - 1])
    }
  }
  if !("libCMakeLib.a" in archives) or !("libcmcurl.a" in archives) or !("librustls_ffi.a" in archives) {
    fail "cmake link map lacks required CMake, curl, or Rustls archive members"
  }
  let rustls_roots = match reachable.get("CURL::rustls") {
    Ok(value) => value
    Err(_) => []
  }
  if !("cmake" in rustls_roots) {
    fail "Rustls is not reachable from cmake in the dependency graph"
  }
  let names = known.keys() |> sort |> collect()
  var rows: List[Str] = []
  for name in names {
    if !(name in reachable) {
      continue
    }
    let info = known.get(name)?
    let version_text = dependency_version(source, info.path, info.macros, cmake_version)?
    let roots = match reachable.get(name) {
      Ok(value) => value
      Err(_) => []
    }
    let root_text = roots |> sort |> collect()
    let root_text_joined = root_text.join(separator: ", ")
    let extracted = if f"lib{name}.a" in archives { "yes" } else { "no" }
    rows += [f"| `{name}` | {version_text} | {info.license} | {root_text_joined} | {extracted} |"]
  }
  let rustls_root_text = rustls_roots |> sort |> collect()
  let rustls_roots_joined = rustls_root_text.join(separator: ", ")
  rows += [f"| `rustls-ffi` | {rustls_version} | Apache-2.0 OR ISC OR MIT | {rustls_roots_joined} | yes |"]
  let cmake_file = source / "Source/cmFileCommand.cxx"
  let cmake_command_text = match cmake_file.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"{cmake_file}: {failure.message}" }
  }
  if !("libCMakeLib.a(cmFileCommand.cxx.o)" in map_text) or !("<cm3p/kwiml/int.h>" in cmake_command_text) {
    fail "cmake link evidence does not establish KWIML usage"
  }
  let kwiml_version = dependency_version(source, "Utilities/KWIML/include/kwiml/version.h", ["KWIML_VERSION_STRING"], cmake_version)?
  rows += [f"| `KWIML` (headers) | {kwiml_version} | BSD-3-Clause | cmake | yes, via CMakeLib |"]
  if rows.len() == 0 {
    fail "dependency inventory is empty"
  }
  var lines: List[Str] = [
    "# Bundled dependency inventory", "",
    "Reachability comes from CMake's target graph. The final column records archive members in the `cmake` link map.", "",
    "| Target | Version | License | Reachable from | In cmake link map |",
    "| --- | --- | --- | --- | --- |",
  ]
  lines += rows
  lines += [""]
  Ok(lines.join(separator: "\n"))
}

## Verify every vendored Cargo dependency has tracked license texts.
export proc verify_license_closure(rustls: Str, std: Str, root_path: Path) -> Result[Unit, Error] {
  let pattern = regex.compile(r"^([A-Za-z0-9_-]+) v([A-Za-z0-9.+_-]+)(?:\s|$)")?
  for group in [{name: "rustls", tree: rustls}, {name: "rust-std", tree: std}] {
    var names: Set[Str] = set.empty()
    for line in group.tree.lines() {
      let captures = pattern_captures_first(pattern, line)
      if captures.len() < 3 {
        fail f"invalid {group.name} dependency entry: {line}"
      }
      names = names.add(f"{captures[1]}-{captures[2]}")
    }
    if names.len() == 0 {
      fail f"{group.name} dependency closure is empty"
    }
    let base = match (root_path / group.name).resolve() {
      Ok(value) => value
      Err(failure) => { fail failure.message }
    }
    let base_text = base.display()
    for name in names.to_list() |> sort |> collect() {
      let directory = base / name
      let resolved = match directory.resolve() {
        Ok(value) => value
        Err(_) => { fail f"{group.name} dependency lacks license texts: {name}" }
      }
      let inside = resolved.display().starts_with(base_text + "/")
      let entries = match fs.children(directory) {
        Ok(children) => children |> collect()
        Err(_) => []
      }
      if !common.is_dir(directory) or !inside or entries.len() == 0 {
        fail f"{group.name} dependency lacks license texts: {name}"
      }
    }
  }
  Ok(())
}

## Build the unmodified CMake reference for upstream comparison.
export proc reference_build(
  bootstrap: Path,
  prepared: Path,
  directory: Path,
  target: targets_lib.Target,
  version: Str,
  cmake: Path = Path("/usr/bin/cmake"),
) -> Result[Unit, Error] {
  let entries = fs.children(bootstrap / "source")? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "reference source has an invalid layout"
  }
  let source = directory / "source"
  let _ = fs.copy_tree(entries[0].path, source, follow_symlinks: false)?
  let tc = prepared / "toolchain"
  let ninja = bootstrap / "ninja-build/ninja"
  var env_map = common.current_environment()?
  env_map = common.environment_remove(env_map, "CFLAGS")
  env_map = common.environment_remove(env_map, "CXXFLAGS")
  env_map = common.environment_remove(env_map, "LDFLAGS")
  for entry in toolchain_lib.environment(tc, target) {
    env_map = common.environment_set(env_map, entry.key, entry.value)
  }
  let build_tree = directory / "build"
  let bootstrap_toolchain = (bootstrap / "toolchain.cmake").display()
  let _ = rust_lib.rust_run([
    cmake.display(), "-S", source.display(), "-B", build_tree.display(), "-G", "Ninja",
    f"-DCMAKE_MAKE_PROGRAM={ninja.display()}", f"-DCMAKE_TOOLCHAIN_FILE={bootstrap_toolchain}",
    "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_USE_OPENSSL=OFF", "-DBUILD_CursesDialog=OFF",
    "-DBUILD_QtDialog=OFF", "-DCMAKE_USE_SYSTEM_LIBRARIES=OFF", "-DCMake_ENABLE_DEBUGGER=ON",
  ], directory, env_map)?
  let count = cpu.count()
  let jobs = if count > 0 { count } else { 1 }
  let _ = rust_lib.rust_run([ninja.display(), "-C", build_tree.display(), f"-j{jobs}"], directory, env_map)?
  let output = rust_lib.rust_run([(build_tree / "bin/cmake").display(), "--version"], directory, env_map)?
  let first = output.split(separator: "\n")[0]
  if first != f"cmake version {version}" {
    fail f"unmodified reference does not report CMake {version}"
  }
  Ok(())
}
