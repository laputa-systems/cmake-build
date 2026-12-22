##! Local HTTPS qualification with controlled certificate and proxy fixtures.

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

proc read_request(connection: TcpConnection) -> Result[Str, Error] {
  var request = ""
  var tries = 0
  while !("\r\n\r\n" in request) and tries < 100 {
    match connection.recv(max_bytes: 4096, timeout: 5s) {
      Ok(data) => {
        if data.len() == 0 { break }
        request += data.decode_lossy()
      }
      Err(failure) => { fail f"cannot read request: {failure.message}" }
    }
    tries += 1
  }
  if tries >= 100 { fail "request too large" }
  request
}

proc handle_http(connection: TcpConnection, certificate: Path, key: Path, body: Bytes) -> Result[Unit, Error] {
  defer connection.close()
  match connection.tls_accept(cert_chain: certificate, key: key, timeout: 10s) {
    Ok(_) => {}
    Err(failure) => { fail f"TLS accept failed: {failure.message}" }
  }
  let request = read_request(connection)?
  let first_line = request.lines()[0]
  let pieces = first_line.split(separator: " ")
  let path = if pieces.len() >= 2 { pieces[1] } else { "/" }
  var response = ""
  if path == "/redirect" {
    response = "HTTP/1.1 302 Found\r\nLocation: /payload\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
  } else {
    response = f"HTTP/1.1 200 OK\r\nContent-Length: {body.len()}\r\nConnection: close\r\n\r\n"
  }
  match connection.send(bytes.from_text(response)) {
    Ok(_) => {}
    Err(failure) => { fail f"cannot send response headers: {failure.message}" }
  }
  if path != "/redirect" {
    match connection.send(body) {
      Ok(_) => {}
      Err(failure) => { fail f"cannot send response body: {failure.message}" }
    }
  }
  let _ = connection.shutdown()
  Ok(())
}

proc relay(client: TcpConnection, upstream: TcpConnection) -> Result[Unit, Error] {
  var idle = 0
  loop {
    var progressed = false
    match client.recv(max_bytes: 65536, timeout: 20ms) {
      Ok(data) => {
        if data.len() == 0 { break }
        match upstream.send(data) {
          Ok(_) => { progressed = true }
          Err(_) => break
        }
      }
      Err(NetError.Timeout) => {}
      Err(_) => break
    }
    match upstream.recv(max_bytes: 65536, timeout: 20ms) {
      Ok(data) => {
        if data.len() == 0 { break }
        match client.send(data) {
          Ok(_) => { progressed = true }
          Err(_) => break
        }
      }
      Err(NetError.Timeout) => {}
      Err(_) => break
    }
    if progressed {
      idle = 0
    } else {
      idle += 1
      if idle > 500 { break }
    }
  }
  Ok(())
}

proc handle_proxy(connection: TcpConnection, server_port: Int) -> Result[Unit, Error] {
  defer connection.close()
  let request = read_request(connection)?
  let line = request.lines()[0]
  let expected = f"CONNECT localhost:{server_port} HTTP/1.1"
  if line != expected {
    fail f"unexpected proxy request: {line}"
  }
  let upstream = net.connect("127.0.0.1", server_port, timeout: 10s)?
  defer upstream.close()
  match connection.send(bytes.from_text("HTTP/1.1 200 Connection established\r\n\r\n")) {
    Ok(_) => {}
    Err(failure) => { fail f"cannot acknowledge proxy request: {failure.message}" }
  }
  relay(connection, upstream)?
  Ok(())
}

type DownloadResult = {proxy_connections: Int}

