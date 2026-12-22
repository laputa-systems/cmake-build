##! CMake graph qualification: file API, incremental builds, presets, system info.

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

proc run_command(argv: List[Str], cwd: Path, env_map: Map[Str], timeout_sec: Int = 300) -> Result[Str, Error] {
  let limit = time.seconds(timeout_sec)
  let outcome = try { env (env_map) { cd (cwd) { run.capture --text --timeout=limit @argv }? }? }
  let result = match outcome {
    Ok(value) => value,
    Err(failure) => { fail f"{argv[0]}: cannot run: {failure.message}" }
  }
  let code = if result.status.exited() { result.status.exit_code()? } else { 127 }
  if code != 0 {
    let joined = argv.join(separator: " ")
    fail f"{joined}: exit {code}\n{result.stdout}\n{result.stderr}"
  }
  Ok(result.stdout)
}

proc extract_payload(stream_result: Result[Any, Error]) -> Result[Unit, Error] {
  let _ = stream_result
  Ok(())
}

proc main() -> Result[Unit, Error] {
  let root = Path("/qualification")
  let cmake = root / "relocated cmake/bin/cmake"
  let work = root / "graph suite"
  let source = work / "source"
  work.mkdir(parents: true)?
  let _ = fs.copy_tree(Path("/suite"), source, parents: true, follow_symlinks: false)?
  let env_map = child_environment(work)?
  for pair in [{generator: "Ninja", label: "ninja"}, {generator: "Unix Makefiles", label: "make"}] {
    let build = work / f"{pair.label} build"
    let install = work / f"{pair.label} install"
    let query = build / ".cmake/api/v1/query"
    query.mkdir(parents: true)?
    (query / "codemodel-v2").write("")?
    (query / "cache-v2").write("")?
    var arguments = [cmake.display(), "-S", source.display(), "-B", build.display(), "-G", pair.generator,
      "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake", f"-DCMAKE_INSTALL_PREFIX={install.display()}"]
    if pair.generator == "Ninja" { arguments += ["-DCMAKE_MAKE_PROGRAM=/tools/ninja"] }
    let _ = run_command(arguments, work, env_map)?
    let reply = build / ".cmake/api/v1/reply"
    var index_file: Path? = null
    for child in fs.children(reply)? {
      if child.name.starts_with("index-") and child.name.ends_with(".json") { index_file = child.path }
    }
    let index_path = if let value = index_file { value } else { fail "file API wrote no index" }
    let index_data = json.decode(index_path.read_text()?)?.require(Map[Any])?
    let replies = index_data.get("reply")?.require(Map[Any])?
    var api: Map[Any] = {}
    for entry in replies {
      let item = entry.value.require(Map[Any])?
      let json_file = item.get("jsonFile")?.require(Str)?
      let data = json.decode((reply / json_file).read_text()?)?.require(Map[Any])?
      if data.get("kind")?.require(Str)? == "codemodel" {
        let raw_configs = data.get("configurations")?.require(List[Any])?
        var configurations: List[Any] = []
        for raw in raw_configs {
          var configuration = raw.require(Map[Any])?
          let raw_targets = configuration.get("targets")?.require(List[Any])?
          var target_replies: List[Any] = []
          for target_raw in raw_targets {
            let target = target_raw.require(Map[Any])?
            let target_file = target.get("jsonFile")?.require(Str)?
            target_replies += [json.decode((reply / target_file).read_text()?)?]
          }
          configuration = configuration.set("targetReplies", target_replies)
          configurations += [configuration]
        }
        api = api.set(entry.key, data.set("configurations", configurations))
      } else {
        api = api.set(entry.key, data)
      }
    }
    (work / f"{pair.label}-file-api.json").write(json.encode(api, pretty: true)? + "\n")?
    let _ = run_command([cmake.display(), "--build", build.display(), "--parallel", "2"], work, env_map)?
    let _ = run_command([(build / "graph").display()], work, env_map, 30)?
    let object_file = build / "CMakeFiles/base.dir/base.c.o"
    for changed in [source / "base.c", source / "include/graph.h"] {
      let before = fs.stat(object_file, follow_symlinks: true)?.mtime_ns
      changed.touch()?
      time.sleep(20ms)?
      let _ = run_command([cmake.display(), "--build", build.display(), "--parallel", "2"], work, env_map)?
      let after = fs.stat(object_file, follow_symlinks: true)?.mtime_ns
      if after <= before {
        fail f"{pair.generator}: changing {changed.name()} did not rebuild base.c"
      }
    }
    (source / "CMakeLists.txt").touch()?
    time.sleep(20ms)?
    let output = run_command([cmake.display(), "--build", build.display(), "--parallel", "2"], work, env_map)?
    if !("Configuring done" in output) {
      fail f"{pair.generator}: changing CMakeLists.txt did not reconfigure"
    }
    let _ = run_command([cmake.display(), "--install", build.display()], work, env_map)?
    let downstream = work / f"{pair.label} downstream"
    var downstream_args = [cmake.display(), "-S", (source / "downstream").display(), "-B", downstream.display(), "-G", pair.generator,
      "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_TOOLCHAIN_FILE=/tools/toolchain.cmake", f"-DCMAKE_PREFIX_PATH={install.display()}"]
    if pair.generator == "Ninja" { downstream_args += ["-DCMAKE_MAKE_PROGRAM=/tools/ninja"] }
    let _ = run_command(downstream_args, work, env_map)?
    let _ = run_command([cmake.display(), "--build", downstream.display(), "--parallel", "2"], work, env_map)?
    let _ = run_command([(downstream / "downstream").display()], work, env_map, 30)?
  }
  let presets = r"""{
  "version": 6,
  "configurePresets": [
    {
      "name": "ninja-check",
      "generator": "Ninja",
      "binaryDir": "${sourceDir}/preset-build",
      "cacheVariables": {"CMAKE_BUILD_TYPE": "Release", "CMAKE_MAKE_PROGRAM": "/tools/ninja", "CMAKE_TOOLCHAIN_FILE": "/tools/toolchain.cmake"}
    }
  ],
  "buildPresets": [{"name": "build-check", "configurePreset": "ninja-check"}]
}
"""
  (source / "CMakePresets.json").write(presets)?
  let listed = run_command([cmake.display(), "--list-presets", "-S", source.display()], work, env_map)?
  if !("ninja-check" in listed) { fail "configure preset was not listed" }
  let _ = run_command([cmake.display(), "--preset", "ninja-check", "-S", source.display()], work, env_map)?
  let _ = run_command([cmake.display(), "--build", "--preset", "build-check", "--parallel", "2"], source, env_map)?
  let _ = run_command([(source / "preset-build/graph").display()], work, env_map, 30)?
  let host = system.uname()?
  let machine = host.machine
  let prepared = f"/src/.work/build/{machine}-unknown-linux-musl/phases/prepare"
  let compiler_flags = f"--target={machine}-unknown-linux-musl --sysroot={prepared}/sysroot"
  var system_env = env_map
  system_env = system_env.set("CC", f"{prepared}/toolchain/bin/clang {compiler_flags}")
  system_env = system_env.set("CXX", f"{prepared}/toolchain/bin/clang++ {compiler_flags} -stdlib=libc++")
  let system_info = work / "system-information.txt"
  let _ = run_command([cmake.display(), "--system-information", system_info.display(), "-G", "Unix Makefiles"], work, system_env)?
  let keys = ["CMAKE_SYSTEM_NAME ", "CMAKE_SYSTEM_PROCESSOR ", "CMAKE_HOST_SYSTEM_NAME ", "CMAKE_HOST_SYSTEM_PROCESSOR ", "CMAKE_C_COMPILER_ID ", "CMAKE_CXX_COMPILER_ID "]
  var subset: List[Str] = []
  for line in system_info.read_text()?.lines() {
    for key in keys {
      if line.starts_with(key) { subset += [line] }
    }
  }
  let sorted = subset |> sort |> collect()
  for key in keys {
    var present = false
    for line in sorted { if line.starts_with(key) { present = true } }
    if !present { fail "system information lacks an expected field" }
  }
  (work / "system-information-subset.txt").write(sorted.join(separator: "\n") + "\n")?
  print "graph qualification: transitive and imported targets, generation, compiler checks, incremental builds, and installed exports passed"
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"graph qualification failed: {failure.message}"
    exit 1
  }
}
