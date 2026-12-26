# Adapted from laputa-systems/xsh, cbfcff1791a41ceecc43db100081303af6355549,
# dev/ci_reuse.xsh and its fixtures. See .github/workflows/scripts/ci_reuse.LICENSE.

use ci_reuse

const REPO = "laputa-systems/cmake-build"
const WORKFLOW = ".github/workflows/ci.yml"
const REQUIRED = ["controller"]
const OTHER = "2222222222222222222222222222222222222222"
type Capture = {status: Status, stdout: Str, stderr: Str}
type Origin = {id: Int, repository_id: Int, head_repository_id: Int, head_sha: Str}
type ArtifactRow = {name: Str, expired: Bool, workflow_run: Origin}
type Repo = {full_name: Str}
type RunRow = {path: Str, event: Str, status: Str, conclusion: Str?, head_sha: Str, repository: Repo, head_repository: Repo}
type StepRow = {name: Str, status: Str, conclusion: Str?}
type JobRow = {name: Str, status: Str, conclusion: Str?, steps: List[StepRow]}
type JobPage = {total_count: Int, jobs: List[JobRow]}
## A merge commit of a pull request head into its base, checked out.
type Checkout = {root: Path, tree: Str, merge: Str, base: Str, head: Str}

proc git(root: Path, ...arguments: List[Str]) -> Result[Str] {
  let result = run.capture --text git -C $root -c user.name=test -c "user.email=test@example.invalid" -c commit.gpgsign=false @arguments
  guard result.status.ok else { fail f"git {arguments.join(" ")}: {result.stderr}" }
  result.stdout.trim()
}

proc checkout(ctx: TestContext) -> Result[Checkout] {
  let root = test.temp_dir(ctx, name: "ci-reuse-repo")?
  let _ = git(root, "init", "-q", "-b", "master")?
  fp"{root}/a".write("base\n")
  let _ = git(root, "add", "a")?
  let _ = git(root, "commit", "-q", "-m", "base")?
  let _ = git(root, "switch", "-q", "-c", "pr")?
  fp"{root}/b".write("change\n")
  let _ = git(root, "add", "b")?
  let _ = git(root, "commit", "-q", "-m", "change")?
  let head = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "master")?
  let base = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "merge", "-q", "--no-ff", "-m", "merge", "pr")?
  {root: root, tree: git(root, "rev-parse", "HEAD^{tree}")?, merge: git(root, "rev-parse", "HEAD")?, base: base, head: head}
}

pure artifact(at: Checkout, id: Int, head = "", name = "", expired = false, fork = false) -> ArtifactRow {
  {name: if name == "" { f"cmake-controller-tree-{at.tree}" } else { name }, expired: expired,
    workflow_run: {id: id, repository_id: 7, head_repository_id: if fork { 8 } else { 7 }, head_sha: if head == "" { at.head } else { head }}}
}

pure run_row(at: Checkout, path = WORKFLOW, event = "pull_request", status = "completed", conclusion: Str? = "success", head = "", head_repo = REPO) -> RunRow {
  {path: path, event: event, status: status, conclusion: conclusion, head_sha: if head == "" { at.head } else { head },
    repository: {full_name: REPO}, head_repository: {full_name: head_repo}}
}

pure jobs(conclusions: List[Str?], extra = 0, native: Str? = "success") -> JobPage {
  let steps: List[StepRow] = [
    {name: "Run the portable suite", status: "completed", conclusion: "success"},
    {name: "Prepare audited native build", status: "completed", conclusion: "success"},
  ]
  let inventory = if native == null { steps } else {
    steps + [{name: "Run the native checks in the builder image", status: "completed", conclusion: native}]
  }
  let rows: List[JobRow] = [{name: REQUIRED[i % REQUIRED.len()], status: "completed", conclusion: conclusions[i], steps: inventory} for i in range(conclusions.len())]
  {total_count: rows.len() + extra, jobs: rows}
}

## Runs `.github/workflows/scripts/ci_reuse.xsh -- find` in the checkout against a fake `gh` that serves
## the artifact list for the checkout's tree and each run in `runs` with its jobs.
proc reuse(ctx: TestContext, at: Checkout, artifacts: List[ArtifactRow], runs: Map[RunRow] = {}, job_pages: Map[JobPage] = {}, query_error = false) -> Result[Capture] {
  let fake = test.temp_dir(ctx, name: "ci-reuse-gh")?
  fp"{fake}/artifacts.json".write(json.encode({total_count: artifacts.len(), artifacts: artifacts})?)
  for {key, value} in runs { fp"{fake}/run-{key}.json".write(json.encode(value)?) }
  for {key, value} in job_pages { fp"{fake}/jobs-{key}.json".write(json.encode(value)?) }
  fp"{fake}/gh".symlink(to: fp"{fs.cwd()?}/.github/workflows/scripts/ci-reuse-gh-fixture.sh")
  let path = e"PATH"?
  let script = fp"{fs.cwd()?}/.github/workflows/scripts/ci_reuse.xsh"
  let bootstrap = fp"{fs.cwd()?}/bootstrap/buildlib-tasks"
  let flags = [word for name in REQUIRED for word in ["--require", name]]
  cd (at.root) {
    env ({PATH: f"{fake}:{path}", TREE: at.tree, QUERY_ERROR: if query_error { "yes" } else { "no" }}) {
      let result = run.capture --text sh $bootstrap $script find $REPO $WORKFLOW cmake-controller-tree @flags
      {status: result.status, stdout: result.stdout, stderr: result.stderr}
    }?
  }?
}