proc download(
  name: Str,
  host: Str,
  path: Str,
  ca: Str,
  variables: Map[Str],
  environment: Map[Str],
  expected_hash: Str,
  success: Bool,
  tls_listener: TcpListener,
  proxy_listener: TcpListener?,
  server_port: Int,
  certificate: Path,
  key: Path,
  fixtures: Path,
  work: Path,
  base_env: Map[Str],
) -> Result[DownloadResult, Error] {
  let destination = work / f"{name}.out"
  let script = work / f"{name}.cmake"
  let hash_option = if expected_hash == "" { "" } else { f" EXPECTED_HASH SHA256={expected_hash}" }
  script.write(f"file(DOWNLOAD \"https://{host}:{server_port}{path}\" \"{destination.display()}\" STATUS status{hash_option})\nlist(GET status 0 code)\nmessage(\"DOWNLOAD_STATUS=${{code}}\")\n")?
  var values = variables
  if ca != "" {
    values = values.set("CMAKE_TLS_CAINFO", (fixtures / ca).display())
  }
  var argv = ["/qualification/relocated cmake/bin/cmake"]
  for entry in values {
    argv += [f"-D{entry.key}={entry.value}"]
  }
  argv += ["-P", script.display()]
  var env_map = base_env
  for entry in environment {
    env_map = env_map.set(entry.key, entry.value)
  }
  var bytes_env: Map[Bytes] = {}
  for entry in env_map {
    bytes_env = bytes_env.set(entry.key, bytes.from_text(entry.value))
  }
  let out_file = work / f".{name}.stdout"
  let err_file = work / f".{name}.stderr"
  let plan = process.command_argv(argv[0], argv, cwd: work, env: bytes_env, env_clear: true,
    stdout: out_file, stderr: err_file, new_session: true)
  let child = spawn plan ?
  defer { let _ = child.cancel(signal: "KILL", kill_after: 0ms) }
  let body = bytes.from_text("local TLS payload\n")
  let started = time.monotonic()?
  var status: Status? = null
  let proxy_mode = proxy_listener != null
  var proxy_connections = 0
  while status == null {
    let done = process.wait_timeout([child], 10ms)?
    if let completed = done {
      status = completed.status
    }
    match tls_listener.accept(timeout: 10ms) {
      Ok(connection) => { handle_http(connection, certificate, key, body)? }
      Err(NetError.Timeout) => {}
      Err(failure) => { fail f"TLS listener failed: {failure.message}" }
    }
    if let proxy = proxy_listener {
      match proxy.accept(timeout: 10ms) {
        Ok(connection) => {
          handle_proxy(connection, server_port)?
          proxy_connections += 1
        }
        Err(NetError.Timeout) => {}
        Err(failure) => { fail f"proxy listener failed: {failure.message}" }
      }
    }
    let elapsed = (time.monotonic()? - started) / 1000000
    if elapsed > 45000 {
      let _ = child.cancel(signal: "TERM", kill_after: 100ms)
      fail f"{name}: download timed out"
    }
  }
  let final_status = if let value = status { value } else { fail f"{name}: child produced no status" }
  let code = if final_status.exited() { final_status.exit_code()? } else if final_status.signaled() { 128 + final_status.signal_number()? } else { 127 }
  let stderr = err_file.read_text()?
  out_file.remove(missing_ok: true)?
  err_file.remove(missing_ok: true)?
  let destination_matches = (destination.is_file() ?? false) and destination.read_bytes()? == body
  let passed = code == 0 and "DOWNLOAD_STATUS=0" in stderr and destination_matches
  var correct = passed
  if !success {
    if expected_hash != "" {
      correct = code != 0 and "file DOWNLOAD HASH mismatch" in stderr
    } else {
      correct = code == 0 and "DOWNLOAD_STATUS=60" in stderr
    }
  }
  if !correct {
    fail f"{name}: exit {code}\n{stderr}"
  }
  let label = if success { "success" } else { "expected failure" }
  print f"{name}: {label}"
  let _ = proxy_mode
  Ok(DownloadResult(proxy_connections:))
}

