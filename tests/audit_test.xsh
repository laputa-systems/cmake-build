##! ELF hardening, tool reports, archive evidence, Mach-O links and packaging maps.

use archive
use audit_lib
use common
use inputs_lib
use support
use targets_lib

const FAKE_READELF = r"""#!/bin/sh
dir=${0%/*}
for argument in "$@"; do
  if [ "$argument" = "--elf-output-style=JSON" ]; then cat "$dir/report.json"; exit 0; fi
  if [ "$argument" = "--string-dump=.comment" ]; then cat "$dir/comment"; exit 0; fi
done
if [ "$1" = "-p" ] && [ "$2" = ".comment" ]; then cat "$dir/archive_report"; exit 0; fi
exit 0
"""

const FAKE_STRIP = r"""#!/bin/sh
if [ "$1" = "--strip-debug" ] && [ "$2" = "-o" ]; then cp "$4" "$3"; fi
exit 0
"""

const FAKE_CAT_SCRIPT = r"""#!/bin/sh
dir=${0%/*}
cat "$dir/values"
"""

const FAKE_VALUE_SCRIPT = r"""#!/bin/sh
dir=${0%/*}
name=${0##*/}
cat "$dir/$name.values"
"""

proc make_audit_tools(tools: Path) -> Result[Unit, Error] {
  (tools / "bin").mkdir(parents: true)?
  let bin = tools / "bin"
  let readelf = bin / "llvm-readelf"
  readelf.write(FAKE_READELF)?
  readelf.chmod(0o755)?
  let strip = bin / "llvm-strip"
  strip.write(FAKE_STRIP)?
  strip.chmod(0o755)?
  for name in ["llvm-objdump", "llvm-nm", "llvm-strings"] {
    let path = bin / name
    path.write("#!/bin/sh\nexit 0\n")?
    path.chmod(0o755)?
  }
  (bin / "report.json").write("[]")?
  (bin / "comment").write("clang fixture build")?
  (bin / "archive_report").write("")?
  Ok(())
}

proc valid_report() -> Str {
  "[{\"ProgramHeaders\":[],\"DynamicSection\":[{\"Type\":\"FLAGS_1\",\"Flags\":[\"PIE\"]}],\"Sections\":[{\"Section\":{\"Name\":{\"Name\":\".comment\"}}}]}]"
}

proc linked_report(offset: Int, file_size: Int, library: Str) -> Str {
  var type_map: Map[Any] = {}
  type_map = type_map.set("Name", "PT_INTERP")
  var program_header: Map[Any] = {}
  program_header = program_header.set("Type", type_map)
  program_header = program_header.set("Offset", offset)
  program_header = program_header.set("FileSize", file_size)
  var header_wrapper: Map[Any] = {}
  header_wrapper = header_wrapper.set("ProgramHeader", program_header)
  var program_headers: List[Any] = [header_wrapper]
  var flags_list: List[Any] = ["PIE"]
  var flags_entry: Map[Any] = {}
  flags_entry = flags_entry.set("Type", "FLAGS_1")
  flags_entry = flags_entry.set("Flags", flags_list)
  var needed: Map[Any] = {}
  needed = needed.set("Type", "NEEDED")
  needed = needed.set("Library", library)
  var dynamics: List[Any] = [flags_entry, needed]
  var name_map: Map[Any] = {}
  name_map = name_map.set("Name", ".comment")
  var section_name: Map[Any] = {}
  section_name = section_name.set("Name", name_map)
  var section: Map[Any] = {}
  section = section.set("Section", section_name)
  var sections: List[Any] = [section]
  var report: Map[Any] = {}
  report = report.set("ProgramHeaders", program_headers)
  report = report.set("DynamicSection", dynamics)
  report = report.set("Sections", sections)
  var reports: List[Any] = [report]
  json.encode(reports)?
}

