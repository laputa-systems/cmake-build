##! Rust phase records, TLS closure policy and component lock refusals.

use common
use inputs_lib
use locks
use rust_lib
use sandbox_lib
use support
use targets_lib

proc input(name: Str, version: Str, sha: Str) -> locks.Input {
  var extra: Map[Any] = {}
  locks.Input(name:, version:, sha256: sha, urls: ["https://example.invalid/source"], size: 1,
    role: "build-source", target: "all", license: null, purpose: null, extra:)
}

test rust_provider_revision_matches_patch { |ctx|
  let repo = support.repo_root()?
  let patch = (repo / "patches/rustls-ffi/0001-graviola-provider.patch").read_text()?
  let revision = rust_lib.GRAVIOLA_REVISION
  let needle_1 = f"rev={revision}#{revision[0..8]}"
  let needle_2 = f"rev = \"{revision}\""
  assert needle_1 in patch, needle_1
  assert needle_2 in patch, needle_2
  let _ = ctx
}

test rust_check_tree_requires_provider_and_rejects_others {
  let rev = rust_lib.GRAVIOLA_REVISION
  let source = f"https://github.com/laputa-systems/graviola?rev={rev}#{rev[0..8]}"
  let good = f"rustls-ffi v0.15.7 ({source})\nrustls-graviola v0.4.0 ({source})\ngraviola v0.4.5 ({source})\n"
  rust_lib.check_tree(good)?
  let cases = [
    {tree: "rustls-ffi v0.15.7\n", message: "missing"},
    {tree: good + "ring v1.0.0\n", message: "forbidden"},
    {tree: "rustls-ffi v0.15.7\nrustls-graviola v0.4.0\nrustls-graviola v0.4.0\n", message: "unpinned"},
  ]
  for item in cases {
    match rust_lib.check_tree(item.tree) {
      Ok(_) => test.fail(f"invalid TLS tree accepted: {item.message}"),
      Err(failure) => assert item.message in failure.message, failure.message
    }
  }
}

test rust_phase_digest_requires_complete_matching_record { |ctx|
  let scratch = support.scratch(ctx, "rust-digest")?
  let directory = scratch / "phase"
  match rust_lib.phase_digest(directory) {
    Ok(_) => test.fail("missing phase record accepted"),
    Err(failure) => assert "missing or invalid phase record" in failure.message, failure.message
  }
  directory.mkdir()?
  (directory / "output").write("built")?
  let digest = common.tree_digest(directory, exclude: ["phase.json", "state.json"])?
  var record: Map[Any] = {}
  record = record.set("output_digest", digest)
  common.write_json_sorted(directory / "phase.json", record)?
  assert rust_lib.phase_digest(directory)? == digest, "valid digest"
  (directory / "phase.json").write("{")?
  match rust_lib.phase_digest(directory) {
    Ok(_) => test.fail("malformed phase record accepted"),
    Err(failure) => assert "missing or invalid phase record" in failure.message, failure.message
  }
  record = record.set("output_digest", 42)
  common.write_json_sorted(directory / "phase.json", record)?
  match rust_lib.phase_digest(directory) {
    Ok(_) => test.fail("non-string phase digest accepted"),
    Err(failure) => assert "missing or invalid phase record" in failure.message, failure.message
  }
  record = record.set("output_digest", digest)
  common.write_json_sorted(directory / "phase.json", record)?
  (directory / "state.json").write("{\"status\":\"running\"}")?
  match rust_lib.phase_digest(directory) {
    Ok(_) => test.fail("unfinished phase accepted"),
    Err(failure) => assert "phase output does not match its record" in failure.message, failure.message
  }
}

test rust_component_lock_requires_exactly_one_each { |ctx|
  let scratch = support.scratch(ctx, "rust-lock")?
  let cache = inputs_lib.Cache(root: scratch / "cache", offline: true)
  let complete = [
    input("rustc", "1", support.repeated("a", 64)),
    input("cargo", "1", support.repeated("b", 64)),
    input("rust-std", "1", support.repeated("c", 64)),
    input("rust-src", "1", support.repeated("d", 64)),
  ]
  let duplicated = [complete[0], complete[1], complete[2], complete[3], complete[0]]
  let incomplete = [complete[0], complete[1], complete[2]]
  for components in [duplicated, incomplete] {
    match rust_lib.install_tools(cache, components, scratch / "rust", scratch / "tmp") {
      Ok(_) => test.fail("invalid component lock accepted"),
      Err(failure) => assert "Rust component lock is incomplete or duplicated" in failure.message, failure.message
    }
  }
  match rust_lib.vendor(cache, incomplete, complete[0], scratch / "patch", scratch / "rust", scratch / "tmp") {
    Ok(_) => test.fail("vendor accepted incomplete component lock"),
    Err(failure) => assert "Rust component lock is incomplete or duplicated" in failure.message, failure.message
  }
}

test rust_static_build_requires_sealed_container { |ctx|
  if !sandbox_lib.in_container() {
    let scratch = support.scratch(ctx, "rust-static")?
    let prepared = scratch / "prepared"
    prepared.mkdir()?
    let target = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
    let kache = scratch / "kache"
    kache.write("wrapper")?
    match rust_lib.build_static(scratch / "rust", prepared, target, kache, scratch) {
      Ok(_) => test.fail("Rustls static build ran outside a sealed container"),
      Err(failure) => assert "Rustls build requires a sealed container with only loopback networking" in failure.message, failure.message
    }
  }
}
