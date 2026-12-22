##! Reproduce a package from two clean build worktrees.

use common
use hashing
use inputs_lib

proc collect_entries(root_path: Path, relative: Str, result: Map[Any]) -> Result[Map[Any], Error] {
  var updated = result
  let children = fs.children(root_path)? |> sort-by .name |> collect()
  for child in children {
    let name = if relative == "" { child.name } else { f"{relative}/{child.name}" }
    updated = updated.set(name, child.path.display())
    let info = fs.stat(child.path, follow_symlinks: false)?
    if info.kind == "dir" {
      updated = collect_entries(child.path, name, updated)?
    }
  }
  Ok(updated)
}

proc entries_of(root_path: Path) -> Result[Map[Any], Error] {
  collect_entries(root_path, "", {})
}

proc entry_path(entries: Map[Any], name: Str) -> Path? {
  match entries.get(name) {
    Ok(value) => match value {
      text is Str => Path(text)
      else => null
    }
    Err(_) => null
  }
}

## Compare two unpacked trees for type, mode, links and content.
export proc compare_trees(first: Path, second: Path) -> Result[List[Str], Error] {
  let left = entries_of(first)?
  let right = entries_of(second)?
  var names: Set[Str] = set.empty()
  for entry in left {
    names = names.add(entry.key)
  }
  for entry in right {
    names = names.add(entry.key)
  }
  let ordered = names.to_list() |> sort |> collect()
  var differences: List[Str] = []
  for name in ordered {
    let before_path = entry_path(left, name)
    let after_path = entry_path(right, name)
    if before_path == null {
      differences += [f"{name}: missing from first build"]
      continue
    }
    if after_path == null {
      differences += [f"{name}: missing from second build"]
      continue
    }
    let first_path = before_path ?? Path(".")
    let second_path = after_path ?? Path(".")
    let first_info = fs.stat(first_path, follow_symlinks: false)?
    let second_info = fs.stat(second_path, follow_symlinks: false)?
    if first_info.kind != second_info.kind {
      differences += [f"{name}: type differs"]
    } else if first_info.mode.bit_and(0o7777) != second_info.mode.bit_and(0o7777) {
      differences += [f"{name}: mode differs"]
    } else if first_info.kind == "symlink" {
      let first_link = match first_path.readlink() {
        Ok(value) => value.display()
        Err(_) => ""
      }
      let second_link = match second_path.readlink() {
        Ok(value) => value.display()
        Err(_) => ""
      }
      if first_link != second_link {
        differences += [f"{name}: symlink target differs"]
      }
    } else if first_info.kind == "file" and common.sha256_file(first_path)? != common.sha256_file(second_path)? {
      differences += [f"{name}: content differs"]
    } else if first_info.kind != "file" and first_info.kind != "dir" and first_info.kind != "symlink" {
      differences += [f"{name}: unsupported file type"]
    }
  }
  Ok(differences)
}

proc copy_linked(source: Path, destination: Path) -> Result[Unit, Error] {
  let info = fs.stat(source, follow_symlinks: false)?
  if info.kind == "dir" {
    destination.mkdir(parents: true)?
    for child in fs.children(source)? {
      let _ = copy_linked(child.path, destination / child.name)?
    }
  } else if info.kind == "symlink" {
    let target = source.readlink()?
    fs.symlink(target, destination)?
  } else if info.kind == "file" {
    fs.link(source, destination)?
  } else {
    fail f"{source}: unsupported file type"
  }
  Ok(())
}

proc body(root: Path, target: Str, version: Str, commit: Str, scratch: Path, runtime: Path) -> Result[List[Str], Error] {
  let work = root / ".work"
  for index in [1, 2] {
    let checkout = scratch / f"build-{index}"
    let added = common.run_capture(["git", "worktree", "add", "--detach", checkout.display(), commit], cwd: root)?
    if added.code != 0 {
      fail f"cannot create clean build worktree {checkout}: {added.stderr.trim()}"
    }
    let local = checkout / ".work"
    (local / "tmp").mkdir(parents: true)?
    let _ = copy_linked(work / "cache", local / "cache")?
    for name in ["tools", "vendor"] {
      let source = work / "rust" / target / "phases" / name
      let destination = local / "rust" / target / "phases" / name
      destination.parent().mkdir(parents: true)?
      let _ = copy_linked(source, destination)?
    }
    var env_map = common.current_environment()?
    env_map = common.environment_set(env_map, "TMPDIR", (local / "tmp").display())
    let code = common.run_inherited(
      [runtime.display(), (checkout / "build.xsh").display(), "package", "--target", target],
      cwd: checkout, env_map:,
    )?
    if code != 0 {
      fail f"clean build {index} failed ({code})"
    }
    let _ = inputs_lib.safe_extract(
      local / "artifacts" / target / f"cmake-{version}-{target}.tar.xz",
      scratch / f"unpacked-{index}",
    )?
  }
  let trees = [scratch / "unpacked-1", scratch / "unpacked-2"]
  var differences = compare_trees(trees[0], trees[1])?
  let first_archive = scratch / "build-1" / ".work/artifacts" / target / f"cmake-{version}-{target}.tar.xz"
  let second_archive = scratch / "build-2" / ".work/artifacts" / target / f"cmake-{version}-{target}.tar.xz"
  if common.sha256_file(first_archive)? != common.sha256_file(second_archive)? {
    differences += ["archive bytes differ"]
  }
  for index in [1, 2] {
    let executable = trees[index - 1] / "usr/bin/cmake"
    let data = executable.read_bytes()?
    let marker = bytes.from_text((scratch / f"build-{index}").display())
    if data.find(marker) != null {
      differences += [f"build {index}: executable contains its checkout path"]
    }
  }
  Ok(differences)
}

## Run two clean builds and report differences.
export proc reproduce_run(root: Path, target: Str, version: Str, commit: Str, runtime_override: Path? = null) -> Result[List[Str], Error] {
  let runtime = if let supplied = runtime_override {
    supplied
  } else {
    applet.current_exe()?
  }
  let worktrees = root / ".work/wt"
  worktrees.mkdir(parents: true)?
  let scratch = common.mkdtemp("reproduce-", worktrees)?
  defer scratch.remove(missing_ok: true)
  let outcome = body(root, target, version, commit, scratch, runtime)
  var failed: List[Str] = []
  var created: List[Path] = []
  for index in [1, 2] {
    let candidate = scratch / f"build-{index}"
    if common.exists(candidate) {
      created += [candidate]
    }
  }
  for checkout in created {
    let removed = common.run_capture(["git", "worktree", "remove", "--force", checkout.display()], cwd: root)
    match removed {
      Ok(result) => {
        if result.code != 0 {
          failed += [checkout.display()]
        }
      }
      Err(_) => { failed += [checkout.display()] }
    }
  }
  if failed.len() > 0 {
    let listed = failed.join(separator: ", ")
    fail f"could not remove reproduction worktree {listed}"
  }
  outcome
}