test audit_elf_accepts_and_rejects_reports { |ctx|
  let repo = support.repo_root()?
  let hardened = repo / "tests/fixtures/audit/hardened.elf"
  let scratch = support.scratch(ctx, "audit")?
  let tools = scratch / "tools"
  make_audit_tools(tools)?
  let bin = tools / "bin"
  let x86 = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  (bin / "report.json").write(valid_report())?
  audit_lib.audit_elf(hardened, x86, bin)?

  let cases = [
    {report: "{", comment: "clang", symbols: "", strings: "", message: "invalid ELF report for"},
    {report: "[]", comment: "clang", symbols: "", strings: "", message: "expected exactly one ELF"},
    {report: "[{}]", comment: "clang", symbols: "", strings: "", message: "invalid ELF report for"},
    {report: "{\"ProgramHeaders\":[],\"Sections\":[{\"Section\":{\"Name\":{\"Name\":\".comment\"}}}]}", comment: "clang", symbols: "", strings: "", message: "ELF is not marked PIE"},
    {report: "{\"ProgramHeaders\":[],\"DynamicSection\":[{\"Type\":\"FLAGS_1\",\"Flags\":[\"NOW\"]}],\"Sections\":[{\"Section\":{\"Name\":{\"Name\":\".comment\"}}}]}", comment: "clang", symbols: "", strings: "", message: "ELF is not marked PIE"},
    {report: "{\"ProgramHeaders\":[],\"DynamicSection\":[{\"Type\":\"FLAGS_1\",\"Flags\":[\"PIE\"]},{\"Type\":\"RPATH\"}],\"Sections\":[{\"Section\":{\"Name\":{\"Name\":\".comment\"}}}]}", comment: "clang", symbols: "", strings: "", message: "ELF contains RPATH or RUNPATH"},
    {report: "{\"ProgramHeaders\":[],\"DynamicSection\":[{\"Type\":\"FLAGS_1\",\"Flags\":[\"PIE\"]},{\"Type\":\"RUNPATH\"}],\"Sections\":[{\"Section\":{\"Name\":{\"Name\":\".comment\"}}}]}", comment: "clang", symbols: "", strings: "", message: "ELF contains RPATH or RUNPATH"},
    {report: "{\"ProgramHeaders\":[],\"DynamicSection\":[{\"Type\":\"FLAGS_1\",\"Flags\":[\"PIE\"]},{\"Type\":\"NEEDED\",\"Library\":\"libfixture.so\"}],\"Sections\":[{\"Section\":{\"Name\":{\"Name\":\".comment\"}}}]}", comment: "clang", symbols: "", strings: "", message: "static PIE has dynamic dependencies"},
    {report: "{\"ProgramHeaders\":[],\"DynamicSection\":[{\"Type\":\"FLAGS_1\",\"Flags\":[\"PIE\"]}],\"Sections\":[{\"Section\":{\"Name\":{\"Name\":\".gnu.version_r\"}}}]}", comment: "clang", symbols: "", strings: "", message: "ELF contains unapproved symbol versions"},
    {report: "{\"ProgramHeaders\":[],\"DynamicSection\":[{\"Type\":\"FLAGS_1\",\"Flags\":[\"PIE\"]}],\"Sections\":[]}", comment: "clang", symbols: "", strings: "", message: "ELF lacks compiler provenance"},
    {report: valid_report(), comment: "GCC: fixture", symbols: "", strings: "", message: "ELF contains GCC compiler provenance"},
    {report: valid_report(), comment: "clang fixture", symbols: "0000 T SSL_fixture", strings: "", message: "ELF contains OpenSSL API symbols"},
    {report: valid_report(), comment: "clang fixture", symbols: "", strings: "libstdc++.so", message: "ELF contains an unapproved runtime or OpenSSL library"},
    {report: valid_report(), comment: "clang fixture", symbols: "", strings: "GLIBC_2.30", message: "ELF contains an unapproved runtime or OpenSSL library"},
    {report: valid_report(), comment: "clang fixture", symbols: "", strings: "linked OpenSSL provider", message: "ELF contains unapproved OpenSSL text"},
    {report: valid_report(), comment: "clang fixture", symbols: "", strings: "/src/.work/build/file.c", message: "ELF contains a build-host path"},
    {report: valid_report(), comment: "clang fixture", symbols: "", strings: "/home/fixture/build/file.c", message: "ELF contains a build-host path"},
  ]
  for item in cases {
    var report_text = item.report
    if item.report.starts_with("{") and item.report.ends_with("}") {
      report_text = "[" + item.report + "]"
    }
    (bin / "report.json").write(report_text)?
    (bin / "comment").write(item.comment)?
    (bin / "llvm-nm").write(FAKE_VALUE_SCRIPT)?
    (bin / "llvm-nm").chmod(0o755)?
    (bin / "llvm-nm.values").write(item.symbols)?
    (bin / "llvm-strings").write(FAKE_VALUE_SCRIPT)?
    (bin / "llvm-strings").chmod(0o755)?
    (bin / "llvm-strings.values").write(item.strings)?
    match audit_lib.audit_elf(hardened, x86, bin) {
      Ok(_) => test.fail(f"invalid report accepted: {item.message} symbols={item.symbols} strings={item.strings}"),
      Err(failure) => assert item.message in failure.message, f"{item.message}: {failure.message}"
    }
  }
  let loader_bytes = bytes.concat([bytes.from_text("/lib/ld-musl-x86_64.so.1"), bytes.from_ints([0])?])?
  let linked_binary = scratch / "linked"
  linked_binary.write(bytes.concat([hardened.read_bytes()?, loader_bytes]))?
  let offset = fs.stat(hardened, follow_symlinks: true)?.size
  let dynamic_report = linked_report(offset, loader_bytes.len(), "libc.musl-x86_64.so.1")
  (bin / "report.json").write(dynamic_report)?
  (bin / "comment").write("clang fixture")?
  (bin / "llvm-nm").write("#!/bin/sh\nexit 0\n")?
  (bin / "llvm-nm").chmod(0o755)?
  (bin / "llvm-strings").write("#!/bin/sh\nexit 0\n")?
  (bin / "llvm-strings").chmod(0o755)?
  audit_lib.audit_elf(linked_binary, x86, bin)?
  let wrong_dynamic = dynamic_report.replace("libc.musl-x86_64.so.1", with: "libfixture.so")
  (bin / "report.json").write(wrong_dynamic)?
  match audit_lib.audit_elf(linked_binary, x86, bin) {
    Ok(_) => test.fail("wrong dynamic dependency accepted"),
    Err(failure) => assert "unapproved interpreter or dynamic dependency" in failure.message, failure.message
  }
  (bin / "report.json").write(dynamic_report)?
  let other_loader = bytes.concat([bytes.from_text("/lib/ld-musl-aarch64.so.1"), bytes.from_ints([0])?])?
  let other_binary = scratch / "other-loader"
  other_binary.write(bytes.concat([hardened.read_bytes()?, other_loader]))?
  (bin / "report.json").write(linked_report(offset, other_loader.len(), "libc.musl-x86_64.so.1"))?
  match audit_lib.audit_elf(other_binary, x86, bin) {
    Ok(_) => test.fail("wrong interpreter accepted"),
    Err(failure) => assert "unapproved interpreter or dynamic dependency" in failure.message, failure.message
  }
  (bin / "report.json").write(valid_report())?
  (bin / "llvm-strings").write(FAKE_VALUE_SCRIPT)?
  (bin / "llvm-strings.values").write("OpenSSL\nopenssl/\narchive_openssl_version\nopenssl-probe\ntry_init_openssl_env_vars\n")?
  audit_lib.audit_elf(hardened, x86, bin)?
}

