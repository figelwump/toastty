#!/usr/bin/env python3
"""Tests for the Merge button's pull request script. Disposable Git repositories
with a fake gh and a fake Toastty CLI; never contacts GitHub or a running Toastty.

Run: python3 Tests/Scripts/test_workspace_pull_request.py
"""
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

SCRIPT = Path(__file__).resolve().parents[2] / "Sources/App/Resources/workspace-pull-request.py"

FAKE_GH = r'''#!/usr/bin/env python3
import json, os, re, subprocess, sys
state_path = os.environ["FAKE_STATE"]
state = json.load(open(state_path))
args = sys.argv[1:]

def target():
    """The repository the call acts on, resolved as gh does: --repo, the
    argument of repo view, the api path, or else a guess from the remotes of
    the current directory that prefers upstream, then github, then origin."""
    if "--repo" in args or "-R" in args:
        return args[args.index("--repo" if "--repo" in args else "-R") + 1]
    if args[:2] == ["repo", "view"] and len(args) > 2 and not args[2].startswith("-"):
        return args[2]
    if args[:1] == ["api"]:
        return "/".join(next(a for a in args if a.startswith("repos/")).split("/")[1:3])
    urls = dict(line.split(" ", 1) for line in subprocess.run(
        ["git", "config", "--get-regexp", r"^remote\..*\.url$"], capture_output=True, text=True).stdout.splitlines())
    name = next(n for n in ("upstream", "github", "origin") if f"remote.{n}.url" in urls)
    return re.search(r"[:/]([^/:]+/[^/]+?)(?:\.git)?$", urls[f"remote.{name}.url"]).group(1)

repo = target()
with open(os.environ["FAKE_GH_TARGETS"], "a") as out:
    out.write(f"{repo} {' '.join(args[:2])}\n")

def log():
    # Logged with the Toastty calls, so tests can check the order of changes.
    with open(os.environ["FAKE_TOASTTY_LOG"], "a") as out:
        out.write("gh " + " ".join(args) + "\n")

def save():
    json.dump(state, open(state_path, "w"))

if args[:2] == ["repo", "view"]:
    print(json.dumps({"nameWithOwner": repo, "defaultBranchRef": {"name": "main"},
                      "mergeCommitAllowed": state.get("merge_commit_allowed", True),
                      "squashMergeAllowed": True, "rebaseMergeAllowed": True}))
elif args[:1] == ["pr"] and repo != "test/repo":
    # Every fake PR is in test/repo, as figelwump/ghostty#5 is not in ghostty-org/ghostty.
    sys.exit(f"GraphQL: Could not resolve to a PullRequest with the number of {args[2]}. (repository.pullRequest)")
elif args[:2] == ["pr", "view"]:
    pr = next(p for p in state["prs"] if p["number"] == int(args[2]))
    field = args[args.index("--json") + 1]
    if (state.get("retarget_on_refresh") and field == "mergeable,mergeStateStatus,baseRefName"
            or state.get("retarget_before_merge") and field == "baseRefName"):
        pr.update(baseRefName="main", mergeStateStatus="CLEAN")
        save()
    print(json.dumps(pr))
elif args[:2] == ["pr", "list"]:
    if state.get("fail_pr_list"):
        sys.exit("could not read open pull requests")
    branch = args[args.index("--head") + 1]
    print(json.dumps(state.get("pr_list_response", [p for p in state["prs"]
                     if p["state"] == "OPEN" and p["headRefName"] == branch])))
elif args[:2] == ["pr", "close"]:
    log()
    if state.get("fail_pr_close"):
        sys.exit("GraphQL: could not close pull request")
    # "after_pr_close" replaces the workspace list, as if the user changed a
    # workspace while gh was closing the PR.
    if "after_pr_close" in state:
        state["workspaces"] = state.pop("after_pr_close")
        save()
elif args[:2] == ["pr", "ready"]:
    log()
    next(p for p in state["prs"] if p["number"] == int(args[2]))["isDraft"] = False
    save()
elif args[:3] == ["api", "--method", "PUT"]:
    # The merge API: repos/<slug>/pulls/<number>/merge -f sha=... -f merge_method=...
    log()
    pr = next(p for p in state["prs"] if args[3] == f"repos/test/repo/pulls/{p['number']}/merge")
    fields = dict(a.split("=", 1) for a in args[4:] if "=" in a)
    if state.get("merge_queue_required"):
        sys.exit("gh: Changes must be made through the merge queue (HTTP 405)")
    if fields["sha"] != pr["headRefOid"]:
        sys.exit("gh: Head branch was modified. Review and try the merge again. (HTTP 409)")
    pr["state"] = "MERGED"
    print(json.dumps({"merged": True, "sha": "merge-commit"}))
    save()
else:
    sys.exit(f"unexpected gh call: {args}")
'''

FAKE_TOASTTY = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
state = json.load(open(os.environ["FAKE_STATE"]))
args = sys.argv[1:]
with open(os.environ["FAKE_TOASTTY_LOG"], "a+") as log:
    log.seek(0)
    earlier_lists = log.read().count("workspace.list")
    log.write(" ".join(args) + "\n")
if "workspace.list" in args:
    # "unanswered_lists" holds the indexes of list calls that Toastty does not
    # answer, as when its main thread is busy past the CLI's timeout.
    if earlier_lists in state.get("unanswered_lists", []):
        sys.exit("read() timed out waiting for Toastty")
    # "later_workspaces" replaces the list after the first read, as if the user
    # changed a workspace while the script was running.
    if earlier_lists:
        for path in state.get("recreate_on_later_list", []):
            os.makedirs(path, exist_ok=True)
        for path, head in state.get("head_on_later_list", {}).items():
            subprocess.run(["git", "checkout", "--quiet", "--detach", head], cwd=path, check=True)
        if "worktree_on_later_list" in state:
            repo, branch, path = state["worktree_on_later_list"]
            if not os.path.exists(path):
                subprocess.run(["git", "worktree", "add", "--quiet", path, branch], cwd=repo, check=True)
    workspaces = state.get("later_workspaces") if earlier_lists else None
    print(json.dumps({"ok": True, "result": {"workspaces": workspaces or state["workspaces"],
                                             "callerIsScoped": state.get("scoped", False)}}))
elif "workspace.close" in args:
    # "undone_at_close" lists workspaces whose done mark new work cleared after
    # the script's last read; Toastty refuses a close that requires the mark.
    if "requireDone=true" in args and args[args.index("--workspace") + 1] in state.get("undone_at_close", []):
        print(json.dumps({"ok": False, "error": {"code": "INVALID_PAYLOAD",
                                                 "message": "the workspace is no longer marked done"}}))
        sys.exit(0)
    # "dirty_on_close" maps a workspace to a path its dying command writes into.
    target = state.get("dirty_on_close", {}).get(args[args.index("--workspace") + 1])
    if target:
        open(os.path.join(target, "last-write.txt"), "w").write("written while closing\n")
    for path, head in state.get("head_on_close", {}).items():
        subprocess.run(["git", "checkout", "--quiet", "--detach", head], cwd=path, check=True)
    for path, branch in state.get("branch_on_close", {}).items():
        subprocess.run(["git", "checkout", "--quiet", branch], cwd=path, check=True)
    for path in state.get("recreate_on_close", []):
        os.makedirs(path)
    print(json.dumps({"ok": True, "result": {}}))
else:
    sys.exit(f"unexpected toastty call: {args}")
