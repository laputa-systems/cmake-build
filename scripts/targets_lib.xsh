##! Target descriptions, CPU baselines and toolchain flag lists.

use targets

## The supported target triples.
## The Linux target triples.
export const LINUX_TRIPLES = ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"]
## The macOS target triple.
export const DARWIN_TRIPLE = "aarch64-apple-darwin"
## Every supported target triple in sorted order.
export const TRIPLES = ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]

## One supported target and its build baselines.
export type Target = {
  triple: Str,
  machine: Str,
  family: Str,
  executable_format: Str,
  cpu_baseline: Str,
  alpine_arch: Str,
  docker_platform: Str,
  musl_loader: Str,
  elf_machine: Int,
  cpu_cflags: List[Str],
  cpu_rustflags: List[Str],
  deployment_target: Str,
  is_macos: Bool,
}

const X86 = Target(
  triple: "x86_64-unknown-linux-musl", machine: "x86_64", family: "linux-musl",
  executable_format: "elf", cpu_baseline: "x86-64-v3", alpine_arch: "x86_64",
  docker_platform: "linux/amd64", musl_loader: "/lib/ld-musl-x86_64.so.1", elf_machine: 62,
  cpu_cflags: ["-march=x86-64-v3", "-madx", "-maes", "-mpclmul"],
  cpu_rustflags: ["-C", "target-cpu=x86-64-v3", "-C", "target-feature=+adx,+aes,+pclmulqdq"],
  deployment_target: "", is_macos: false,
)
const ARM = Target(
  triple: "aarch64-unknown-linux-musl", machine: "aarch64", family: "linux-musl",
  executable_format: "elf", cpu_baseline: "armv8-a+crypto", alpine_arch: "aarch64",
  docker_platform: "linux/arm64", musl_loader: "/lib/ld-musl-aarch64.so.1", elf_machine: 183,
  cpu_cflags: ["-march=armv8-a+crypto"],
  cpu_rustflags: ["-C", "target-feature=+aes,+sha2"],
  deployment_target: "", is_macos: false,
)
const DARWIN = Target(
  triple: "aarch64-apple-darwin", machine: "arm64", family: "macos",
  executable_format: "mach-o", cpu_baseline: "apple-m1", alpine_arch: "",
  docker_platform: "", musl_loader: "", elf_machine: 0,
  cpu_cflags: ["-mcpu=apple-m1"], cpu_rustflags: ["-C", "target-cpu=apple-m1"],
  deployment_target: "27.0", is_macos: true,
)

proc listed() -> Str {
  TRIPLES.join(separator: ", ")
}

## Describe a supported triple.
export proc target_for_triple(triple: Str) -> Result[Target, Error] {
  if triple == X86.triple { return Ok(X86) }
  if triple == ARM.triple { return Ok(ARM) }
  if triple == DARWIN.triple { return Ok(DARWIN) }
  fail f"target not implemented: {triple} (supported: {listed()})"
}

## Check that a shared target description carries every local field.
export proc adopt(shared_target: targets.Target) -> Result[Target, Error] {
  if shared_target.triple == X86.triple { return Ok(X86) }
  if shared_target.triple == ARM.triple { return Ok(ARM) }
  fail f"target not implemented: {shared_target.triple} (supported: {listed()})"
}

## Return the target matching this host.
export proc native_target() -> Result[Target, Error] {
  let found = match targets.native_target() {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  target_for_triple(found.triple)
}