proc main() -> Result[Unit, Error] {
  let root = Path("/qualification")
  let work = root / "network suite"
  work.mkdir(parents: true)?
  let fixtures = Path("/suite/certificates")
  let base_env = child_environment(work)?
  let certs = work / "certs"
  certs.mkdir()?
  let _ = fs.copy_file(fixtures / "ca.pem", certs / "ca.pem", overwrite: true)?
  let certificate = fixtures / "server.pem"
  let key = fixtures / "server.key"
  let tls_listener = net.listen("127.0.0.1", 0)?
  defer tls_listener.close()
  let server_port = tls_listener.port
  let proxy_listener = net.listen("127.0.0.1", 0)?
  defer proxy_listener.close()
  let proxy_port = proxy_listener.port
  let digest = hash.sha256(bytes.from_text("local TLS payload\n")).hex()
  let body = bytes.from_text("local TLS payload\n")
  let _ = body
  let empty_vars: Map[Str] = {}
  let empty_env: Map[Str] = {}
  let calls = [
    {name: "cainfo", host: "localhost", path: "/payload", ca: "ca.pem", vars: empty_vars, env: empty_env, hash: digest, success: true},
    {name: "redirect", host: "localhost", path: "/redirect", ca: "ca.pem", vars: empty_vars, env: empty_env, hash: digest, success: true},
    {name: "hash-mismatch", host: "localhost", path: "/payload", ca: "ca.pem", vars: empty_vars, env: empty_env, hash: "0000000000000000000000000000000000000000000000000000000000000000", success: false},
    {name: "untrusted", host: "localhost", path: "/payload", ca: "other.pem", vars: empty_vars, env: empty_env, hash: "", success: false},
    {name: "hostname", host: "127.0.0.1", path: "/payload", ca: "ca.pem", vars: empty_vars, env: empty_env, hash: "", success: false},
  ]
  for item in calls {
    let _ = download(item.name, item.host, item.path, item.ca, item.vars, item.env, item.hash, item.success,
      tls_listener, null, server_port, certificate, key, fixtures, work, base_env)?
  }
  var cert_file_env: Map[Str] = {}
  cert_file_env = cert_file_env.set("SSL_CERT_FILE", (fixtures / "ca.pem").display())
  let _ = download("ssl-cert-file", "localhost", "/payload", "", empty_vars, cert_file_env, "", true,
    tls_listener, null, server_port, certificate, key, fixtures, work, base_env)?
  var cert_dir_env: Map[Str] = {}
  cert_dir_env = cert_dir_env.set("SSL_CERT_DIR", certs.display())
  let _ = download("ssl-cert-dir", "localhost", "/payload", "", empty_vars, cert_dir_env, "", true,
    tls_listener, null, server_port, certificate, key, fixtures, work, base_env)?
  let _ = download("default-verification", "localhost", "/payload", "", empty_vars, empty_env, "", false,
    tls_listener, null, server_port, certificate, key, fixtures, work, base_env)?
  var verify_off: Map[Str] = {}
  verify_off = verify_off.set("CMAKE_TLS_VERIFY", "OFF")
  let _ = download("verify-off", "localhost", "/payload", "", verify_off, empty_env, "", true,
    tls_listener, null, server_port, certificate, key, fixtures, work, base_env)?
  var verify_on: Map[Str] = {}
  verify_on = verify_on.set("CMAKE_TLS_VERIFY", "ON")
  let _ = download("verify-on", "localhost", "/payload", "other.pem", verify_on, empty_env, "", false,
    tls_listener, null, server_port, certificate, key, fixtures, work, base_env)?
  var proxy_env: Map[Str] = {}
  proxy_env = proxy_env.set("https_proxy", f"http://127.0.0.1:{proxy_port}")
  let proxy_result = download("https-proxy", "localhost", "/payload", "ca.pem", empty_vars, proxy_env, "", true,
    tls_listener, proxy_listener, server_port, certificate, key, fixtures, work, base_env)?
  if proxy_result.proxy_connections != 1 {
    fail f"expected one CONNECT through the proxy, got {proxy_result.proxy_connections}"
  }
  print "local HTTPS qualification: 11 cases passed"
  Ok(())
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"local network qualification failed: {failure.message}"
    exit 1
  }
}