test audit_hardening_rejects_each_gap_before_tools { |ctx|
  let repo = support.repo_root()?
  let fixtures = repo / "tests/fixtures/audit"
  let scratch = support.scratch(ctx, "audit-hardening")?
  let tools = scratch / "tools"
  make_audit_tools(tools)?
  let bin = tools / "bin"
  let x86 = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  (bin / "report.json").write(valid_report())?
  let cases = [
    {file: "wrong-machine.elf", message: "machine is aarch64, expected x86_64"},
    {file: "execstack.elf", message: "executable stack"},
    {file: "no-relro.elf", message: "PT_GNU_RELRO"},
    {file: "lazy.elf", message: "lazy binding"},
  ]
  for item in cases {
    let binary = fixtures / item.file
    let _ = binary
    if item.file == "wrong-machine.elf" {
      let text = "not an elf"
      let path = scratch / "not-elf"
      path.write(text)?
      match audit_lib.audit_elf(path, x86, bin) {
        Ok(_) => test.fail("non-ELF accepted"),
        Err(failure) => assert "invalid ELF" in failure.message, failure.message
      }
      match audit_lib.audit_elf(fixtures / "wrong-machine.elf", x86, bin) {
        Ok(_) => test.fail("wrong machine accepted"),
        Err(failure) => assert item.message in failure.message, failure.message
      }
    } else {
      match audit_lib.audit_elf(fixtures / item.file, x86, bin) {
        Ok(_) => test.fail(f"hardening gap accepted: {item.file}"),
        Err(failure) => assert item.message in failure.message, failure.message
      }
    }
  }
  let hardened = fixtures / "hardened.elf"
  audit_lib.audit_elf(hardened, x86, bin)?
  let stripped = scratch / "stripped"
  audit_lib.strip_debug_elf(hardened, stripped, x86, bin)?
  assert stripped.read_bytes()? == hardened.read_bytes()?, "strip output"
  match audit_lib.strip_debug_elf(hardened, hardened, x86, bin) {
    Ok(_) => test.fail("alias strip accepted"),
    Err(failure) => assert failure.message == "stripping requires a separate destination", failure.message
  }
  (bin / "report.json").write("{")?
  let failed_output = scratch / "failed-strip"
  match audit_lib.strip_debug_elf(hardened, failed_output, x86, bin) {
    Ok(_) => test.fail("invalid stripped output accepted"),
    Err(_) => {}
  }
  assert !(failed_output.exists() ?? false), "failed strip left output"
}

