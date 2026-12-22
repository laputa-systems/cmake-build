##! HTTPS fixture server for the local network qualification.
##!
##! It runs as its own process so the qualification can relay a proxied
##! connection to it. A client that refuses the certificate ends its connection
##! only; the qualification judges each case by what the client reports.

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

proc serve(certificate: Path, key: Path, port_file: Path) -> Result[Unit, Error] {
  let body = bytes.from_text("local TLS payload\n")
  let listener = net.listen("127.0.0.1", 0)?
  defer listener.close()
  let pending = Path(f"{port_file.display()}.tmp")
  pending.write(f"{listener.port}")?
  pending.rename(to: port_file)?
  loop {
    match listener.accept(timeout: 1s) {
      Ok(connection) => {
        match handle_http(connection, certificate, key, body) {
          Ok(_) => {}
          Err(failure) => { eprint f"fixture server: {failure.message}" }
        }
      }
      Err(NetError.Timeout) => {}
      Err(failure) => { fail f"fixture listener failed: {failure.message}" }
    }
  }
  Ok(())
}

if args.len() != 3 {
  eprint "usage: server.xsh CERTIFICATE KEY PORT_FILE"
  exit 2
}
match serve(Path(args[0]), Path(args[1]), Path(args[2])) {
  Ok(_) => exit 0
  Err(failure) => {
    eprint $failure.message
    exit 1
  }
}
