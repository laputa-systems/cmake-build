##! TLS client behavior cases over local certificate fixtures.

proc child_environment(overrides: Map[Str]) -> Result[Map[Bytes], Error] {
  var result: Map[Bytes] = {}
  let drop = ["SSL_CERT_FILE", "SSL_CERT_DIR"]
  for entry in env.entries()? {
    let name = entry.name.decode_lossy()
    if !(name in drop) {
      result = result.set(name, entry.value)
    }
  }
  result = result.set("NO_PROXY", bytes.from_text("*"))
  result = result.set("no_proxy", bytes.from_text("*"))
  for entry in overrides {
    result = result.set(entry.key, bytes.from_text(entry.value))
  }
  Ok(result)
}

proc serve(listener: TcpListener, certificate: Path, key: Path, child: ProcessHandle) -> Result[Unit, Error] {
  let started = time.monotonic()?
  var status: Status? = null
  var handshake_failures = 0
  while status == null {
    let done = process.wait_timeout([child], 10ms)?
    if let completed = done { status = completed.status }
    match listener.accept(timeout: 10ms) {
      Ok(connection) => {
        match connection.tls_accept(cert_chain: certificate, key: key, timeout: 5s) {
          Ok(_) => {
            match connection.recv(max_bytes: 4096, timeout: 2s) {
              Ok(_) => {}
              Err(_) => { handshake_failures += 1 }
            }
            match connection.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")) {
              Ok(_) => {}
              Err(_) => { handshake_failures += 1 }
            }
            let _ = connection.shutdown()
          }
          Err(_) => { handshake_failures += 1 }
        }
        connection.close()
      }
      Err(NetError.Timeout) => {}
      Err(_) => {}
    }
    if (time.monotonic()? - started) / 1000000 > 15000 {
      let _ = child.cancel(signal: "TERM", kill_after: 100ms)
      fail "TLS fixture timed out"
    }
  }
  let _ = handshake_failures
  Ok(())
}

proc main() -> Result[Unit, Error] {
  let fixture_root = Path(env.get_or("TLS_FIXTURE_DIR", "")?)
  fixture_root.mkdir(parents: true)?
  let fixtures = Path("/src/tests/acceptance/network/certificates")
  let certs = fixture_root / "certs"
  certs.mkdir(parents: true)?
  let _ = fs.copy_file(fixtures / "ca.pem", certs / "ca.pem", overwrite: true)?
  let wrong = fixture_root / "wrong-certs"
  wrong.mkdir(parents: true)?
  let _ = fs.copy_file(fixtures / "other.pem", wrong / "ca.pem", overwrite: true)?
  let client = env.get_or("TLS_CLIENT", "")?
  var no_env: Map[Str] = {}
  var certs_env: Map[Str] = {}
  certs_env = certs_env.set("SSL_CERT_DIR", certs.display())
  var wrong_certs_env: Map[Str] = {}
  wrong_certs_env = wrong_certs_env.set("SSL_CERT_DIR", wrong.display())
  var cert_file_env: Map[Str] = {}
  cert_file_env = cert_file_env.set("SSL_CERT_FILE", (fixtures / "ca.pem").display())
  var missing_cert_env: Map[Str] = {}
  missing_cert_env = missing_cert_env.set("SSL_CERT_FILE", (fixture_root / "missing.pem").display())
  let cases = [
    {cert: "server.pem", host: "localhost", ca: "ca.pem", env: no_env, expected: 0},
    {cert: "server.pem", host: "localhost", ca: "other.pem", env: no_env, expected: 60},
    {cert: "server.pem", host: "127.0.0.1", ca: "ca.pem", env: no_env, expected: 60},
    {cert: "expired.pem", host: "localhost", ca: "ca.pem", env: no_env, expected: 60},
    {cert: "server.pem", host: "localhost", ca: "", env: certs_env, expected: 0},
    {cert: "server.pem", host: "localhost", ca: "", env: wrong_certs_env, expected: 60},
    {cert: "server.pem", host: "localhost", ca: "", env: cert_file_env, expected: 0},
    {cert: "server.pem", host: "localhost", ca: "", env: missing_cert_env, expected: 77},
  ]
  for item in cases {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    var overrides: Map[Str] = {}
    for entry in item.env {
      overrides = overrides.set(entry.key, entry.value)
    }
    let env_map = child_environment(overrides)?
    var argv = [client, f"https://{item.host}:{port}/"]
    if item.ca != "" {
      argv += [(fixtures / item.ca).display()]
    }
    let out_file = fixture_root / ".tls.out"
    let err_file = fixture_root / ".tls.err"
    let plan = process.command_argv(argv[0], argv, cwd: fixture_root, env: env_map, env_clear: true,
      stdout: out_file, stderr: err_file, new_session: true)
    let child = spawn plan ?
    serve(listener, fixtures / item.cert, fixtures / "server.key", child)?
    let status = wait child ?
    listener.close()
    let code = if status.exited() { status.exit_code()? } else { 127 }
    if code != item.expected {
      let stdout = out_file.read_text()? ?? ""
      let stderr = err_file.read_text()? ?? ""
      fail f"{item.cert} {item.host}: expected {item.expected}, got {code} {stdout} {stderr}"
    }
    print f"{item.cert} {item.host}: expected result"
  }
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"TLS cases failed: {failure.message}"
    exit 1
  }
}
