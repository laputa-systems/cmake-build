##! CMake archive qualification for command and file APIs.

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

proc run_command(argv: List[Str], cwd: Path, env_map: Map[Str]) -> Result[Unit, Error] {
  let outcome = try { env (env_map) { cd (cwd) { run.capture --text --timeout=120s @argv }? }? }
  let result = match outcome {
    Ok(value) => value,
    Err(failure) => { fail f"{argv[0]}: cannot run: {failure.message}" }
  }
  let code = if result.status.exited() { result.status.exit_code()? } else { 127 }
  if code != 0 {
    let joined = argv.join(separator: " ")
    fail f"{joined}: exit {code}\n{result.stdout}\n{result.stderr}"
  }
  Ok(())
}

proc check_payload(directory: Path) -> Result[Unit, Error] {
  let text = (directory / "payload/message.txt").read_text()?
  if text != "CMake archive parity\n" {
    fail f"archive content differs in {directory}"
  }
  Ok(())
}

proc main() -> Result[Unit, Error] {
  let root = Path("/qualification")
  let cmake = root / "relocated cmake/bin/cmake"
  let work = root / "archive suite"
  work.mkdir(parents: true)?
  let env_map = child_environment(work)?
  let payload = work / "payload"
  payload.mkdir()?
  (payload / "message.txt").write("CMake archive parity\n")?
  let cases = [
    {name: "gzip", flags: "czf", extra: [], format: "gnutar", compression: "GZip"},
    {name: "xz", flags: "cJf", extra: [], format: "gnutar", compression: "XZ"},
    {name: "bzip2", flags: "cjf", extra: [], format: "gnutar", compression: "BZip2"},
    {name: "zstd", flags: "cf", extra: ["--zstd"], format: "gnutar", compression: "Zstd"},
    {name: "zip", flags: "cf", extra: ["--format=zip"], format: "zip", compression: ""},
  ]
  for item in cases {
    let archive_file = work / f"command-{item.name}.archive"
    var command = [cmake.display(), "-E", "tar", item.flags, archive_file.display()]
    command += item.extra
    command += ["payload"]
    run_command(command, work, env_map)?
    let extracted = work / f"command-{item.name}"
    extracted.mkdir()?
    run_command([cmake.display(), "-E", "tar", "xf", archive_file.display()], extracted, env_map)?
    check_payload(extracted)?
    let file_archive = work / f"file-{item.name}.archive"
    let file_extracted = work / f"file-{item.name}"
    let script = work / f"{item.name}.cmake"
    let compression_option = if item.compression == "" { "" } else { f" COMPRESSION {item.compression}" }
    script.write(f"file(ARCHIVE_CREATE OUTPUT \"{file_archive.display()}\" PATHS \"payload\" FORMAT {item.format}{compression_option} WORKING_DIRECTORY \"{work.display()}\")\nfile(ARCHIVE_EXTRACT INPUT \"{file_archive.display()}\" DESTINATION \"{file_extracted.display()}\")\n")?
    run_command([cmake.display(), "-P", script.display()], work, env_map)?
    check_payload(file_extracted)?
  }
  print "archive qualification: command and file create/extract passed for gzip, xz, bzip2, zstd, and zip"
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"archive qualification failed: {failure.message}"
    exit 1
  }
}
