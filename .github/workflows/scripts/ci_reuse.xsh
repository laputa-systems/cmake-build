##! Lets a push skip the jobs a pull request run already passed on the same tree.
##!
##!     sh bootstrap/buildlib-tasks .github/workflows/scripts/ci_reuse.xsh tree
##!     sh bootstrap/buildlib-tasks .github/workflows/scripts/ci_reuse.xsh find REPOSITORY WORKFLOW PREFIX --require JOB [--require JOB]...
##!
##! `tree` prints `tree=TREE` for the checked-out commit; a pull request run of
##! WORKFLOW uploads an artifact named PREFIX-TREE for the merge it tested.
##! `find` prints `run=ID` when such an artifact names the tree of the checked-out
##! commit and the run that uploaded it tested that commit or one of its parents,
##! came from a branch of REPOSITORY, passed, and passed every JOB. Otherwise, and
##! when a query fails, it prints `run=`, so the push runs in full.

# Adapted from laputa-systems/xsh, cbfcff1791a41ceecc43db100081303af6355549,
# dev/ci_reuse.xsh and its fixtures. See .github/workflows/scripts/ci_reuse.LICENSE.

type ArtifactRun = {id: Int, repository_id: Int, head_repository_id: Int?, head_sha: Str}
type Artifact = {name: Str, expired: Bool, workflow_run: ArtifactRun?}
## A single page of GitHub artifact metadata.
export type ArtifactPage = {total_count: Int, artifacts: List[Artifact]}
type Repo = {full_name: Str}
type RunRow = {path: Str, event: Str, status: Str, conclusion: Str?, head_sha: Str, repository: Repo, head_repository: Repo?}
type StepRow = {name: Str, status: Str, conclusion: Str?}
type JobRow = {name: Str, status: Str, conclusion: Str?, steps: List[StepRow]}
type JobPage = {total_count: Int, jobs: List[JobRow]}

## Whether a run or job finished with success; nothing else counts.
export enum Outcome { Passed, NotPassed }

## The event that started a run; only a pull request run can prove a tree.
export enum Trigger { PullRequest, OtherEvent }

## A run as this check reads it.
export type Run = {path: Str, trigger: Trigger, outcome: Outcome, head_sha: Str, repository: Str, head_repository: Str?}

## A named workflow step and whether it actually passed.
export type Step = {name: Str, outcome: Outcome}

## One completed job and the work its steps actually performed.
export type Job = {name: Str, outcome: Outcome, steps: List[Step]}

## What `find` looks for: the artifact named for the tree, the commits a run
## may have tested, and the jobs it must have passed.
export type Request = {repository: Str, workflow: Str, artifact: Str, commits: List[Str], required: List[Str]}

## The command line: `find` with its repository, workflow, artifact prefix and jobs.
export type Find = {repository: Str, workflow: Str, prefix: Str, required: List[Str]}

## The commands this script runs.
export enum Action { Tree, Lookup(Find) }

## Reads GitHub's status and conclusion of a run or job.
export pure outcome(status: Str, conclusion: Str?) -> Outcome {
  match [status, conclusion ?? ""] {
    ["completed", "success"] => .Passed
    else => .NotPassed
  }
}

## Reads GitHub's event name of a run.
export pure trigger(event: Str) -> Trigger {
  match event {
    "pull_request" => .PullRequest
    else => .OtherEvent
  }
}

pure run_of(row: RunRow) -> Run {
  {
    path: row.path,
    trigger: trigger(row.event),
    outcome: outcome(row.status, row.conclusion),
    head_sha: row.head_sha,
    repository: row.repository.full_name,
    head_repository: if let head = row.head_repository { head.full_name } else { null },
  }
}

pure job_of(row: JobRow) -> Job {
  {name: row.name, outcome: outcome(row.status, row.conclusion),
    steps: [{name: step.name, outcome: outcome(step.status, step.conclusion)} for step in row.steps]}
}

## Reads the command line.
export pure command(arguments: List[Str]) -> Result[Action, Error] {
  return Tree when arguments == ["tree"]
  guard ! arguments.is_empty() and arguments[0] == "find" else { fail "expected `tree` or `find REPOSITORY WORKFLOW PREFIX --require JOB...`" }
  var positional = []
  var required = []
  var i = 1
  while i < arguments.len() {
    if arguments[i] == "--require" {
      guard i + 1 < arguments.len() else { fail "--require needs a job name" }
      required += [arguments[i + 1]]
      i += 2
    } else {
      positional += [arguments[i]]
      i += 1
    }
  }
  guard positional.len() == 3 else { fail "expected find REPOSITORY WORKFLOW PREFIX --require JOB..." }
  guard ! required.is_empty() else { fail "name at least one job with --require" }
  Lookup({repository: positional[0], workflow: positional[1], prefix: positional[2], required: required})
}