test audit_archives_selected_members_and_provenance { |ctx|
  let scratch = support.scratch(ctx, "audit-archives")?
  let tools = scratch / "tools"
  make_audit_tools(tools)?
  let bin = tools / "bin"
  let header = "reference\textracted\tsymbol\n"
  let extract = scratch / "link.extract"
  let archive_path = scratch / "lib example.a"
  archive_path.write("archive")?
  let absolute = scratch / "libextra.a"
  absolute.write("archive")?
  extract.write(header + "main.o\tlib example.a(one.o)\tentry\nmain.o\tlib example.a(one.o)\tentry alias\nmain.o\tlib example.a(two.o)\tentry\nmain.o\t" + absolute.display() + "(extra.o)\tentry\n")?
  (bin / "archive_report").write("Archive inspection\nFile: lib example.a(one.o)\nclang\nFile: lib example.a(two.o)\nclang\nFile: lib example.a(unselected.o)\nGCC: unused\nFile: libextra.a(extra.o)\nclang\n")?
  audit_lib.audit_archives(extract, scratch, bin)?
  let cases = [
    {content: "", message: "invalid linker extraction evidence"},
    {content: "symbol\textracted\treference\n", message: "invalid linker extraction evidence"},
    {content: header, message: "linker extracted no archive members"},
    {content: header + "main.o\n", message: "invalid extracted archive member"},
    {content: header + "main.o\tordinary.o\tentry\n", message: "invalid extracted archive member"},
  ]
  for item in cases {
    extract.write(item.content)?
    match audit_lib.audit_archives(extract, scratch, bin) {
      Ok(_) => test.fail(f"invalid evidence accepted: {item.message}"),
      Err(failure) => assert item.message in failure.message, failure.message
    }
  }
  extract.write(header + "main.o\tlibssl.a(one.o)\tentry\n")?
  match audit_lib.audit_archives(extract, scratch, bin) {
    Ok(_) => test.fail("unapproved archive accepted"),
    Err(failure) => assert "unapproved linked archive" in failure.message, failure.message
  }
  extract.write(header + "main.o\tlibexample.a(one.o)\tentry\n")?
  (bin / "archive_report").write("File: ordinary.o\nclang\n")?
  match audit_lib.audit_archives(extract, scratch, bin) {
    Ok(_) => test.fail("invalid archive member report accepted"),
    Err(failure) => assert "invalid archive member report" in failure.message, failure.message
  }
  (bin / "archive_report").write("File: libexample.a(one.o)\nGCC: fixture\n")?
  match audit_lib.audit_archives(extract, scratch, bin) {
    Ok(_) => test.fail("GCC archive member accepted"),
    Err(failure) => assert "GCC compiler provenance" in failure.message, failure.message
  }
  (bin / "archive_report").write("File: libexample.a(two.o)\nclang\n")?
  match audit_lib.audit_archives(extract, scratch, bin) {
    Ok(_) => test.fail("missing archive member accepted"),
    Err(failure) => assert "archive members missing from inspection" in failure.message, failure.message
  }
}

