##! Report whether a TCP connection reaches a listener, for the isolation probe.

let host = args[0]
let port = args[1].parse_int() ?? 0
match net.connect(host, port, timeout: 3s) {
  Ok(connection) => {
    match connection.send(bytes.from_text("cmake-build-network-probe"), timeout: 3s) {
      Ok(_) => {}
      Err(failure) => {
        print f"DENIED:{failure.message}"
        exit 0
      }
    }
    let _ = connection.close()
    print "CONNECTED"
    exit 3
  }
  Err(failure) => {
    print f"DENIED:{failure.message}"
    exit 0
  }
}