'''


def workspace_id(number):
    return f"00000000-0000-0000-0000-{number:012d}"


class WorkspacePullRequestTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.origin = self.root / "origin.git"
        self.repo = self.root / "repo"
        subprocess.run(["git", "init", "--bare", "-b", "main", str(self.origin)], check=True, capture_output=True)
        subprocess.run(["git", "clone", "-q", str(self.origin), str(self.repo)], check=True, capture_output=True)
        self.git("config", "user.name", "Cleanup Test")
        self.git("config", f"url.{self.origin}.insteadOf", "https://github.com/test/repo.git")
        self.git("remote", "set-url", "origin", "https://github.com/test/repo.git")
        self.git("config", "user.email", "cleanup@example.invalid")
        self.commit(self.repo, "base")
        self.git("push", "-q", "origin", "main")
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name, body in (("gh", FAKE_GH), ("toastty", FAKE_TOASTTY)):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        self.state_file = self.root / "state.json"
        self.log = self.root / "toastty.log"
        self.gh_targets = self.root / "gh-targets.log"
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_STATE=str(self.state_file),
                        FAKE_TOASTTY_LOG=str(self.log), TOASTTY_CLI_PATH=str(bin_dir / "toastty"),
                        FAKE_GH_TARGETS=str(self.gh_targets))
        self.prs, self.workspaces = [], []
        self.extra_state = {}

    def git(self, *args, cwd=None):
        return subprocess.run(["git", *args], cwd=cwd or self.repo, check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, cwd, message):
        (Path(cwd) / "file.txt").write_text(message + "\n")
        self.git("add", "file.txt", cwd=cwd)
        self.git("commit", "-q", "-m", message, cwd=cwd)
        return self.git("rev-parse", "HEAD", cwd=cwd)

    def task(self, number, state="MERGED", session=False, busy=False, done=True, base="main"):
        """A pushed task branch and worktree with a PR whose head is the pushed tip,
        and a subspace whose terminal sits in the worktree."""
        branch, path = f"task-{number}", self.root / f"task-{number}"
        self.git("worktree", "add", "-q", "-b", branch, str(path), base)
        head = self.commit(path, branch)
        self.git("push", "-q", "-u", "origin", branch, cwd=path)
        self.prs.append({
            "number": number, "state": state, "isDraft": False, "headRefName": branch,
            "headRefOid": head, "baseRefName": "main", "isCrossRepository": False,
            "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "url": f"https://github.com/test/repo/pull/{number}",
            "statusCheckRollup": [{"name": "CI gate", "status": "COMPLETED", "conclusion": "SUCCESS"}],
        })
        self.workspaces.append({
            "workspaceID": workspace_id(number), "title": branch,
            "terminalCwds": [str(path)], "annotations": [], "done": done,
            "activeSessions": [{"sessionID": "s", "agent": "claude", "panelID": "p"}] if session else [],
            "busyTerminalCount": 1 if busy else 0, "unsavedDocumentCount": 0,
        })
        return branch, path

    def detached_task(self, number, at_merge=True, state="MERGED"):
        """A release checkout detached at the PR head or a real Git merge commit."""
        branch, path = self.task(number, state=state)
        self.git("merge", "--quiet", "--no-ff", branch, "-m", f"Merge {branch}")
        merge_head = self.git("rev-parse", "HEAD")
        self.prs[-1]["mergeCommit"] = {"oid": merge_head}
        self.git("checkout", "--quiet", "--detach",
                 merge_head if at_merge else self.prs[-1]["headRefOid"], cwd=path)
        self.workspaces[-1]["annotations"] = [{
            "key": "github-pr", "text": f"PR #{number}", "url": self.prs[-1]["url"]}]
        return branch, path

    def run_script(self, action, number, url=None, workspace=None, repo=None, env=None, head=None, expect_head=None,
                   accepted_base="main", worktree=None, worktree_branch=None, expect_absent_worktree=False,
                   allow_failing_checks=False, expect_error=False):
        """Runs the script as Toastty does, from the workspace's checkout: the
        task's worktree unless `repo` says otherwise. `head` is a waiting
        merge's accepted commit; `expect_head` the commit a merge skill checked."""
        self.state_file.write_text(json.dumps({"prs": self.prs, "workspaces": self.workspaces,
                                               **self.extra_state}))
        result = subprocess.run(
            [sys.executable, str(SCRIPT), action, "--pr", str(number),
             "--pr-url", url or f"https://github.com/test/repo/pull/{number}",
             "--workspace", workspace or workspace_id(number), "--repo", str(repo or self.root / f"task-{number}"),
             *(["--head", head] if head else []),
             *(["--base", accepted_base] if head and accepted_base else []),
             *(["--expect-head", expect_head] if expect_head else []),
             *(["--allow-failing-checks"] if allow_failing_checks else []),
             *(["--worktree", str(worktree), "--worktree-branch", worktree_branch or f"task-{number}"]
               if worktree else []),
             *(["--expect-absent-worktree"] if expect_absent_worktree else [])],
            env=env or self.env, capture_output=True, text=True)
        if expect_error:
            # A run that Toastty runs again: an error exit with no report.
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertEqual(result.stdout, "")
            return result.stderr
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def gh_state(self, number):
        return next(p for p in json.loads(self.state_file.read_text())["prs"] if p["number"] == number)

    @staticmethod
    def merge_call(number, sha, method="merge"):
        return f"gh api --method PUT repos/test/repo/pulls/{number}/merge -f sha={sha} -f merge_method={method}"

    def actions(self):
        """Every change the script made, in order: gh writes and workspace closes."""
        return [line for line in self.log.read_text().splitlines() if "workspace.list" not in line] \
            if self.log.exists() else []

    def closed(self):
        return [line for line in self.actions() if "workspace.close" in line]

    def remote_has(self, branch):
        return bool(self.git("ls-remote", "--heads", "origin", branch))

    # MARK: - Merge

    def test_merge_merges_a_clean_pr_at_the_worktree_head(self):
        _, path = self.task(1, state="OPEN")
        result = self.run_script("merge", 1)
        self.assertEqual(result["status"], "merged", result)
        head = self.prs[0]["headRefOid"]
        self.assertEqual(result["head"], head)
        self.assertEqual(self.actions(), [self.merge_call(1, head)])
        self.assertTrue(path.exists())

    def test_merge_refuses_when_the_checkout_moved_past_the_checked_commit(self):
        _, path = self.task(1, state="OPEN")
        checked = self.prs[0]["headRefOid"]
        # The agent pushed another commit after its merge checks ran.
        newer = self.commit(path, "after the checks")
        self.git("push", "-q", "origin", "task-1", cwd=path)
        self.prs[0]["headRefOid"] = newer
        result = self.run_script("merge", 1, expect_head=checked)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("not the checked commit", result["detail"])
        self.assertEqual(self.actions(), [])
        self.assertEqual(self.run_script("merge", 1, expect_head=newer)["status"], "merged")

    def test_merge_into_an_open_parent_branch_waits_then_cleans_up_only_the_child(self):
        parent, parent_path = self.task(1, state="OPEN")
        parent_head = self.git("rev-parse", parent)
        main_head = self.git("rev-parse", "main")
        child, child_path = self.task(2, state="OPEN", base=parent)
        pr = self.prs[-1]
        pr["baseRefName"] = parent
        head = pr["headRefOid"]
        pr["statusCheckRollup"] = [{"name": "CI gate", "status": "IN_PROGRESS", "conclusion": None}]
        pr["mergeStateStatus"] = "BLOCKED"

        waiting = self.run_script("merge", 2, expect_head=head)
        self.assertEqual(waiting["status"], "waiting", waiting)
        self.assertEqual(waiting["head"], head)
        self.assertEqual(self.actions(), [])

        pr["statusCheckRollup"][0].update(status="COMPLETED", conclusion="SUCCESS")
        pr["mergeStateStatus"] = "CLEAN"
        self.assertEqual(waiting["base"], parent)
        merged = self.run_script("merge", 2, head=head, accepted_base=waiting["base"])
        self.assertEqual(merged["status"], "merged", merged)
        self.assertEqual(self.actions(), [self.merge_call(2, head)])
        self.assertEqual(self.gh_state(1)["state"], "OPEN")

        pr["state"] = "MERGED"
        cleaned = self.run_script("clean-up", 2)
        self.assertEqual(cleaned["status"], "cleaned", cleaned)
        self.assertFalse(child_path.exists())
        self.assertFalse(self.remote_has(child))
        self.assertEqual(self.git("branch", "--list", child), "")
        self.assertTrue(parent_path.exists())
        self.assertEqual(self.git("rev-parse", parent), parent_head)
        self.assertEqual(self.git("ls-remote", "--heads", "origin", parent).split()[0], parent_head)
        self.assertEqual(self.git("rev-parse", "main"), main_head)
        self.assertEqual(self.git("ls-remote", "--heads", "origin", "main").split()[0], main_head)
        self.assertEqual(len(self.closed()), 1)
        self.assertIn(workspace_id(2), self.closed()[0])

    def test_merge_waits_while_checks_run_then_merges_the_accepted_commit(self):
        _, path = self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        self.prs[0]["statusCheckRollup"].append({"name": "slow", "status": "IN_PROGRESS", "conclusion": None})
        self.prs[0]["mergeStateStatus"] = "BLOCKED"
        result = self.run_script("merge", 1)
        self.assertEqual(result["status"], "waiting", result)
        self.assertEqual(result["head"], head)
        self.assertIn("slow", result["detail"])
        self.assertEqual(self.actions(), [])

        # Uncommitted edits after the click are not a new version.
        (path / "notes.txt").write_text("edited after the click\n")
        self.prs[0]["statusCheckRollup"][-1] = {"name": "slow", "status": "COMPLETED", "conclusion": "SUCCESS"}
        self.prs[0]["mergeStateStatus"] = "CLEAN"
        result = self.run_script("merge", 1, head=head)
        self.assertEqual(result["status"], "merged", result)
        self.assertEqual(self.actions(), [self.merge_call(1, head)])

    @staticmethod
    def queued_check(hours, status="QUEUED"):
        """An Actions job's check run that GitHub created `hours` ago, as an
        upstream workflow in a fork whose runner never comes."""
        created = datetime.now(timezone.utc) - timedelta(hours=hours)
        return {"__typename": "CheckRun", "name": "check", "workflowName": "Vouch - Check PR",
                "status": status, "conclusion": None, "startedAt": created.strftime("%Y-%m-%dT%H:%M:%SZ")}

    def test_merge_stops_waiting_for_a_check_that_never_starts(self):
        self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        # The branch requires no check, so GitHub allows the merge while one is pending.
        self.prs[0]["mergeStateStatus"] = "UNSTABLE"
        self.prs[0]["statusCheckRollup"].append(self.queued_check(0.25))
        waiting = self.run_script("merge", 1)
        self.assertEqual(waiting["status"], "waiting", waiting)
        self.assertIn("waiting for checks: Vouch - Check PR / check", waiting["detail"])
        self.assertEqual(self.actions(), [])

        # The same check, still queued 18 hours after GitHub created it.
        self.prs[0]["statusCheckRollup"][-1] = self.queued_check(18)
        merged = self.run_script("merge", 1, head=head)
        self.assertEqual(merged["status"], "merged", merged)
        self.assertIn("did not wait for Vouch - Check PR / check (queued 18 h without starting)", merged["detail"])
        self.assertEqual(self.actions(), [self.merge_call(1, head)])

    def test_merge_still_waits_for_checks_that_run_or_that_github_requires(self):
        cases = {
            # Required: GitHub blocks the merge until the check passes.
            "required and queued": ([self.queued_check(18)], "BLOCKED",
                                    "waiting for GitHub to allow the merge (merge state blocked); "
                                    "not started: Vouch - Check PR / check (queued 18 h without starting)"),
            # Started and running for a long time: not a missing runner.
            "running for hours": ([self.queued_check(18, status="IN_PROGRESS")], "UNSTABLE", "waiting for checks"),
            # Queued with no time from GitHub: its age is unknown. gh writes
            # a missing time as Go's zero time.
            "queued, no time": ([dict(self.queued_check(18), startedAt=None)], "UNSTABLE", "waiting for checks"),
            "queued, zero time": ([dict(self.queued_check(18), startedAt="0001-01-01T00:00:00Z")], "UNSTABLE",
                                  "waiting for checks"),
            # A check that started late still holds the merge while it runs.
            "stuck and running": ([self.queued_check(18),
                                   dict(self.queued_check(0.5, status="IN_PROGRESS"), workflowName="CI", name="build")],
                                  "UNSTABLE", "waiting for checks: CI / build"),
        }
        self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        for name, (checks, merge_state, detail) in cases.items():
            with self.subTest(name):
                self.prs[0]["statusCheckRollup"] = checks
                self.prs[0]["mergeStateStatus"] = merge_state
                result = self.run_script("merge", 1, head=head)
                self.assertEqual(result["status"], "waiting", result)
                self.assertIn(detail, result["detail"])
                self.assertEqual(self.actions(), [])

    def test_waiting_merge_refuses_commits_pushed_after_the_click(self):
        _, path = self.task(1, state="OPEN")
        accepted = self.prs[0]["headRefOid"]
        self.prs[0]["mergeStateStatus"] = "BLOCKED"
        self.assertEqual(self.run_script("merge", 1)["status"], "waiting")

        self.prs[0]["headRefOid"] = self.commit(path, "pushed later")
        self.prs[0]["mergeStateStatus"] = "CLEAN"
        result = self.run_script("merge", 1, head=accepted)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("new commits were pushed", result["detail"])
        # A PR merged by someone else at another commit is not this merge.
        self.prs[0]["state"] = "MERGED"
        self.assertEqual(self.run_script("merge", 1, head=accepted)["status"], "refused")
        self.assertEqual(self.actions(), [])

    def test_waiting_merge_refuses_a_commit_made_in_the_checkout_after_the_click(self):
        _, path = self.task(1, state="OPEN")
        accepted = self.prs[0]["headRefOid"]
        self.prs[0]["mergeStateStatus"] = "BLOCKED"
        self.assertEqual(self.run_script("merge", 1)["status"], "waiting")

        # New agent work keeps the waiting merge, so a commit that is not
        # pushed yet must stop it, also on another branch of the checkout.
        self.git("checkout", "-q", "-b", "scratch", cwd=path)
        local = self.commit(path, "not pushed yet")
        self.prs[0]["mergeStateStatus"] = "CLEAN"
        result = self.run_script("merge", 1, head=accepted)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn(f"it is at {local[:8]}, not {accepted[:8]}", result["detail"])
        self.assertEqual(self.actions(), [])
        # A run that merged before the commit still reports the merge.
        self.prs[0]["state"] = "MERGED"
        self.assertEqual(self.run_script("merge", 1, head=accepted)["status"], "merged")

    def test_waiting_merge_refuses_a_retarget_after_acceptance(self):
        parent, _ = self.task(1, state="OPEN")
        self.task(2, state="OPEN", base=parent)
        pr = self.prs[-1]
        pr.update(baseRefName=parent, mergeStateStatus="BLOCKED")
        waiting = self.run_script("merge", 2)
        self.assertEqual(waiting["status"], "waiting", waiting)
        pr.update(baseRefName="main", mergeStateStatus="CLEAN")
        result = self.run_script("merge", 2, head=waiting["head"], accepted_base=waiting["base"])
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("target branch changed", result["detail"])
        pr["state"] = "MERGED"
        result = self.run_script("merge", 2, head=waiting["head"], accepted_base=waiting["base"])
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("target branch changed", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_rechecks_the_target_during_refresh_and_before_the_merge_request(self):
        parent, _ = self.task(1, state="OPEN")
        self.task(2, state="OPEN", base=parent)
        pr = self.prs[-1]
        for flag in ("retarget_on_refresh", "retarget_before_merge"):
            with self.subTest(flag=flag):
                pr.update(baseRefName=parent, mergeStateStatus="UNKNOWN" if flag == "retarget_on_refresh" else "CLEAN")
                self.extra_state = {flag: True}
                result = self.run_script("merge", 2)
                self.assertEqual(result["status"], "refused", result)
                self.assertIn("target branch changed", result["detail"])
                self.assertEqual(self.actions(), [])

    def test_waiting_merge_requires_the_original_target_branch(self):
        self.task(1, state="OPEN")
        result = self.run_script("merge", 1, head=self.prs[0]["headRefOid"], accepted_base=None)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("no accepted target branch", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_waiting_merge_stops_when_a_check_fails(self):
        self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        self.prs[0]["statusCheckRollup"][-1] = {"name": "CI gate", "status": "COMPLETED", "conclusion": "FAILURE"}
        result = self.run_script("merge", 1, head=head)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("failing checks: CI gate", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_without_checks_merges_past_a_failing_check_github_does_not_require(self):
        self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        # GitHub's state for a mergeable PR whose only failing check is not required.
        self.prs[0]["statusCheckRollup"].append({"name": "ios-simulator", "status": "COMPLETED",
                                                 "conclusion": "FAILURE"})
        self.prs[0]["mergeStateStatus"] = "UNSTABLE"
        refused = self.run_script("merge", 1)
        self.assertEqual(refused["status"], "refused", refused)
        self.assertIn("failing checks: ios-simulator", refused["detail"])
        self.assertEqual(self.actions(), [])

        result = self.run_script("merge", 1, allow_failing_checks=True)
        self.assertEqual(result["status"], "merged", result)
        self.assertEqual(self.actions(), [self.merge_call(1, head)])

    def test_merge_without_checks_waits_for_running_checks_then_merges_past_a_failure(self):
        self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        self.prs[0]["statusCheckRollup"] += [
            {"name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"},
            {"name": "slow", "status": "IN_PROGRESS", "conclusion": None},
        ]
        self.prs[0]["mergeStateStatus"] = "BLOCKED"
        waiting = self.run_script("merge", 1, allow_failing_checks=True)
        self.assertEqual(waiting["status"], "waiting", waiting)
        self.assertIn("slow", waiting["detail"])

        self.prs[0]["statusCheckRollup"][-1].update(status="COMPLETED", conclusion="FAILURE")
        self.prs[0]["mergeStateStatus"] = "UNSTABLE"
        result = self.run_script("merge", 1, head=head, allow_failing_checks=True)
        self.assertEqual(result["status"], "merged", result)
        self.assertEqual(self.actions(), [self.merge_call(1, head)])

    def test_merge_without_checks_refuses_a_failing_check_github_requires(self):
        self.task(1, state="OPEN")
        self.prs[0]["statusCheckRollup"][-1].update(conclusion="FAILURE")
        self.prs[0]["mergeStateStatus"] = "BLOCKED"
        for head in (None, self.prs[0]["headRefOid"]):
            with self.subTest(waiting=head is not None):
                result = self.run_script("merge", 1, head=head, allow_failing_checks=True)
                self.assertEqual(result["status"], "refused", result)
                self.assertIn("GitHub blocks the merge", result["detail"])
                self.assertIn("failing checks: CI gate", result["detail"])
        # Conflicts still refuse.
        self.prs[0]["mergeable"] = "CONFLICTING"
        self.prs[0]["mergeStateStatus"] = "DIRTY"
        result = self.run_script("merge", 1, allow_failing_checks=True)
        self.assertIn("merge conflicts", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_refuses_a_pr_that_already_has_auto_merge_on(self):
        self.task(1, state="OPEN")
        self.prs[0]["autoMergeRequest"] = {"enabledAt": "2026-10-07T00:00:00Z"}
        result = self.run_script("merge", 1)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("auto-merge is on", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_waiting_merge_is_cancelled_by_clearing_the_done_mark(self):
        self.task(1, state="OPEN", done=False)
        head = self.prs[0]["headRefOid"]
        result = self.run_script("merge", 1, head=head)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("no longer marked done", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_never_queues_the_pr(self):
        self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        self.extra_state["merge_queue_required"] = True
        result = self.run_script("merge", 1)
        self.assertEqual(result["status"], "failed", result)
        self.assertIn("merge queue", result["detail"])
        self.assertEqual(self.actions(), [self.merge_call(1, head)])
        self.assertEqual(self.gh_state(1)["state"], "OPEN")

    def test_merge_marks_a_draft_ready_and_uses_an_allowed_method(self):
        self.task(1, state="OPEN")
        head = self.prs[0]["headRefOid"]
        self.prs[0]["isDraft"] = True
        self.prs[0]["mergeStateStatus"] = "DRAFT"
        self.extra_state["merge_commit_allowed"] = False
        result = self.run_script("merge", 1)
        self.assertEqual(result["status"], "waiting", result)
        self.assertEqual(self.actions(), ["gh pr ready 1 --repo test/repo"])

        self.prs[0]["isDraft"] = False
        self.prs[0]["mergeStateStatus"] = "CLEAN"
        self.assertEqual(self.run_script("merge", 1, head=head)["status"], "merged")
        self.assertEqual(self.actions()[1], self.merge_call(1, head, "squash"))

    def test_merge_refuses_without_changes_when_the_pr_is_not_the_accepted_version(self):
        _, dirty = self.task(1, state="OPEN")
        (dirty / "notes.txt").write_text("unsaved\n")
        _, ahead = self.task(2, state="OPEN")
        self.commit(ahead, "local only")
        self.task(3, state="OPEN")
        self.prs[-1]["baseRefName"] = "task-1"
        self.prs[-1]["statusCheckRollup"].append({"name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"})
        self.task(4, state="OPEN")
        self.prs[-1]["baseRefName"] = "task-1"
        self.prs[-1]["mergeable"] = "CONFLICTING"
        self.task(5, state="OPEN")
        self.prs[-1]["baseRefName"] = "task-1"
        self.prs[-1]["mergeStateStatus"] = "BEHIND"
        expected = {1: "uncommitted changes", 2: "is not the commit in this workspace", 3: "failing checks: lint",
                    4: "merge conflicts", 5: "its branch is behind task-1 and must be updated"}
        for number, reason in expected.items():
            result = self.run_script("merge", number)
            self.assertEqual(result["status"], "refused", result)
            self.assertIn(reason, result["detail"])
        result = self.run_script("merge", 3, url="https://github.com/other/repo/pull/3")
        self.assertIn("is not this repository's PR #3", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_reports_an_already_merged_pr_only_at_the_worktree_head(self):
        self.task(1)
        self.assertEqual(self.run_script("merge", 1)["status"], "merged")
        _, ahead = self.task(2)
        self.commit(ahead, "new work")
        result = self.run_script("merge", 2)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("is not the commit in this workspace", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_refuses_from_another_tasks_checkout(self):
        self.task(1, state="OPEN")
        _, other = self.task(2, state="OPEN")
        # The workspace in task-2's worktree carries a stale annotation for PR #1.
        result = self.run_script("merge", 1, repo=other)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("not the worktree of PR #1", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_accepts_the_task_worktree_on_a_local_branch_with_another_name(self):
        """A task made to finish an existing PR gets a worktree on its own local
        branch that pushes to the PR's branch. The task record names that worktree."""
        self.task(1, state="OPEN")
        path = self.root / "task-1"
        self.git("branch", "-m", "task-checkout", cwd=path)
        head = self.prs[0]["headRefOid"]
        # Without the record, no worktree is on the PR's branch.
        refused = self.run_script("merge", 1)
        self.assertEqual(refused["status"], "refused", refused)
        self.assertIn("no worktree has the PR's branch", refused["detail"])
        result = self.run_script("merge", 1, worktree=path, worktree_branch="task-checkout", expect_head=head)
        self.assertEqual(result["status"], "merged", result)
        self.assertEqual(self.actions(), [self.merge_call(1, head)])
        # Later the agent moved the worktree onto a local branch named as the PR's.
        self.prs[0]["state"] = "OPEN"
        self.git("checkout", "-q", "-b", "task-1", cwd=path)
        self.assertEqual(self.run_script("merge", 1, worktree=path, worktree_branch="task-checkout")["status"],
                         "merged")

    def test_merge_with_the_task_worktree_keeps_the_checkout_checks(self):
        self.task(1, state="OPEN")
        path = self.root / "task-1"
        self.git("branch", "-m", "task-checkout", cwd=path)
        (path / "file.txt").write_text("not committed\n")
        result = self.run_script("merge", 1, worktree=path, worktree_branch="task-checkout")
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("uncommitted changes", result["detail"])
        self.git("checkout", "-q", "--", "file.txt", cwd=path)
        self.git("checkout", "-q", "-b", "elsewhere", cwd=path)
        result = self.run_script("merge", 1, worktree=path, worktree_branch="task-checkout")
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("no longer on the recorded branch", result["detail"])
        _, other = self.task(2, state="OPEN")
        result = self.run_script("merge", 1, repo=other, worktree=path, worktree_branch="elsewhere")
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("not the worktree of PR #1", result["detail"])
        # Another checkout at the same commit cannot merge a PR whose branch
        # has its own worktree.
        self.git("checkout", "-q", "-B", "task-1", cwd=path)
        copy = self.root / "copy"
        self.git("worktree", "add", "-q", "-b", "copy", str(copy), "task-1")
        result = self.run_script("merge", 1, repo=copy, worktree=copy, worktree_branch="copy")
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("not the worktree of PR #1", result["detail"])
        self.git("checkout", "-q", "task-checkout", cwd=path)
        missing = self.root / "gone"
        result = self.run_script("merge", 1, worktree=missing, worktree_branch="task-checkout")
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("is missing", result["detail"])
        self.assertEqual(self.actions(), [])

    def test_merge_refuses_when_git_cannot_read_the_worktree_status(self):
        _, path = self.task(1, state="OPEN")
        index = self.repo / ".git" / "worktrees" / "task-1" / "index"
        index.chmod(0)
        self.addCleanup(index.chmod, 0o644)
        result = self.run_script("merge", 1)
        self.assertEqual(result["status"], "refused", result)
        self.assertIn("could not read the worktree status", result["detail"])
        self.assertEqual(self.actions(), [])

    # MARK: - Clean up

    def test_cleanup_closes_the_workspace_and_removes_the_worktree_and_branches(self):
        branch, path = self.task(1)
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertIn("removed worktree", result["detail"])
        self.assertFalse(path.exists())
        self.assertEqual(self.git("branch", "--list", branch), "")
        self.assertFalse(self.remote_has(branch))
        self.assertEqual(len(self.closed()), 1)

    def removed_task(self, number):
        branch, path = self.task(number)
        self.git("worktree", "remove", str(path))
        self.workspaces[-1]["terminalCwds"] = [str(self.root)]
        self.workspaces[-1]["annotations"] = [
            {"key": "github-pr", "text": f"PR #{number}", "url": self.prs[-1]["url"]}]
        return branch, path

    def test_cleanup_recovers_an_absent_worktree_and_branches(self):
        for number, remove_branches in ((1, False), (2, True)):
            with self.subTest(remove_branches=remove_branches):
                branch, path = self.removed_task(number)
                if number == 1:
                    # Recorded cleanup can end idle sessions and commands,
                    # as cleanup of a live task worktree already does.
                    self.workspaces[-1]["activeSessions"] = [{"agent": "codex"}]
                    self.workspaces[-1]["busyTerminalCount"] = 1
                if remove_branches:
                    self.git("branch", "-D", branch)
                    self.git("push", "-q", "origin", "--delete", branch)
                result = self.run_script("clean-up", number, repo=self.repo, worktree=path)
                self.assertEqual(result["status"], "cleaned", result)
                self.assertIn("worktree already absent", result["detail"])
                if number == 1:
                    self.assertIn("ending 1 agent session", result["detail"])
                self.assertFalse(path.exists())
                self.assertEqual(self.git("branch", "--list", branch), "")
                self.assertFalse(self.remote_has(branch))
        self.assertEqual(len(self.closed()), 2)

    def test_missing_worktree_recovery_requires_the_recorded_path_to_stay_absent(self):
        branch, path = self.removed_task(1)
        path.mkdir()
        (path / "notes.txt").write_text("new work")
        result = self.run_script("clean-up", 1, repo=self.repo, worktree=path)
        self.assertEqual(result["status"], "skipped", result)
        self.assertTrue((path / "notes.txt").exists())
        (path / "notes.txt").unlink()
        path.rmdir()
        path.symlink_to(self.root / "missing-target", target_is_directory=True)
        result = self.run_script("clean-up", 1, repo=self.repo, worktree=path)
        self.assertEqual(result["status"], "skipped", result)
        self.assertTrue(path.is_symlink())
        self.assertTrue(self.remote_has(branch))
        self.assertEqual(self.closed(), [])

    def test_missing_worktree_recovery_preserves_workspace_guards(self):
        for number, problem in enumerate(("no chip", "wrong chip", "duplicate", "unsaved", "not done"), 1):
            with self.subTest(problem=problem):
                branch, path = self.removed_task(number)
                workspace = self.workspaces[-1]
                if problem == "no chip":
                    workspace["annotations"] = []
                elif problem == "wrong chip":
                    workspace["annotations"][0]["url"] += "/files"
                elif problem == "duplicate":
                    self.workspaces.append(dict(workspace, workspaceID=workspace_id(99)))
                elif problem == "unsaved":
                    workspace["unsavedDocumentCount"] = 1
                else:
                    workspace["done"] = False
                result = self.run_script("clean-up", number, repo=self.repo, worktree=path)
                self.assertEqual(result["status"], "skipped", result)
                self.assertTrue(self.remote_has(branch))
        self.assertEqual(self.closed(), [])

    def test_missing_worktree_recovery_rereads_documents_and_done_mark(self):
        for number, change in ((1, "documents"), (2, "done")):
            with self.subTest(change=change):
                _, path = self.removed_task(number)
                if change == "documents":
                    self.extra_state["later_workspaces"] = [dict(self.workspaces[-1], unsavedDocumentCount=1)]
                else:
                    self.extra_state = {"undone_at_close": [workspace_id(number)]}
                result = self.run_script("clean-up", number, repo=self.repo, worktree=path)
                self.assertEqual(result["status"], "stopped", result)

    def test_missing_worktree_recovery_keeps_a_recreated_path(self):
        for number, when in ((1, "on_later_list"), (2, "on_close")):
            with self.subTest(when=when):
                branch, path = self.removed_task(number)
                self.extra_state = {"recreate_" + when: [str(path)]}
                result = self.run_script("clean-up", number, repo=self.repo, worktree=path)
                self.assertEqual(result["status"], "stopped" if number == 1 else "partial", result)
                self.assertTrue(path.is_dir())
                self.assertTrue(self.remote_has(branch))
                self.assertNotEqual(self.git("branch", "--list", branch), "")

    def test_missing_worktree_recovery_keeps_registered_worktrees(self):
        for number, locked in ((1, False), (2, True)):
            with self.subTest(locked=locked):
                branch, path = self.task(number)
                self.workspaces[-1]["annotations"] = [
                    {"key": "github-pr", "url": self.prs[-1]["url"]}]
                if locked:
                    self.git("worktree", "lock", str(path))
                shutil.rmtree(path)
                result = self.run_script("clean-up", number, repo=self.repo, worktree=path)
                self.assertEqual(result["status"], "skipped", result)
                self.assertTrue(self.remote_has(branch))
        self.assertEqual(self.closed(), [])

    def test_missing_worktree_recovery_keeps_a_branch_checked_out_elsewhere(self):
        branch, path = self.removed_task(1)
        other = self.root / "new-task"
        self.git("worktree", "add", "-q", str(other), branch)
        result = self.run_script("clean-up", 1, repo=self.repo, worktree=path)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("checked out", result["detail"])
        self.assertTrue(other.exists())
        self.assertTrue(self.remote_has(branch))

    def test_task_cleanup_ends_terminals_in_other_checkouts(self):
        """The task record names the task space, so its terminals in the main
        checkout or in another task's worktree close with it, as an idle agent
        session does. Those checkouts and their uncommitted files stay."""
        _, other_task = self.task(9)
        (other_task / "draft.txt").write_text("uncommitted\n")
        _, path = self.task(1)
        _, removed = self.removed_task(2)
        pr_branch, task_branch = self.task(3)[0], "task-3-checkout"
        self.git("branch", "-m", task_branch, cwd=self.root / "task-3")
        self.workspaces[-1]["annotations"] = [{"key": "github-pr", "url": self.prs[-1]["url"]}]
        for workspace in self.workspaces[1:]:
            workspace["terminalCwds"] += [str(self.repo), str(other_task / "src")]
            workspace["activeSessions"] = [{"agent": "codex"}, {"agent": "codex"}]
            workspace["busyTerminalCount"] = 2
        for number, worktree, branch in ((1, path, None), (2, removed, None),
                                         (3, self.root / "task-3", task_branch)):
            with self.subTest(number=number):
                result = self.run_script("clean-up", number, repo=self.repo, worktree=worktree,
                                         worktree_branch=branch)
                self.assertEqual(result["status"], "cleaned", result)
                self.assertIn("ending 2 agent sessions", result["detail"])
                self.assertFalse(worktree.exists())
        self.assertEqual(len(self.closed()), 3)
        self.assertTrue(self.remote_has(pr_branch))
        self.assertEqual((other_task / "draft.txt").read_text(), "uncommitted\n")
        self.assertIn(str(self.repo), self.git("worktree", "list", "--porcelain"))

    def test_task_cleanup_keeps_a_worktree_nested_in_an_ignored_folder(self):
        """Git status hides a checkout in an ignored folder of the task's
        worktree; removing the task's worktree would delete it."""
        branch, path = self.task(1)
        with open(self.repo / ".git" / "info" / "exclude", "a") as exclude:
            exclude.write("nested/\n")
        nested = path / "nested" / "other"
        self.git("worktree", "add", "-q", "-b", "other-work", str(nested), "main")
        (nested / "draft.txt").write_text("uncommitted\n")
        self.workspaces[-1]["terminalCwds"].append(str(nested))
        result = self.run_script("clean-up", 1, repo=self.repo, worktree=path)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("another worktree is inside it", result["detail"])
        self.assertEqual((nested / "draft.txt").read_text(), "uncommitted\n")
        self.assertTrue(self.remote_has(branch))
        self.assertEqual(self.closed(), [])

    def test_missing_worktree_recovery_keeps_moved_or_shared_branches(self):
        for number, shared in ((1, False), (2, True)):
            with self.subTest(shared=shared):
                branch, path = self.removed_task(number)
                if shared:
                    self.extra_state["pr_list_response"] = [
                        {"number": 99, "headRefName": branch, "isCrossRepository": False}]
                else:
                    unpublished = self.commit(self.repo, "unpublished work")
                    self.git("update-ref", f"refs/heads/{branch}", unpublished)
                result = self.run_script("clean-up", number, repo=self.repo, worktree=path)
                self.assertEqual(result["status"], "partial", result)
                self.assertEqual(self.remote_has(branch), shared)
                self.assertNotEqual(self.git("branch", "--list", branch), "")

    def test_cleanup_checks_recorded_branch_and_exact_registered_path(self):
        branch, path = self.task(1)
        # A branch that is neither the recorded branch nor the PR's branch.
        self.git("checkout", "-q", "-b", "another-branch", cwd=path)
        for recorded in ("task-1", "first-pr-branch"):
            with self.subTest(recorded=recorded):
                result = self.run_script("clean-up", 1, worktree=path, worktree_branch=recorded)
                self.assertEqual(result["status"], "skipped", result)
                self.assertIn("recorded branch", result["detail"])
                self.assertNotIn("refusal", result)
                self.assertTrue(path.exists())
                self.assertTrue(self.remote_has(branch))
                self.assertEqual(self.closed(), [])

    def test_cleanup_worktree_moved_onto_a_later_pr_branch(self):
        """The task merged its first PR from the recorded branch, then a second PR
        from another branch that its worktree now has checked out."""
        # Number 4: the first branch's commit is only on the PR's own branch,
        # as after a squash merge, so deleting that remote branch loses it.
        for number, first_on_origin, dirty in ((1, True, False), (2, False, False), (3, True, True),
                                               (4, False, False)):
            with self.subTest(number=number, first_on_origin=first_on_origin, dirty=dirty):
                pr_branch, path = self.task(number)
                first = f"first-{number}"
                if first_on_origin:
                    self.git("branch", first, "origin/main")
                elif number == 4:
                    self.git("branch", first, pr_branch)
                else:
                    self.git("branch", first, self.commit(self.repo, f"unpushed {number}"))
                    self.git("reset", "-q", "--hard", "origin/main")
                first_head = self.git("rev-parse", first)
                if dirty:
                    (path / "file.txt").write_text("not committed\n")
                closes_before = len(self.closed())

                result = self.run_script("clean-up", number, worktree=path, worktree_branch=first)
                if dirty:
                    self.assertEqual(result["status"], "skipped", result)
                    self.assertIn("uncommitted changes", result["detail"])
                    self.assertTrue(path.exists())
                    self.assertTrue(self.remote_has(pr_branch))
                    self.assertEqual(self.git("rev-parse", first), first_head)
                    self.assertEqual(len(self.closed()), closes_before)
                    continue
                self.assertEqual(result["status"], "cleaned", result)
                self.assertFalse(path.exists())
                self.assertEqual(self.git("branch", "--list", pr_branch), "")
                self.assertFalse(self.remote_has(pr_branch))
                self.assertEqual(len(self.closed()), closes_before + 1)
                if first_on_origin:
                    self.assertIn(f"deleted local branch {first}", result["detail"])
                    self.assertEqual(self.git("branch", "--list", first), "")
                else:
                    self.assertIn(f"kept local branch {first}", result["detail"])
                    self.assertEqual(self.git("rev-parse", first), first_head)

    def task_on_another_branch(self):
        pr_branch, path = self.task(1)
        task_branch = "task-checkout"
        self.git("branch", "-m", task_branch, cwd=path)
        self.workspaces[-1]["annotations"] = [{"key": "github-pr", "url": self.prs[-1]["url"]}]
        return pr_branch, task_branch, path

    def test_cleanup_another_branch_keeps_both_remote_branches_and_the_local_pr_branch(self):
        pr_branch, task_branch, path = self.task_on_another_branch()
        head = self.git("rev-parse", "HEAD", cwd=path)
        self.git("branch", pr_branch, head)
        # The task and PR tips differ, and the task tip is on origin.
        task_head = self.commit(path, "pushed from the task")
        self.git("push", "-q", "origin", task_branch, cwd=path)

        result = self.run_script("clean-up", 1, worktree=path, worktree_branch=task_branch)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertFalse(path.exists())
        self.assertEqual(self.git("branch", "--list", task_branch), "")
        self.assertEqual(self.git("rev-parse", pr_branch), head)
        self.assertTrue(self.git("ls-remote", "--heads", "origin", pr_branch).startswith(head))
        self.assertTrue(self.git("ls-remote", "--heads", "origin", task_branch).startswith(task_head))

    def test_cleanup_another_branch_keeps_commits_no_longer_on_origin(self):
        pr_branch, task_branch, path = self.task_on_another_branch()
        task_head = self.commit(path, "only in the task")
        self.git("push", "-q", "origin", task_branch, cwd=path)
        # A stale tracking ref must not count as a remote copy.
        self.git("--git-dir", str(self.origin), "update-ref", "-d", f"refs/heads/{task_branch}")
        self.assertEqual(self.git("rev-parse", f"origin/{task_branch}"), task_head)

        result = self.run_script("clean-up", 1, worktree=path, worktree_branch=task_branch)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertFalse(path.exists())
        self.assertEqual(self.git("rev-parse", task_branch), task_head)
        self.assertTrue(self.remote_has(pr_branch))

    def test_cleanup_another_branch_keeps_a_worktree_switched_at_close(self):
        pr_branch, task_branch, path = self.task_on_another_branch()
        # Switching branches at the same commit must invalidate the selection.
        self.git("branch", pr_branch, "HEAD", cwd=path)
        self.extra_state["branch_on_close"] = {str(path): pr_branch}

        result = self.run_script("clean-up", 1, worktree=path, worktree_branch=task_branch)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("recorded branch", result["detail"])
        self.assertTrue(path.exists())
        self.assertTrue(self.remote_has(pr_branch))
        self.assertEqual(len(self.closed()), 1)

    def test_cleanup_another_branch_stops_if_documents_or_the_pr_link_change(self):
        _, task_branch, path = self.task_on_another_branch()
        workspace = self.workspaces[-1]
        for changed_workspace, reason in (
            (dict(workspace, unsavedDocumentCount=1), "unsaved document changes"),
            (dict(workspace, annotations=[{"key": "github-pr", "url": "https://github.com/test/repo/pull/2"}]),
             "exact URL"),
        ):
            with self.subTest(reason=reason):
                self.extra_state["later_workspaces"] = [changed_workspace]
                result = self.run_script("clean-up", 1, worktree=path, worktree_branch=task_branch)
                self.assertIn(result["status"], ("stopped", "skipped"), result)
                self.assertIn(reason, result["detail"])
                self.assertTrue(path.exists())
                self.assertEqual(self.closed(), [])

    def test_cleanup_another_branch_recovers_absent_worktree_without_touching_branches(self):
        pr_branch, task_branch, path = self.task_on_another_branch()
        self.git("worktree", "remove", str(path))
        self.workspaces[-1]["terminalCwds"] = [str(self.root)]

        result = self.run_script("clean-up", 1, repo=self.repo, worktree=path, worktree_branch=task_branch)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertIn("kept all branches", result["detail"])
        self.assertTrue(self.remote_has(pr_branch))
        self.assertNotEqual(self.git("branch", "--list", task_branch), "")

    def test_cleanup_recorded_path_preserves_detached_cleanup(self):
        for number, at_merge in ((1, False), (2, True)):
            with self.subTest(at_merge=at_merge):
                _, path = self.detached_task(number, at_merge=at_merge)
                result = self.run_script("clean-up", number, repo=self.repo, worktree=path)
                self.assertEqual(result["status"], "cleaned", result)
                self.assertFalse(path.exists())

    def test_cleanup_can_use_a_detached_primary_checkout_without_removing_it(self):
        _, path = self.task(1)
        self.git("checkout", "-q", "--detach")
        primary_head = self.git("rev-parse", "HEAD")
        result = self.run_script("clean-up", 1, repo=self.repo, worktree=path)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertTrue(self.repo.exists())
        self.assertEqual(self.git("rev-parse", "HEAD"), primary_head)
        self.assertIn(str(self.repo), self.git("worktree", "list", "--porcelain"))

    def test_recorded_worktree_flags_require_both_values_and_cleanup(self):
        self.task(1)
        for action, flags in (("merge", ["--worktree", "/missing", "--worktree-branch", "task-1"]),
                              ("close", ["--worktree", "/missing", "--worktree-branch", "task-1"]),
                              ("clean-up", ["--worktree", "/missing"]),
                              ("clean-up", ["--worktree", "/missing", "--worktree-branch", "task-1",
                                            "--expect-absent-worktree"]),
                              ("clean-up", ["--worktree", "", "--worktree-branch", ""])):
            with self.subTest(action=action, flags=flags):
                result = subprocess.run([sys.executable, str(SCRIPT), action, "--pr", "1",
                    "--pr-url", self.prs[-1]["url"], "--workspace", workspace_id(1), "--repo", str(self.repo), *flags],
                    capture_output=True, text=True, env=self.env)
                self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.closed(), [])

    def removed_legacy_task(self, number=1):
        """A restored, idle space whose worktree was removed elsewhere."""
        branch, path = self.task(number)
        self.workspaces[-1]["annotations"] = [{"key": "github-pr", "url": self.prs[-1]["url"]}]
        self.git("worktree", "remove", str(path))
        # A restored terminal falls back to the project's parent directory.
        self.workspaces[-1]["terminalCwds"] = [str(self.root)]
        return branch, path

    def test_cleanup_closes_an_idle_space_after_its_worktree_was_removed(self):
        branch, _ = self.removed_legacy_task()
        # The branch can have new work; workspace-only cleanup must keep it.
        self.git("update-ref", f"refs/heads/{branch}", "main")
        result = self.run_script("clean-up", 1, repo=self.repo, expect_absent_worktree=True)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertIn("worktree already absent", result["detail"])
        self.assertIn("requireDone=true", self.closed()[0])
        self.assertEqual(self.git("rev-parse", branch), self.git("rev-parse", "main"))
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_without_a_worktree_preserves_spaces_with_work_or_uncertain_identity(self):
        self.removed_legacy_task()
        original = self.workspaces[0]
        for changes in (
            {"done": False}, {"unsavedDocumentCount": 1}, {"busyTerminalCount": 1},
            {"activeSessions": [{"agent": "codex"}]}, {"annotations": []},
            {"annotations": [{"key": "github-pr", "url": "https://github.com/other/repo/pull/1"}]},
            {"annotations": original["annotations"] * 2},
            {"terminalCwds": [str(self.repo)]},
        ):
            with self.subTest(changes=changes):
                self.workspaces = [dict(original, **changes)]
                result = self.run_script("clean-up", 1, repo=self.repo)
                self.assertEqual(result["status"], "skipped", result)
                self.assertEqual(self.closed(), [])
        self.workspaces = [original]
        self.extra_state["scoped"] = True
        self.assertEqual(self.run_script("clean-up", 1, repo=self.repo)["status"], "skipped")
        self.assertEqual(self.closed(), [])

    def test_cleanup_without_a_worktree_requires_an_unambiguous_exact_workspace(self):
        self.removed_legacy_task()
        self.assertEqual(self.run_script("clean-up", 1, repo=self.repo, workspace=workspace_id(99))["status"], "skipped")
        self.workspaces.append(dict(self.workspaces[0], workspaceID=workspace_id(2)))
        self.assertEqual(self.run_script("clean-up", 1, repo=self.repo)["status"], "skipped")
        self.assertEqual(self.closed(), [])

    def test_cleanup_without_a_worktree_rechecks_before_closing(self):
        self.removed_legacy_task()
        for changes in ({"unsavedDocumentCount": 1}, {"busyTerminalCount": 1},
                        {"annotations": []}, {"terminalCwds": [str(self.repo)]}):
            with self.subTest(changes=changes):
                self.log.unlink(missing_ok=True)
                self.extra_state["later_workspaces"] = [dict(self.workspaces[0], **changes)]
                result = self.run_script("clean-up", 1, repo=self.repo)
                self.assertEqual(result["status"], "stopped", result)
                self.assertEqual(self.closed(), [])

    def test_cleanup_without_a_worktree_still_requires_done_at_close(self):
        self.removed_legacy_task()
        self.extra_state["undone_at_close"] = [workspace_id(1)]
        result = self.run_script("clean-up", 1, repo=self.repo)
        self.assertEqual(result["status"], "stopped", result)
        self.assertIn("no longer marked done", result["detail"])

    def test_cleanup_without_a_worktree_keeps_a_checkout_that_reappears(self):
        branch, path = self.removed_legacy_task()
        self.extra_state["worktree_on_later_list"] = [str(self.repo), branch, str(path)]
        result = self.run_script("clean-up", 1, repo=self.repo)
        self.assertEqual(result["status"], "stopped", result)
        self.assertIn("worktree reappeared", result["detail"])
        self.assertTrue(path.exists())
        self.assertEqual(self.closed(), [])

    def test_cleanup_never_removes_the_primary_checkout_on_the_pr_branch(self):
        branch, _ = self.removed_legacy_task()
        self.git("checkout", "--quiet", branch)
        result = self.run_script("clean-up", 1, repo=self.repo)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("primary checkout", result["detail"])
        self.assertTrue(self.repo.exists())
        self.assertEqual(self.closed(), [])

    def test_cleanup_without_a_worktree_never_closes_an_unmerged_task(self):
        self.removed_legacy_task()
        self.prs[0]["state"] = "OPEN"
        self.assertEqual(self.run_script("clean-up", 1, repo=self.repo)["status"], "skipped")
        self.assertEqual(self.closed(), [])

    def test_adopted_cleanup_keeps_a_worktree_found_only_by_branch_name(self):
        branch, path = self.task(1)
        self.workspaces[0]["terminalCwds"] = [str(self.root)]
        self.workspaces[0]["annotations"] = [{"key": "github-pr", "url": self.prs[0]["url"]}]
        result = self.run_script("clean-up", 1, repo=self.repo, expect_absent_worktree=True)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("no saved checkout", result["detail"])
        self.assertTrue(path.exists())
        self.assertNotEqual(self.git("branch", "--list", branch), "")
        self.assertTrue(self.remote_has(branch))
        self.assertEqual(self.actions(), [])

    def test_cleanup_closes_an_idle_space_with_prunable_worktree_metadata(self):
        branch, path = self.task(1)
        shutil.rmtree(path)
        self.assertIn("prunable", self.git("worktree", "list", "--porcelain"))
        self.workspaces[0]["terminalCwds"] = [str(self.root)]
        self.workspaces[0]["annotations"] = [{"key": "github-pr", "url": self.prs[0]["url"]}]
        result = self.run_script("clean-up", 1, repo=self.repo, expect_absent_worktree=True)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertIn("worktree already absent", result["detail"])
        self.assertNotEqual(self.git("branch", "--list", branch), "")
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_removes_detached_worktrees_at_the_pr_head_or_merge_commit(self):
        for number, at_merge in ((1, False), (2, True)):
            with self.subTest(at_merge=at_merge):
                branch, path = self.detached_task(number, at_merge=at_merge)
                result = self.run_script("clean-up", number)
                self.assertEqual(result["status"], "cleaned", result)
                self.assertFalse(path.exists())
                self.assertEqual(self.git("branch", "--list", branch), "")
                self.assertFalse(self.remote_has(branch))

    def test_cleanup_detached_pr_head_does_not_need_a_merge_commit_or_branches(self):
        branch, path = self.detached_task(1, at_merge=False)
        self.prs[-1]["mergeCommit"] = None
        self.git("branch", "-D", branch)
        self.git("push", "--quiet", "origin", "--delete", branch)
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertFalse(path.exists())

    def test_cleanup_selects_the_exact_nested_detached_checkout_and_keeps_the_outer(self):
        _, outer = self.detached_task(1)
        _, inner = self.detached_task(2)
        nested = outer / "inner"
        self.git("worktree", "move", str(inner), str(nested))
        # No terminal path can bypass the retained guard against another
        # worktree. The chip associates only the clicked inner checkout.
        self.workspaces[-1]["terminalCwds"] = []
        subdirectory = nested / "subdirectory"
        subdirectory.mkdir()
        result = self.run_script("clean-up", 2, repo=subdirectory)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertTrue(outer.exists())
        self.assertFalse(nested.exists())
        self.assertEqual(len(self.closed()), 1)
        self.assertIn(workspace_id(2), self.closed()[0])

    def test_cleanup_never_selects_the_detached_primary_checkout(self):
        _, path = self.detached_task(1)
        self.git("checkout", "--quiet", "--detach", "HEAD")
        self.workspaces[-1]["terminalCwds"] = [str(self.repo)]
        result = self.run_script("clean-up", 1, repo=self.repo)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("detached primary checkout cannot be cleaned up", result["detail"])
        self.assertTrue(self.repo.exists() and path.exists())
        # A chip-only primary workspace must not fall back to another worktree
        # that has the PR branch checked out.
        other = self.root / "other"
        self.git("worktree", "add", "--quiet", str(other), self.prs[-1]["headRefName"])
        self.workspaces[-1]["terminalCwds"] = []
        result = self.run_script("clean-up", 1, repo=self.repo)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("detached primary checkout cannot be cleaned up", result["detail"])
        self.assertTrue(self.repo.exists() and path.exists() and other.exists())
        self.assertEqual(self.actions(), [])

    def test_cleanup_detached_worktree_keeps_a_branch_used_by_another_open_pr(self):
        branch, path = self.detached_task(1)
        other = dict(self.prs[-1], number=2, state="OPEN", url="https://github.com/test/repo/pull/2")
        self.prs.append(other)
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("another open PR uses it (#2)", result["detail"])
        self.assertFalse(path.exists())
        self.assertEqual(self.git("rev-parse", branch), self.prs[0]["headRefOid"])
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_detached_worktree_keeps_the_default_branch(self):
        _, path = self.detached_task(1)
        self.prs[-1]["headRefName"] = "main"
        self.git("checkout", "--quiet", "--detach", "HEAD")
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("repository's default branch", result["detail"])
        self.assertFalse(path.exists())
        self.assertNotEqual(self.git("branch", "--list", "main"), "")
        self.assertTrue(self.remote_has("main"))

    def test_cleanup_detached_worktree_keeps_branches_when_open_pr_lookup_fails(self):
        branch, path = self.detached_task(1)
        self.extra_state["fail_pr_list"] = True
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("could not verify other open PRs", result["detail"])
        self.assertFalse(path.exists())
        self.assertNotEqual(self.git("branch", "--list", branch), "")
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_detached_worktree_keeps_branches_when_open_pr_response_is_invalid(self):
        invalid_responses = [{}, ["invalid"], [{}], [{"number": 2, "isCrossRepository": False}],
                             [{"number": 2, "isCrossRepository": None, "headRefName": "task-1"}]]
        for number, response in enumerate(invalid_responses, start=1):
            with self.subTest(response=response):
                branch, path = self.detached_task(number)
                self.extra_state["pr_list_response"] = response
                result = self.run_script("clean-up", number)
                self.assertEqual(result["status"], "partial", result)
                self.assertIn("could not verify other open PRs", result["detail"])
                self.assertFalse(path.exists())
                self.assertNotEqual(self.git("branch", "--list", branch), "")
                self.assertTrue(self.remote_has(branch))

    def test_cleanup_detached_worktree_does_not_count_fork_prs_using_the_same_branch_name(self):
        branch, path = self.detached_task(1)
        self.prs.append(dict(self.prs[-1], number=2, state="OPEN", isCrossRepository=True))
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertFalse(path.exists())
        self.assertEqual(self.git("branch", "--list", branch), "")
        self.assertFalse(self.remote_has(branch))

    def test_cleanup_keeps_a_branch_when_git_cannot_enumerate_local_refs(self):
        branch, path = self.detached_task(1)
        real_git = subprocess.run(["which", "git"], check=True, capture_output=True, text=True).stdout.strip()
        wrapper = self.root / "bin" / "git"
        wrapper.write_text("#!/usr/bin/env python3\nimport os, sys\n"
                           "if sys.argv[1:2] == ['for-each-ref']:\n"
                           "    sys.exit('ref database is unreadable')\n"
                           f"os.execv({real_git!r}, [{real_git!r}, *sys.argv[1:]])\n")
        wrapper.chmod(0o755)
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("could not read it: ref database is unreadable", result["detail"])
        self.assertNotIn("local branch already absent", result["detail"])
        self.assertFalse(path.exists())
        self.assertNotEqual(self.git("branch", "--list", branch), "")
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_detached_worktree_requires_one_exact_pr_chip(self):
        _, path = self.detached_task(1)
        exact = self.workspaces[-1]["annotations"][0]
        invalid = [[], [dict(exact, url="https://github.com/test/repo/pull/9")],
                   [dict(exact, url="https://github.com/other/repo/pull/1")],
                   [dict(exact, url=exact["url"] + "/files")],
                   [dict(exact, url="https://example.invalid/" + exact["url"])],
                   [exact, exact]]
        for annotations in invalid:
            with self.subTest(annotations=annotations):
                self.workspaces[-1]["annotations"] = annotations
                result = self.run_script("clean-up", 1)
                self.assertEqual(result["status"], "skipped", result)
                self.assertIn("exact URL", result["detail"])
                self.assertTrue(path.exists())
        self.assertEqual(self.actions(), [])

    def test_cleanup_detached_worktree_refuses_ambiguous_chip_matches(self):
        _, path = self.detached_task(1)
        self.workspaces.append(dict(self.workspaces[-1], workspaceID=workspace_id(99),
                                    terminalCwds=[]))
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("several workspaces", result["detail"])
        self.assertTrue(path.exists())
        self.assertEqual(self.actions(), [])

    def test_cleanup_detached_worktree_refuses_wrong_head_or_local_changes(self):
        _, wrong = self.detached_task(1)
        self.commit(wrong, "release work after merge")
        _, dirty = self.detached_task(2)
        (dirty / "notes.txt").write_text("keep this work\n")
        self.assertIn("neither the PR head nor its merge commit", self.run_script("clean-up", 1)["detail"])
        self.assertIn("uncommitted changes", self.run_script("clean-up", 2)["detail"])
        self.assertTrue(wrong.exists() and dirty.exists())
        self.assertEqual(self.actions(), [])

    def test_cleanup_detached_worktree_rereads_the_exact_chip_before_closing(self):
        _, path = self.detached_task(1)
        self.extra_state["later_workspaces"] = [dict(self.workspaces[-1], annotations=[])]
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "stopped", result)
        self.assertIn("exact URL", result["detail"])
        self.assertTrue(path.exists())
        self.assertEqual(self.actions(), [])

    def test_cleanup_detached_worktree_pins_head_before_close_and_removal(self):
        for number, phase in ((1, "head_on_later_list"), (2, "head_on_close")):
            with self.subTest(phase=phase):
                _, path = self.detached_task(number, at_merge=False)
                # Both commits are eligible initially, but switching between
                # them after selection must stop cleanup.
                self.extra_state = {phase: {str(path): self.prs[-1]["mergeCommit"]["oid"]}}
                before_closes = len(self.closed())
                result = self.run_script("clean-up", number)
                self.assertEqual(result["status"], "stopped" if number == 1 else "partial", result)
                self.assertIn("selected cleanup HEAD", result["detail"])
                self.assertTrue(path.exists())
                self.assertEqual(len(self.closed()), before_closes + (number == 2))

    def test_cleanup_detached_worktree_keeps_a_branch_attached_at_the_same_head(self):
        branch, path = self.detached_task(1, at_merge=False)
        self.extra_state["branch_on_close"] = {str(path): branch}
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("now has a checked-out branch", result["detail"])
        self.assertTrue(path.exists())
        self.assertEqual(self.git("symbolic-ref", "--short", "HEAD", cwd=path), branch)
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_detached_worktree_keeps_branches_checked_out_elsewhere(self):
        branch, path = self.detached_task(1)
        other = self.root / "other"
        self.git("worktree", "add", "--quiet", str(other), branch)
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("checked out in", result["detail"])
        self.assertFalse(path.exists())
        self.assertTrue(other.exists())
        self.assertEqual(self.git("symbolic-ref", "--short", "HEAD", cwd=other), branch)
        self.assertEqual(self.git("rev-parse", branch), self.prs[-1]["headRefOid"])
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_detached_merge_keeps_local_branch_that_moved_to_merge_commit(self):
        branch, path = self.detached_task(1)
        merge_head = self.prs[-1]["mergeCommit"]["oid"]
        self.git("update-ref", f"refs/heads/{branch}", merge_head)
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("local branch kept", result["detail"])
        self.assertFalse(path.exists())
        self.assertEqual(self.git("rev-parse", branch), merge_head)
        self.assertFalse(self.remote_has(branch))

    def test_merge_and_close_do_not_use_detached_cleanup_eligibility(self):
        for number, action, state in ((1, "merge", "OPEN"), (2, "merge", "MERGED"),
                                      (3, "close", "OPEN"), (4, "close", "CLOSED")):
            with self.subTest(action=action, state=state):
                branch, path = self.detached_task(number, state=state)
                self.git("branch", "-D", branch)
                result = self.run_script(action, number)
                self.assertEqual(result["status"], "refused" if action == "merge" else "skipped", result)
                self.assertIn("no worktree has the PR's branch", result["detail"])
                self.assertTrue(path.exists())
        self.assertEqual(self.actions(), [])

    def test_cleanup_refuses_an_unmerged_pr_or_a_worktree_with_local_work(self):
        _, open_pr = self.task(1, state="OPEN")
        _, dirty = self.task(2)
        (dirty / "notes.txt").write_text("unsaved\n")
        _, ahead = self.task(3)
        self.commit(ahead, "local only")
        self.assertIn("has not merged", self.run_script("clean-up", 1)["detail"])
        self.assertIn("uncommitted", self.run_script("clean-up", 2)["detail"])
        self.assertIn("ahead", self.run_script("clean-up", 3)["detail"])
        self.assertTrue(open_pr.exists() and dirty.exists() and ahead.exists())
        self.assertEqual(self.actions(), [])

    def test_cleanup_reports_the_sessions_and_commands_it_ended(self):
        _, path = self.task(1, session=True, busy=True)
        self.workspaces[-1]["activeSessions"].append({"sessionID": "s2", "agent": "codex", "panelID": "p2"})
        result = self.run_script("clean-up", 1)
        self.assertIn("ending 2 agent sessions (1 claude, 1 codex) and 1 terminal running a command, "
                      "counting agent terminals", result["detail"])
        self.assertFalse(path.exists())

    def test_cleanup_keeps_a_worktree_a_closed_session_dirtied(self):
        branch, path = self.task(1, session=True)
        self.extra_state["dirty_on_close"] = {workspace_id(1): str(path)}
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("worktree kept", result["detail"])
        self.assertTrue((path / "last-write.txt").exists())
        self.assertNotEqual(self.git("branch", "--list", branch), "")
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_rereads_the_workspace_before_closing_it(self):
        _, path = self.task(1)
        self.extra_state["later_workspaces"] = [dict(self.workspaces[-1], unsavedDocumentCount=1)]
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "stopped", result)
        self.assertIn("unsaved document", result["detail"])
        self.assertTrue(path.exists())
        self.assertEqual(self.closed(), [])

    def test_cleanup_keeps_everything_when_new_work_starts_before_the_close(self):
        branch, path = self.task(1)
        self.extra_state["undone_at_close"] = [workspace_id(1)]
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "stopped", result)
        self.assertIn("no longer marked done", result["detail"])
        self.assertIn("requireDone=true", self.closed()[0])
        self.assertTrue(path.exists())
        self.assertNotEqual(self.git("branch", "--list", branch), "")

    def test_cleanup_needs_the_named_workspace_still_marked_done(self):
        _, path = self.task(1, done=False)
        self.assertIn("no longer marked done", self.run_script("clean-up", 1)["detail"])
        self.workspaces[-1]["done"] = True
        result = self.run_script("clean-up", 1, workspace=workspace_id(99))
        self.assertIn("matching workspace is not", result["detail"])
        self.extra_state["later_workspaces"] = [dict(self.workspaces[-1], done=False)]
        self.assertIn("no longer marked done", self.run_script("clean-up", 1)["detail"])
        self.assertTrue(path.exists())
        self.assertEqual(self.closed(), [])

    def test_cleanup_skips_unsafe_workspaces(self):
        _, unsaved = self.task(1)
        self.workspaces[-1]["unsavedDocumentCount"] = 1
        _, shared = self.task(2)
        self.workspaces[-1]["terminalCwds"].append(str(self.repo))
        _, chipped = self.task(3)
        self.workspaces[-1]["annotations"] = [
            {"key": "github-pr", "text": "PR #9", "url": "https://github.com/test/repo/pull/9/files"}]
        _, other_repo = self.task(6)
        self.workspaces[-1]["annotations"] = [
            {"key": "github-pr", "text": "PR #6", "url": "https://github.com/other/repo/pull/6"}]
        _, locked = self.task(4)
        self.git("worktree", "lock", str(locked))
        _, ambiguous = self.task(5)
        self.workspaces.append(dict(self.workspaces[-1], workspaceID=workspace_id(55)))
        expected = {1: "unsaved document", 2: "another worktree", 3: "different PR", 4: "locked",
                    5: "several workspaces", 6: "different PR"}
        for number, reason in expected.items():
            result = self.run_script("clean-up", number)
            self.assertEqual(result["status"], "skipped", result)
            self.assertIn(reason, result["detail"])
        self.assertTrue(all(p.exists() for p in (unsaved, shared, chipped, locked, ambiguous, other_repo)))
        self.assertEqual(self.closed(), [])

    def test_cleanup_refuses_a_partial_workspace_list(self):
        _, path = self.task(1)
        self.extra_state["scoped"] = True
        self.assertIn("full Toastty workspace list", self.run_script("clean-up", 1)["detail"])
        env = {k: v for k, v in self.env.items() if k != "TOASTTY_CLI_PATH"}
        self.assertIn("TOASTTY_CLI_PATH", self.run_script("clean-up", 1, env=env)["detail"])
        self.assertTrue(path.exists())

    def test_cleanup_exits_with_an_error_when_toastty_does_not_answer_the_workspace_list(self):
        # Clean-up changed nothing yet, so it exits with an error and Toastty
        # runs it again; first read or the reread just before the close.
        for unanswered in (0, 1):
            with self.subTest(unanswered=unanswered):
                self.log.unlink(missing_ok=True)
                branch, path = self.task(unanswered + 1)
                self.extra_state["unanswered_lists"] = [unanswered]
                error = self.run_script("clean-up", unanswered + 1, expect_error=True)
                self.assertIn("could not read the full Toastty workspace list: read() timed out waiting for Toastty",
                              error)
                self.assertTrue(path.exists())
                self.assertNotEqual(self.git("branch", "--list", branch), "")
                self.assertEqual(self.closed(), [])
        # Toastty answers again: the same clean-up passes.
        self.extra_state["unanswered_lists"] = []
        self.assertEqual(self.run_script("clean-up", 1)["status"], "cleaned")

    def test_close_without_merging_still_reports_an_unanswered_workspace_list(self):
        # Close is the user's one-time action, so it still reports, and after
        # the PR closed it says so.
        _, path = self.task(1, state="OPEN")
        self.extra_state["unanswered_lists"] = [0]
        result = self.run_script("close", 1)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("could not read the full Toastty workspace list", result["detail"])
        self.assertEqual(self.gh_state(1)["state"], "OPEN")
        self.log.unlink()
        self.extra_state["unanswered_lists"] = [1]
        result = self.run_script("close", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("closed PR #1", result["detail"])
        self.assertIn("workspace kept", result["detail"])
        self.assertTrue(path.exists())

    def test_cleanup_matches_a_workspace_through_a_path_alias(self):
        _, path = self.task(1)
        alias = self.root / "alias"
        alias.symlink_to(path)
        self.workspaces[-1]["terminalCwds"] = [str(alias)]
        self.assertEqual(self.run_script("clean-up", 1)["status"], "cleaned")
        self.assertFalse(path.exists())

    def test_cleanup_keeps_a_remote_branch_recreated_at_another_commit(self):
        branch, _ = self.task(1)
        other = self.root / "other"
        self.git("worktree", "add", "-q", "--detach", str(other), "main")
        replacement = self.commit(other, "reused name")
        self.git("push", "-q", "-f", "origin", f"{replacement}:refs/heads/{branch}")
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("remote branch kept", result["detail"])
        self.assertEqual(self.git("ls-remote", "--heads", "origin", branch).split()[0], replacement)

    def test_cleanup_with_an_unreachable_origin_is_partial(self):
        branch, path = self.task(1)
        # Origin still names test/repo, but Git cannot reach it.
        github_url = "https://github.com/test/repo.git"
        self.git("config", "--unset", f"url.{self.origin}.insteadOf")
        self.git("config", f"url.{self.root / 'missing.git'}.insteadOf", github_url)
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("could not query origin", result["detail"])
        self.assertFalse(path.exists())
        self.git("config", "--unset", f"url.{self.root / 'missing.git'}.insteadOf")
        self.git("config", f"url.{self.origin}.insteadOf", github_url)
        self.assertTrue(self.remote_has(branch))

    def test_cleanup_runs_from_the_worktree_being_removed(self):
        branch, path = self.task(1)
        result = self.run_script("clean-up", 1, repo=path)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertFalse(path.exists())
        self.assertEqual(self.git("branch", "--list", branch), "")

    # MARK: - Close

    def test_close_closes_the_pr_then_cleans_up_but_keeps_the_remote_branch(self):
        branch, path = self.task(1, state="OPEN", session=True, done=False)
        result = self.run_script("close", 1)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertIn("closed PR #1", result["detail"])
        self.assertIn("kept the branch on GitHub", result["detail"])
        actions = self.actions()
        self.assertEqual(actions[0], "gh pr close 1 --repo test/repo")
        self.assertIn("workspace.close", actions[1])
        self.assertFalse(path.exists())
        self.assertEqual(self.git("branch", "--list", branch), "")
        self.assertTrue(self.remote_has(branch))

    def test_close_changes_nothing_when_work_exists_only_locally(self):
        _, dirty = self.task(1, state="OPEN")
        (dirty / "notes.txt").write_text("unsaved\n")
        _, ahead = self.task(2, state="OPEN")
        self.commit(ahead, "local only")
        for number in (1, 2):
            self.assertEqual(self.run_script("close", number)["status"], "skipped")
        self.assertEqual(self.actions(), [])
        self.assertTrue(dirty.exists() and ahead.exists())

    def test_close_checks_the_workspace_before_closing_the_pr(self):
        _, path = self.task(1, state="OPEN")
        self.workspaces[-1]["unsavedDocumentCount"] = 1
        self.assertIn("unsaved document changes", self.run_script("close", 1)["detail"])
        self.workspaces[-1]["unsavedDocumentCount"] = 0
        result = self.run_script("close", 1, workspace=workspace_id(99))
        self.assertIn("matching workspace is not", result["detail"])
        self.assertEqual(self.actions(), [])
        self.assertTrue(path.exists())

    def test_close_keeps_a_workspace_that_changed_while_the_pr_closed(self):
        _, path = self.task(1, state="OPEN")
        self.extra_state["after_pr_close"] = [dict(self.workspaces[-1], unsavedDocumentCount=1)]
        result = self.run_script("close", 1)
        self.assertEqual(result["status"], "partial", result)
        self.assertIn("closed PR #1", result["detail"])
        self.assertIn("unsaved document changes; workspace kept", result["detail"])
        self.assertEqual(self.closed(), [])
        self.assertTrue(path.exists())

    def test_a_fork_checkout_with_an_upstream_remote_acts_on_the_prs_repository(self):
        # A fork's checkout: origin is the fork, which has the PRs, and upstream is
        # the parent. Left to guess, gh prefers upstream and finds no such PR there.
        self.git("remote", "add", "upstream", "https://github.com/upstream-org/repo.git")
        _, merged_path = self.task(1, state="OPEN")
        head = self.prs[-1]["headRefOid"]
        self.prs[-1].update(isDraft=True, mergeStateStatus="UNKNOWN")
        waiting = self.run_script("merge", 1)
        self.assertEqual(waiting["status"], "waiting", waiting)
        self.prs[-1].update(isDraft=False, mergeStateStatus="CLEAN")
        self.assertEqual(self.run_script("merge", 1, head=head)["status"], "merged")
        self.prs[-1]["state"] = "MERGED"
        self.assertEqual(self.run_script("clean-up", 1)["status"], "cleaned")
        _, closed_path = self.task(2, state="OPEN")
        self.assertEqual(self.run_script("close", 2)["status"], "cleaned")
        _, detached_path = self.detached_task(3)
        self.assertEqual(self.run_script("clean-up", 3)["status"], "cleaned")

        self.assertEqual(self.actions(), [
            "gh pr ready 1 --repo test/repo", self.merge_call(1, head),
            f"--json action run workspace.close --workspace {workspace_id(1)} requireDone=true",
            "gh pr close 2 --repo test/repo", f"--json action run workspace.close --workspace {workspace_id(2)}",
            f"--json action run workspace.close --workspace {workspace_id(3)} requireDone=true"])
        calls = [line.split(" ", 1) for line in self.gh_targets.read_text().splitlines()]
        self.assertEqual({call for _, call in calls},
                         {"repo view", "pr view", "pr ready", "api --method", "pr close", "pr list"})
        self.assertEqual({repo for repo, _ in calls}, {"test/repo"})
        self.assertFalse(any(p.exists() for p in (merged_path, closed_path, detached_path)))
        self.assertFalse(self.remote_has("task-1"))
        self.assertTrue(self.remote_has("task-2"))

    def test_refuses_when_origin_is_not_the_prs_repository(self):
        # The checkout's origin is the parent; the PR is in the fork. The script
        # fetches and deletes branches on origin, so it must not act.
        _, path = self.task(1)
        self.git("remote", "set-url", "origin", "git@github.com:upstream-org/repo.git")
        result = self.run_script("clean-up", 1)
        self.assertEqual(result["status"], "skipped", result)
        self.assertIn("the checkout's origin is upstream-org/repo", result["detail"])
        self.assertEqual(self.actions(), [])
        self.assertTrue(path.exists())

    def test_close_refuses_a_pr_url_from_another_repository(self):
        _, path = self.task(1, state="OPEN")
        result = self.run_script("close", 1, url="https://github.com/other/repo/pull/1")
        self.assertEqual(result["status"], "skipped")
        self.assertIn("is not this repository's PR #1", result["detail"])
        self.assertEqual(self.actions(), [])
        self.assertTrue(path.exists())

    def test_close_keeps_the_local_branch_when_github_lost_it(self):
        branch, path = self.task(1, state="CLOSED")
        self.git("push", "-q", "origin", "--delete", branch)
        result = self.run_script("close", 1)
        self.assertEqual(result["status"], "skipped")
        self.assertIn("only copy of the work", result["detail"])
        self.assertEqual(self.actions(), [])
        self.assertTrue(path.exists())
        self.assertNotEqual(self.git("branch", "--list", branch), "")

    def test_close_stops_when_gh_cannot_close_the_pr(self):
        _, path = self.task(1, state="OPEN")
        self.extra_state["fail_pr_close"] = True
        result = self.run_script("close", 1)
        self.assertEqual(result["status"], "stopped")
        self.assertIn("could not close PR #1", result["detail"])
        self.assertEqual(self.closed(), [])
        self.assertTrue(path.exists())

    def test_close_refuses_a_merged_pr_and_cleans_up_an_already_closed_one(self):
        _, merged = self.task(1)
        self.assertIn("has merged", self.run_script("close", 1)["detail"])
        self.assertTrue(merged.exists())
        branch, closed = self.task(2, state="CLOSED")
        result = self.run_script("close", 2)
        self.assertEqual(result["status"], "cleaned", result)
        self.assertNotIn("closed PR", result["detail"])
        self.assertFalse(closed.exists())
        self.assertTrue(self.remote_has(branch))
        self.assertFalse(any(line.startswith("gh pr close") for line in self.actions()))


if __name__ == "__main__":
    unittest.main()