test macho_links_and_archive_layout { |ctx|
  let scratch = support.scratch(ctx, "macho")?
  for item in [
    {name: "usr/share/cmake", target: "/etc/passwd"},
    {name: "usr/a", target: "../../outside"},
    {name: "usr/a/b", target: "../../../x"},
    {name: "usr/a", target: ""},
  ] {
    match audit_lib.safe_macho_link(item.name, item.target) {
      Ok(_) => test.fail(f"unsafe macho link accepted: {item.target}"),
      Err(_) => {}
    }
  }
  audit_lib.safe_macho_link("usr/share/cmake", "cmake-4.4")?
  audit_lib.safe_macho_link("usr/share/doc/x", "../licenses")?
  audit_lib.safe_macho_link("usr/a/b/c", "../../d")?

  let root = scratch / "good-root/usr"
  (root / "bin").mkdir(parents: true)?
  (root / "bin/cmake").write("x")?
  let good = scratch / "good.tar.gz"
  let _ = archive.create(good, scratch / "good-root", [Path("usr")], .Tar, compression: .Gzip)?
  let extracted = audit_lib.extract_macho_archive(good, scratch / "out")?
  assert extracted.name() == "usr", extracted.display()

  let flat_root = scratch / "flat-root/usr/bin"
  flat_root.mkdir(parents: true)?
  (flat_root / "cmake").write("x")?
  let flat = scratch / "flat.tar.gz"
  let _ = archive.create(flat, scratch / "flat-root", [Path("usr")], .Tar, compression: .Gzip)?
  let flat_extracted = audit_lib.extract_macho_archive(flat, scratch / "out-flat")?
  assert flat_extracted.name() == "usr", flat_extracted.display()

  let mixed_root = scratch / "mixed-root"
  (mixed_root / "a").mkdir(parents: true)?
  (mixed_root / "a/f").write("x")?
  (mixed_root / "b").mkdir(parents: true)?
  (mixed_root / "b/g").write("y")?
  let mixed = scratch / "mixed.tar.gz"
  let _ = archive.create(mixed, mixed_root, [Path("a"), Path("b")], .Tar, compression: .Gzip)?
  match audit_lib.extract_macho_archive(mixed, scratch / "out-mixed") {
    Ok(_) => test.fail("mixed top-level archive accepted"),
    Err(failure) => assert "share a single top-level directory" in failure.message, failure.message
  }

  let link_root = scratch / "link-root/top/usr/share"
  (link_root / "cmake-4.4").mkdir(parents: true)?
  (link_root / "cmake").symlink(to: Path("cmake-4.4"))?
  let linked = scratch / "linked.tar.gz"
  let _ = archive.create(linked, scratch / "link-root", [Path("top")], .Tar, compression: .Gzip)?
  let linked_extracted = audit_lib.extract_macho_archive(linked, scratch / "out-linked")?
  assert (linked_extracted / "usr/share/cmake").is_symlink() ?? false, "safe symlink"
}

