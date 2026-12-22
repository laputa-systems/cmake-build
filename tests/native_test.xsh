##! Prepared native audit and TLS dependency checks.

use audit_lib
use common
use inputs_lib
use locks
use rust_lib
use support
use targets_lib

proc require_prepared(ready: Bool, reason: Str) -> Result[Unit, Error] {
  if env.get_or("CMAKE_REQUIRE_NATIVE", "")? != "1" {
    test.skip("make test-native runs the prepared native checks")
  }
  if !ready {
    fail reason
  }
  Ok(())
}

test native_audit_checks_the_prepared_cmake { |ctx|
  let root = support.repo_root()?
  let target = targets_lib.native_target()?
  let toolchain = root / ".work/build" / target.triple / "phases/prepare/toolchain"
  let cmake = root / ".work/build" / target.triple / "phases/cmake/build/bin/cmake"
  require_prepared(target.executable_format == "elf" and common.is_file(cmake) and common.is_file(toolchain / "bin/llvm-readelf"),
    "prepared native ELF toolchain and CMake phase are required")?
  audit_lib.audit_elf(cmake, target, toolchain / "bin")?
  let scratch = support.scratch(ctx, "native-audit")?
  let stripped = scratch / "cmake-stripped"
  audit_lib.strip_debug_elf(cmake, stripped, target, toolchain / "bin")?
  let original_size = fs.stat(cmake, follow_symlinks: true)?.size
  let stripped_size = fs.stat(stripped, follow_symlinks: true)?.size
  assert stripped_size <= original_size, f"{stripped_size} > {original_size}"
  let _ = ctx
}

test native_tls_locked_dependency_graph { |ctx|
  let root = support.repo_root()?
  let target = targets_lib.native_target()?
  let rust_root = root / ".work/rust" / target.triple
  let lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
  let components = inputs_lib.bootstrap_inputs(lock, target.triple)
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  var source_item: locks.Input? = null
  for item in sources {
    if item.name == "rustls-ffi-source" { source_item = item }
  }
  let source = if let found = source_item { found } else { fail "source lock lacks rustls-ffi-source" }
  let ready = target.executable_format == "elf" and common.is_dir(rust_root / "phases/vendor") and common.is_dir(rust_root / "phases/tools")
  require_prepared(ready, "prepared native Rust phases are required")?
  let cache = inputs_lib.Cache(root: root / ".work/cache", offline: true)
  let patch_path = root / "patches/rustls-ffi/0001-graviola-provider.patch"
  rust_lib.check_host_vendored(rust_root, target, components, source, patch_path, cache, [target.triple], root / ".work/tmp")?
  let scratch = support.scratch(ctx, "native-tls")?
  let changed_patch = scratch / "provider.patch"
  changed_patch.write(patch_path.read_text()? + "\n")?
  match rust_lib.check_host_vendored(rust_root, target, components, source, changed_patch, cache, [target.triple], root / ".work/tmp") {
    Ok(_) => test.fail("changed provider patch accepted"),
    Err(failure) => assert "inputs changed" in failure.message, failure.message
  }
}