test test_tree_names_the_checked_out_tree { |ctx|
  let at = checkout(ctx)?
  let script = fp"{fs.cwd()?}/.github/workflows/scripts/ci_reuse.xsh"
  let bootstrap = fp"{fs.cwd()?}/bootstrap/buildlib-tasks"
  let printed = cd (at.root) { run.capture --text sh $bootstrap $script tree }?
  assert printed.status.ok and printed.stdout == f"tree={at.tree}\n", printed.stderr
}

test test_a_passing_pull_request_run_of_a_parent_proves_the_tree { |ctx|
  let at = checkout(ctx)?
  let found = reuse(ctx, at, [artifact(at, 5)], runs: {"5": run_row(at)}, job_pages: {"5": jobs(["success"])})?
  assert found.status.ok and found.stdout == "run=5\n", found.stderr
}

test test_the_newest_passing_run_is_chosen_and_failing_runs_are_passed_over { |ctx|
  let at = checkout(ctx)?
  let found = reuse(ctx, at, [artifact(at, 5), artifact(at, 9), artifact(at, 7)],
    runs: {"5": run_row(at), "9": run_row(at, conclusion: "failure"), "7": run_row(at)},
    job_pages: {"5": jobs(["success"]), "9": jobs(["success", "failure"]), "7": jobs(["success"])})?
  assert found.status.ok and found.stdout == "run=7\n", found.stderr
}

pure request(at: Checkout) -> ci_reuse.Request {
  {repository: REPO, workflow: WORKFLOW, artifact: f"cmake-controller-tree-{at.tree}", commits: [at.merge, at.base, at.head], required: REQUIRED}
}

pure checked_run(row: RunRow) -> ci_reuse.Run {
  {path: row.path, trigger: ci_reuse.trigger(row.event), outcome: ci_reuse.outcome(row.status, row.conclusion),
    head_sha: row.head_sha, repository: row.repository.full_name, head_repository: row.head_repository.full_name}
}

pure checked_jobs(page: JobPage) -> List[ci_reuse.Job] {
  [{name: row.name, outcome: ci_reuse.outcome(row.status, row.conclusion),
    steps: [{name: step.name, outcome: ci_reuse.outcome(step.status, step.conclusion)} for step in row.steps]} for row in page.jobs]
}

test test_nothing_else_proves_the_tree { |ctx|
  let at = checkout(ctx)?
  let proof = request(at)
  let valid = run_row(at)
  let matching = checked_jobs(jobs(["success"]))
  assert ci_reuse.passed(checked_run(valid), matching, proof)
  for head in [at.head, at.base, at.merge] {
    assert ci_reuse.passed(checked_run(run_row(at, head:)), matching, proof)
  }
  for artifacts in [[], [artifact(at, 5, expired: true)], [artifact(at, 5, fork: true)], [artifact(at, 5, head: OTHER)], [artifact(at, 5, name: "cmake-controller-tree-other")]] {
    let page = json.decode(json.encode({total_count: artifacts.len(), artifacts: artifacts})?)?.require(ci_reuse.ArtifactPage)?
    assert ci_reuse.candidates(page, proof.artifact, proof.commits) == [], json.encode(artifacts)?
  }
  for row in [
    run_row(at, path: ".github/workflows/lint.yml"), run_row(at, event: "push"), run_row(at, event: "workflow_dispatch"),
    run_row(at, status: "in_progress", conclusion: null), run_row(at, conclusion: "skipped"), run_row(at, conclusion: "cancelled"),
    run_row(at, head: OTHER), run_row(at, head_repo: "other/cmake-build"),
  ] {
    assert ! ci_reuse.passed(checked_run(row), matching, proof), json.encode(row)?
  }
  for page in [jobs([]), jobs(["skipped"]), jobs(["failure"]), jobs([null]), jobs(["success", "success"]), jobs(["success"], native: null), jobs(["success"], native: "skipped"), jobs(["success"], native: "failure")] {
    assert ! ci_reuse.passed(checked_run(valid), checked_jobs(page), proof), json.encode(page)?
  }
}

test test_incomplete_gate_lookup_does_not_prove_a_tree { |ctx|
  let at = checkout(ctx)?
  let found = reuse(ctx, at, [artifact(at, 5)], runs: {"5": run_row(at)}, job_pages: {"5": jobs(["success"], extra: 1)})?
  assert found.status.ok and found.stdout == "run=\n", found.stderr
  assert "incomplete job list" in found.stderr, found.stderr
}

test test_a_failed_query_runs_the_push_in_full { |ctx|
  let at = checkout(ctx)?
  let found = reuse(ctx, at, [artifact(at, 5)], query_error: true)?
  assert found.status.ok and found.stdout == "run=\n"
  assert "fixture API failure" in found.stderr and "running in full" in found.stderr, found.stderr
}

test test_the_command_line_needs_a_repository_workflow_prefix_and_job {
  for arguments in [[], ["trees"], ["find", REPO, WORKFLOW], ["find", REPO, WORKFLOW, "cmake-controller-tree"], ["find", REPO, WORKFLOW, "cmake-controller-tree", "--require"], ["find", REPO, WORKFLOW, "cmake-controller-tree", "extra", "--require", "job"]] {
    assert ci_reuse.command(arguments) is Err(_), json.encode(arguments)?
  }
}