## The runs that uploaded the artifact from a branch of the repository itself
## for one of the commits, newest first.
export pure candidates(page: ArtifactPage, artifact: Str, commits: List[Str]) -> List[Int] {
  var found = []
  for item in page.artifacts {
    continue when item.name != artifact or item.expired
    guard let origin = item.workflow_run else { continue }
    guard let head = origin.head_repository_id else { continue }
    continue when head != origin.repository_id or origin.head_sha not in commits or origin.id in found
    found += [origin.id]
  }
  found |> sort(desc: true)
}

## Whether a run is a passing pull request run of the workflow, from a branch
## of the repository, for one of the commits, in which every required job passed.
export pure passed(found: Run, jobs: List[Job], request: Request) -> Bool {
  return false when found.path != request.workflow or found.trigger != .PullRequest or found.outcome != .Passed
  return false when found.repository != request.repository or found.head_sha not in request.commits
  return false when (found.head_repository ?? "") != request.repository
  for name in request.required {
    let matching = [job for job in jobs if job.name == name]
    return false when matching.len() != 1 or matching[0].outcome != Passed
    for gate in ["Run the portable suite", "Prepare audited native build", "Run the native checks in the builder image"] {
      let actual = [step for step in matching[0].steps if step.name == gate]
      return false when actual.len() != 1 or actual[0].outcome != Passed
    }
  }
  true
}

proc api(path: Str) [process, error] -> Result[Str] {
  let response = run.capture --text gh api --method GET $path
  guard response.status.ok else { fail f"cannot query {path}: {response.stderr.trim()}" }
  response.stdout
}

proc find(request: Request) [process, error] -> Result[Int?] {
  let listing = f"repos/{request.repository}/actions/artifacts?name={request.artifact}&per_page=100"
  let page = json.decode(api(listing)?)?.require(ArtifactPage)?
  guard page.total_count == page.artifacts.len() else { fail "incomplete artifact list" }
  for id in candidates(page, request.artifact, request.commits) {
    let row = json.decode(api(f"repos/{request.repository}/actions/runs/{id}")?)?.require(RunRow)?
    let jobs = json.decode(api(f"repos/{request.repository}/actions/runs/{id}/jobs?filter=latest&per_page=100")?)?.require(JobPage)?
    guard jobs.total_count == jobs.jobs.len() else { fail f"incomplete job list for run {id}" }
    return id when passed(run_of(row), [job_of(job) for job in jobs.jobs], request)
  }
  null
}

proc git(...arguments: List[Str]) [process, error] -> Result[Str] {
  let response = run.capture --text git @arguments
  guard response.status.ok else { fail f"git {arguments.join(" ")} failed: {response.stderr.trim()}" }
  response.stdout.trim()
}

proc checked_out_tree() [process, error] -> Result[Str] { git("rev-parse", "HEAD^{tree}") }

# The checked-out commit and its parents. A shallow clone must keep the parents.
proc commits() [process, error] -> Result[List[Str]] {
  let parents = git("show", "-s", "--format=%P", "HEAD")?
  [git("rev-parse", "HEAD")?, @[parent for parent in parents.split(" ") if parent != ""]]
}

# The run that already tested the checked-out tree, or null.
proc reusable(options: Find) [process, error] -> Result[Int?] {
  find({
    repository: options.repository,
    workflow: options.workflow,
    artifact: f"{options.prefix}-{checked_out_tree()?}",
    commits: commits()?,
    required: options.required,
  })
}

proc lookup(options: Find) [process, error, io] {
  match reusable(options) {
    Ok(found) => {
      if let id = found {
        eprint f"run {id} already tested this tree"
        print f"run={id}"
      } else {
        eprint f"no passing pull request run of {options.workflow} tested this tree"
        print "run="
      }
    }
    Err(failure) => {
      eprint f"{failure.message}; running in full"
      print "run="
    }
  }
}

proc main(...arguments: List[Str]) [process, error, io] {
  match command(arguments)? {
    Tree => print f"tree={checked_out_tree()?}"
    Lookup(options) => lookup(options)
  }
}
