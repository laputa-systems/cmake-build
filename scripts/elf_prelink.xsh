##! Entry point for the CMake link-time archive audit wrapper.

use audit_lib

if args.len() < 2 {
  eprint "usage: elf_prelink.xsh TOOLS COMMAND..."
  exit 2
}
match audit_lib.prelink(Path(args[0]), args[1..args.len()]) {
  Ok(code) => exit code
  Err(failure) => {
    eprint f"link audit: {failure.message}"
    exit 1
  }
}
