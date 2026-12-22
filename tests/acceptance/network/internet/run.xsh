##! Internet FetchContent qualification using the locked CMake source input.

proc child_environment(work: Path) -> Result[Map[Str], Error] {
  var result: Map[Str] = {}
  let drop = ["ssl_cert_file", "ssl_cert_dir", "https_proxy", "http_proxy", "all_proxy", "no_proxy"]
  for entry in env.entries()? {
    let name = entry.name.decode_lossy()
    if !(name.lower() in drop) {
      result = result.set(name, entry.value.decode_lossy())
    }
  }
  result = result.set("PATH", "/usr/bin:/bin")
  result = result.set("HOME", work.display())
  result = result.set("TMPDIR", work.display())
  Ok(result)
}

proc main() -> Result[Unit, Error] {
  let work = Path("/qualification/internet suite")
  work.mkdir(parents: true)?
  let probe = net.request({
    url: "https://github.com/",
    method: "GET",
    timeout: 15s,
    dns_timeout: 15s,
    connect_timeout: 15s,
    tls_timeout: 15s,
    headers_timeout: 15s,
    body_idle_timeout: 15s,
    max_body_bytes: 1,
    truncate_body: true,
  })
  match probe {
    Ok(_) => {}
    Err(NetError.Tls) => { fail "network preflight TLS failed" }
    Err(NetError.Certificate) => { fail "network preflight TLS failed" }
    Err(NetError.Dns) => {
      print "skipped: no network"
      return Ok(())
    }
    Err(NetError.Connect) => {
      print "skipped: no network"
      return Ok(())
    }
    Err(NetError.ConnectTimeout) => {
      print "skipped: no network"
      return Ok(())
    }
    Err(NetError.Timeout) => {
      print "skipped: no network"
      return Ok(())
    }
    Err(_) => {
      print "skipped: no network"
      return Ok(())
    }
  }
  if args.len() != 2 {
    fail "expected locked URL and SHA-256 arguments"
  }
  let env_map = child_environment(work)?
  let argv = [
    "/qualification/relocated cmake/bin/cmake", "-S", "/suite", "-B", (work / "build").display(),
    f"-DLOCKED_URL={args[0]}", f"-DLOCKED_SHA256={args[1]}",
  ]
  let outcome = try { env (env_map) { cd (work) { run.capture --text --timeout=600s @argv }? }? }
  let result = match outcome {
    Ok(value) => value,
    Err(failure) => { fail f"locked FetchContent failed: {failure.message}" }
  }
  let code = if result.status.exited() { result.status.exit_code()? } else { 127 }
  if code != 0 {
    fail f"locked FetchContent failed ({code}):\n{result.stdout}\n{result.stderr}"
  }
  print "internet FetchContent: locked CMake source downloaded and verified"
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"internet network qualification failed: {failure.message}"
    exit 1
  }
}