test darwin_targets_and_locks { |ctx|
  let repo = support.repo_root()?
  let sources = inputs_lib.load_sources(repo / "sources.lock.json")?
  var names: List[Str] = []
  for item in sources { names += [item.name] }
  assert "llvm-toolchain-arm64" in names, "darwin toolchain"
  assert "cmake-bootstrap-darwin" in names, "darwin bootstrap cmake"
  let lock = inputs_lib.load_bootstrap(repo / "bootstrap.lock.json")?
  var components: List[Str] = []
  for item in inputs_lib.bootstrap_inputs(lock, "aarch64-apple-darwin") { components += [item.name] }
  assert common.json_same(components |> sort |> collect(), ["cargo", "rust-src", "rust-std", "rustc"]), json.encode(components)?
  let darwin = targets_lib.target_for_triple("aarch64-apple-darwin")?
  assert darwin.executable_format == "mach-o" and darwin.elf_machine == 0 and darwin.musl_loader == "", "darwin target fields"
}

const FAKE_LINKER = r"""#!/bin/sh
dir=${0%/*}
printf '%s\n' "$@" >> "$dir/calls"
printf '%s\n' -- >> "$dir/calls"
output=$2
for argument in "$@"; do
  case "$argument" in --why-extract=*) extract=${argument#--why-extract=} ;; esac
done
case "$output" in
  */link-audit-*)
    test -e "$dir/../final" && exit 90
    cp "$dir/probe.extract" "$extract"
    exit "$(cat "$dir/probe.status")" ;;
esac
printf 'final output' > "$output"
test -e "$dir/final.extract" && cp "$dir/final.extract" "$extract"
exit "$(cat "$dir/final.status")"
"""

proc prelink_in(work: Path, tools: Path, command: List[Str]) -> Result[Int, Error] {
  Ok(cd (work) { audit_lib.prelink(tools, command)? }?)
}

type PrelinkCase = {probe: Int, final: Int, member: Str?, code: Int, message: Str, kept: Bool}

test prelink_isolates_the_probe_and_requires_the_audited_members { |ctx|
  let header = "reference\textracted\tsymbol\n"
  let cases: List[PrelinkCase] = [
    {probe: 0, final: 0, member: "libexample.a(one.o)", code: 0, message: "", kept: true},
    {probe: 19, final: 0, member: "libexample.a(one.o)", code: 19, message: "", kept: false},
    {probe: 0, final: 23, member: "libexample.a(one.o)", code: 23, message: "", kept: true},
    {probe: 0, final: 0, member: "libexample.a(two.o)", code: 0, message: "final link selected different archive members from the audited probe", kept: false},
    {probe: 0, final: 0, member: "", code: 0, message: "invalid linker extraction evidence", kept: false},
    {probe: 0, final: 0, member: null, code: 0, message: "final.extract", kept: false},
  ]
  for index in range(cases.len()) {
    let item = cases[index]
    let work = support.scratch(ctx, f"prelink-{index}")?
    make_audit_tools(work / "tools")?
    let bin = work / "tools/bin"
    (bin / "archive_report").write("File: libexample.a(one.o)\nclang\n")?
    (work / "libexample.a").write("archive")?
    let fake = work / "fake"
    fake.mkdir()?
    let linker = fake / "ld.lld"
    linker.write(FAKE_LINKER)?
    linker.chmod(0o755)?
    (fake / "probe.status").write(f"{item.probe}")?
    (fake / "final.status").write(f"{item.final}")?
    (fake / "probe.extract").write(header + "main.o\tlibexample.a(one.o)\tentry\n")?
    if let member = item.member {
      (fake / "final.extract").write(if member == "" { "" } else { f"{header}main.o\t{member}\tentry\n" })?
    }
    let output = work / "final"
    let command = [
      linker.display(), "-o", output.display(), "-Map", "=", (work / "final.map").display(),
      f"--why-extract={work.display()}/final.extract", f"--dependency-file={work.display()}/final.d", "main.o",
    ]
    match prelink_in(work, bin, command) {
      Ok(code) => {
        assert item.message == "", f"case {index}: accepted"
        assert code == item.code, f"case {index}: exit {code}"
      }
      Err(failure) => assert item.message != "" and item.message in failure.message, f"case {index}: {failure.message}"
    }
    assert common.exists(output) == item.kept, f"case {index}: output kept"
    for entry in fs.children(work)? {
      assert !entry.name.starts_with("link-audit-"), f"case {index}: probe directory left behind"
    }
    let calls = (fake / "calls").read_text()?
    let expected_runs = if item.probe == 0 { 2 } else { 1 }
    assert common.count_text(calls, "\n--\n") == expected_runs, f"case {index}: {calls}"
    if item.probe == 0 {
      assert calls.ends_with(command[1..command.len()].join(separator: "\n") + "\n--\n"), calls
    }
    let probe_call = calls.lines()[0..8].join(separator: "\n")
    assert !(output.display() + "\n" in probe_call) and !("final.map" in probe_call) and !("final.extract" in probe_call) and !("final.d" in probe_call), probe_call
  }
}

test prelink_refuses_incomplete_commands_before_linking { |ctx|
  let work = support.scratch(ctx, "prelink-incomplete")?
  let linker = work / "ld.lld"
  linker.write(r"""#!/bin/sh
touch "${0%/*}/called"
""")?
  linker.chmod(0o755)?
  let name = linker.display()
  for command in [
    [name],
    [name, "-o"],
    [name, "-o", "final", "-Map"],
    [name, "-o", "final", "-Map", "=", "final.map"],
  ] {
    match prelink_in(work, work, command) {
      Ok(_) => test.fail("incomplete link command accepted"),
      Err(failure) => assert failure.message == "link command lacks output or extraction evidence", failure.message
    }
  }
  assert !common.exists(work / "called"), "the linker ran"
}

test macho_extraction_rejects_escaping_and_special_members { |ctx|
  let scratch = support.scratch(ctx, "macho-members")?
  let cases = [
    {name: "absolute", script: "ln -s /etc/passwd top/link", message: ""},
    {name: "escaping", script: "ln -s ../../outside top/link", message: ""},
    {name: "hardlink", script: "printf x > top/a; ln top/a top/b", message: "hard link"},
    {name: "special", script: "mkfifo top/pipe", message: "unsupported archive member"},
  ]
  for item in cases {
    let root = scratch / item.name
    (root / "top").mkdir(parents: true)?
    let packed = scratch / f"{item.name}.tar"
    let _ = common.run_checked(["sh", "-ec", item.script + "; tar -cf \"$1\" top", "sh", packed.display()], cwd: root)?
    let destination = scratch / f"out-{item.name}"
    match audit_lib.extract_macho_archive(packed, destination) {
      Ok(_) => test.fail(f"unsafe archive accepted: {item.name}"),
      Err(failure) => assert item.message in failure.message, failure.message
    }
    assert !common.lstat_exists(destination / "top"), f"{item.name}: extracted before validation"
  }
}
