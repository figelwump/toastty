#!/usr/bin/env python3
"""Merge, clean up, or close one task pull request for a Toastty subspace.

Usage: workspace-pull-request.py ACTION --pr NUMBER --pr-url URL --workspace ID --repo PATH [--head SHA --base BRANCH]
       [--expect-head SHA] [--allow-failing-checks] [--worktree PATH --worktree-branch BRANCH]

Toastty runs this for a subspace's Merge button; it is not a user command.
ACTION is one of:

  merge     Merges the PR at exactly the accepted commit, or reports "waiting" while
            checks are running or GitHub still blocks the merge, for example on a
            required review. It merges through GitHub's merge API with that commit,
            so it never turns on auto-merge or joins a merge queue, and it refuses
            a PR that already has auto-merge on: GitHub would also merge commits
            pushed later. Toastty runs it again with --head until it merges.
            A check that has stayed queued for over an hour without starting
            does not hold the merge; the "merged" detail names it.
            Without --head, the accepted commit is the clicked checkout's HEAD,
            read first; the checkout must be the PR's worktree, clean at that
            commit, and the PR head must be that commit. The PR's worktree is
            the one on the PR's branch. When no worktree is on it, --worktree
            and --worktree-branch from the task record name it: the task's
            worktree on a local branch with another name. With --head, the PR head
            must still be that commit, its base must match --base, the clicked
            checkout must still be at that commit (uncommitted changes do not
            count), and the workspace must still be marked
            done, which is how the user cancels a waiting merge. --expect-head,
            without --head, also requires the checkout's HEAD to be that commit:
            the version a merge skill checked. It merges into the PR's current
            base branch, including a feature branch. It refuses, changing nothing,
            if the PR has conflicts, failing checks, or a branch GitHub requires
            to be updated. --allow-failing-checks, which Merge Without Checks
            passes, lets failing checks through when GitHub does not require
            them: GitHub's merge state then decides, and a failing check that
            GitHub requires still refuses. It does not read the PR's
            description: a merge skill, or the user, judges what it asks. A draft
            is marked ready first. The merge method is the first one the
            repository allows: merge commit, squash, then rebase.
  clean-up  After the PR merged: closes the workspace, removes the worktree, and
            deletes the local and remote branch. The workspace must be marked done.
            With --worktree and --worktree-branch from the task record, an
            already-removed worktree is skipped. Recovery needs one exact PR
            chip and refuses existing paths or remaining Git registrations.
            When the recorded worktree is on a different branch from the PR,
            both remote branches and the local PR branch stay. The local task
            branch is removed only if its tip is still on origin.
            Without --worktree, if no worktree has the PR's branch, closes
            only an idle workspace with one exact PR URL chip and keeps all
            branches.
            A detached task checkout must have one exact PR URL chip and be at
            the PR head or GitHub's merge commit. Merge and close still require
            the PR branch at its head.
  close     Closes the PR without merging, then cleans up as above, except that the
            workspace need not be done and the remote branch is kept so the PR can
            be reopened. The remote branch must be at the PR head before anything
            changes, so no work exists only locally.

--pr-url must be the PR's URL. Every gh call names the repository in that URL,
so gh never guesses it from the checkout's remotes (it prefers a remote named
upstream, which in a fork's checkout is the parent). The checkout's origin remote
must be that repository too: the script fetches, compares, and deletes branches
there. Otherwise, or for a number from another repository, it refuses.
--expect-absent-worktree, with clean-up, permits only workspace closure after
the worktree is gone; it adds a refusal if a checkout is found by branch name.
--workspace is the one Toastty workspace clean-up and close may close. They skip,
changing nothing, when that workspace is not the one whose terminals are in the
worktree (or whose github-pr chip names the PR), when it has unsaved documents,
a terminal in another worktree, or another PR's chip, or when the worktree is
locked or holds another registered worktree. With --worktree, a terminal in another worktree does not stop clean-up:
the task record names the workspace, and the close ends that terminal too.
They reread the workspace just before closing it, recheck the worktree just
before removing it, and delete each branch only at the commit checked for
removal. Closing a workspace ends its agent sessions and terminal commands.

Needs `git` and an authenticated `gh`. clean-up and close also need
TOASTTY_CLI_PATH pointing at a Toastty with `workspace.list`. Git commands run in
the repository's main checkout, so a worktree being removed is never the current
directory.

Prints one JSON object, {"status": ..., "detail": ...}. merge reports "merged",
"waiting" (nothing changed yet; run again with --head), "refused" (nothing
changed), or "failed", and adds "head", the accepted commit. clean-up
and close report "cleaned", "partial" (some changes made and something kept),
"stopped" (a step failed before any change), or "skipped" (nothing changed).
clean-up exits with an error, before any change, when Toastty does not answer
the workspace list query, so that Toastty can run it again.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from collections import Counter
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

PR_FIELDS = (
    "number,state,isDraft,headRefName,headRefOid,baseRefName,isCrossRepository,"
    "mergeable,mergeStateStatus,statusCheckRollup,url,mergeCommit,autoMergeRequest"
)
# The order to pick a merge method in, among the ones the repository allows.
MERGE_METHODS = (("mergeCommitAllowed", "merge"), ("squashMergeAllowed", "squash"),
                 ("rebaseMergeAllowed", "rebase"))
# GitHub computes these after branch protection: CLEAN means required checks are
# met and nothing blocks the merge; HAS_HOOKS is CLEAN with pre-receive hooks.
MERGEABLE_STATES = ("CLEAN", "HAS_HOOKS", "UNSTABLE")
# A check run still queued after this long has no runner that will start it,
# such as a fork's copy of an upstream workflow for a runner only upstream has
# (GitHub cancels it after 24 hours). It no longer holds the merge. A required
# check still does: GitHub then reports the merge state BLOCKED. Toastty's
# Merge button uses the same limit (PullRequestStateCache.queuedCheckLimit).
QUEUED_CHECK_LIMIT = timedelta(hours=1)
# Closing a workspace sends SIGHUP to its terminals without waiting for them to
# exit. When it ended live work, wait this long before rechecking the worktree so
# a final write from a dying command shows up as uncommitted changes.
CLOSE_GRACE_SECONDS = 2.0
PR_URL = re.compile(r"github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)", re.IGNORECASE)
# owner/name at the end of a remote URL: https://host/owner/name.git, git@host:owner/name.
REMOTE_SLUG = re.compile(r"[:/]([\w.-]+/[\w.-]+?)(?:\.git)?/?$")


class Refusal(Exception):
    """A check failed before any change; the message says which."""


class WorkspaceListUnavailable(Refusal):
    """Toastty did not answer the workspace list query, for example while its main
    thread was busy. This can pass by itself: clean-up exits with an error before its
    first change, so that Toastty runs it again later."""


def run(args: list[str], cwd: str | None = None, check: bool = True) -> str:
    result = subprocess.run(args, cwd=cwd, capture_output=True, text=True)
    if check and result.returncode != 0:
        sys.exit(f"workspace-pull-request: {' '.join(args[:3])} failed: {result.stderr.strip()}")
    return result.stdout


def succeeds(args: list[str], cwd: str | None = None) -> tuple[bool, str]:
    result = subprocess.run(args, cwd=cwd, capture_output=True, text=True)
    return result.returncode == 0, (result.stdout or result.stderr).strip()


def gh_pr(repo_slug: str, *args: str) -> list[str]:
    """A `gh pr` command for the PR's repository, not the one gh would guess."""
    return ["gh", "pr", *args, "--repo", repo_slug]


@dataclass
class Worktree:
    path: str
    branch: str | None
    head: str
    locked: bool = False


@dataclass
class Workspace:
    workspace_id: str
    title: str
    cwds: list[str]
    chips: list[dict]
    session_agents: list[str]
    busy_terminals: int
    unsaved_documents: int
    done: bool

    @property
    def label(self) -> str:
        return f"{self.title} ({self.workspace_id[:8]})"

    def ended_by_close(self) -> str | None:
        """Describes the agent sessions and busy terminals that closing ends. An
        agent's own terminal usually counts as busy too, so the counts overlap."""
        parts: list[str] = []
        if self.session_agents:
            count = len(self.session_agents)
            kinds = ", ".join(f"{n} {agent}" for agent, n in sorted(Counter(self.session_agents).items()))
            parts.append(f"{count} agent session{'s' if count > 1 else ''} ({kinds})")
        if self.busy_terminals:
            busy = f"{self.busy_terminals} terminal{'s' if self.busy_terminals > 1 else ''} running a command"
            parts.append(busy + (", counting agent terminals" if self.session_agents else ""))
        return " and ".join(parts) or None


@dataclass
class Context:
    repo: str
    repo_slug: str
    default_branch: str
    repo_info: dict
    pr: dict
    worktree: Worktree | None
    other_worktrees: list[str]
    workspace_id: str
    # The --repo directory: the clicked workspace's checkout.
    checkout: str
    # The checkout's HEAD, read before any network call, for a merge click.
    clicked_head: str | None = None
    # For a merge click: the commit the caller checked, which HEAD must be.
    expected_head: str | None = None
    # Merge Without Checks: failing checks that GitHub does not require do
    # not refuse the merge.
    allow_failing_checks: bool = False
    # The release's pending managed merge supplies acceptance without a Done mark.
    release_preparation_url: str | None = None
    # The task record's path, which may already have been removed externally.
    expected_worktree_path: str | None = None
    expected_worktree_branch: str | None = None
    # The task record's branch when the recorded worktree has since moved onto
    # the PR's own branch: cleanup then runs as for the PR's branch and also
    # deletes this local branch when origin has its commit.
    recorded_task_branch: str | None = None

    @property
    def different_task_branch(self) -> bool:
        return self.expected_worktree_branch is not None and self.expected_worktree_branch != self.pr["headRefName"]

    @property
    def needs_exact_pr_link(self) -> bool:
        return self.different_task_branch or self.worktree is None or self.worktree.branch is None


def real(path: str) -> str:
    """Canonical path, so /var and /private/var style aliases compare equal."""
    return os.path.realpath(path)


def inside(path: str, directory: str) -> bool:
    return path == directory or path.startswith(directory.rstrip("/") + "/")


def main_checkout(checkout: str) -> str:
    """The repository's main worktree, or `checkout` itself for a bare repository."""
    first = run(["git", "worktree", "list", "--porcelain"], cwd=checkout).split("\n\n")[0]
    entry = dict(line.partition(" ")[::2] for line in first.splitlines())
    if "bare" in entry or "worktree" not in entry:
        return checkout
    return real(entry["worktree"])


def list_worktrees(repo: str, include_prunable: bool = False) -> list[Worktree]:
    worktrees: list[Worktree] = []
    entry: dict[str, str] = {}
    for line in run(["git", "worktree", "list", "--porcelain"], cwd=repo).splitlines() + [""]:
        if not line:
            if "worktree" in entry and (include_prunable or "prunable" not in entry):
                branch = entry.get("branch", "").removeprefix("refs/heads/") or None
                worktrees.append(Worktree(real(entry["worktree"]), branch, entry.get("HEAD", ""),
                                          "locked" in entry))
            entry = {}
            continue
        key, _, value = line.partition(" ")
        entry[key] = value
    return worktrees


def worktree_problem(worktree: Worktree, pr_head: str, head_label: str = "PR head") -> str | None:
    """Rereads the worktree; returns why it is not clean at the pinned commit."""
    ok, head = succeeds(["git", "rev-parse", "HEAD"], cwd=worktree.path)
    if not ok:
        return f"could not read the worktree HEAD: {head}"
    if head != pr_head:
        counts = run(["git", "rev-list", "--left-right", "--count", f"HEAD...{pr_head}"],
                     cwd=worktree.path, check=False).split()
        if len(counts) == 2:
            return f"the worktree is {counts[0]} commits ahead and {counts[1]} behind the {head_label} {pr_head[:8]}"
        return f"the worktree HEAD {head[:8]} is not the {head_label} {pr_head[:8]}"
    if worktree.branch is None:
        # A branch attached at the same commit is also a changed selection.
        result = subprocess.run(["git", "symbolic-ref", "--quiet", "HEAD"], cwd=worktree.path,
                                capture_output=True, text=True)
        if result.returncode == 0:
            return "the selected detached worktree now has a checked-out branch"
        if result.returncode != 1:
            return f"could not read the detached worktree state: {result.stderr.strip()}"
    result = subprocess.run(["git", "status", "--porcelain"], cwd=worktree.path, capture_output=True, text=True)
    if result.returncode != 0:
        return f"could not read the worktree status: {result.stderr.strip()}"
    if result.stdout.strip():
        return "the worktree has uncommitted changes"
    return None


def check_label(check: dict) -> str:
    """The check's name as GitHub shows it: "workflow / job" for an Actions job."""
    name = check.get("name") or check.get("context") or "?"
    workflow = check.get("workflowName")
    return f"{workflow} / {name}" if workflow and workflow != name else name


def queued_seconds(check: dict, now: datetime) -> float | None:
    """How long a check run has stayed queued without starting, or None when it
    is not queued or GitHub gave no time. GitHub sets startedAt when it creates
    the check run, and an Actions job's check run is created only once the jobs
    it needs have finished, so this is the time it has waited for a runner."""
    started = check.get("startedAt") or ""
    # gh writes a missing time as Go's zero time.
    if (check.get("status") or "").upper() != "QUEUED" or started.startswith("0001-01-01"):
        return None
    try:
        created = datetime.fromisoformat(started.replace("Z", "+00:00"))
    except ValueError:
        return None
    if created.tzinfo is None:
        return None
    return (now - created).total_seconds()


def check_summary(pr: dict) -> tuple[list[str], list[str], list[str]]:
    """The names of failing checks, of checks still running, and of checks that
    have stayed queued without starting for longer than QUEUED_CHECK_LIMIT."""
    now = datetime.now(timezone.utc)
    failing: list[str] = []
    pending: list[str] = []
    not_started: list[str] = []
    for check in pr.get("statusCheckRollup") or []:
        name = check_label(check)
        conclusion = (check.get("conclusion") or check.get("state") or "").upper()
        status = (check.get("status") or "").upper()
        if (status and status != "COMPLETED") or not conclusion or conclusion in ("PENDING", "EXPECTED"):
            waited = queued_seconds(check, now)
            if waited is not None and waited > QUEUED_CHECK_LIMIT.total_seconds():
                age = f"{round(waited / 3600)} h" if waited >= 90 * 60 else f"{round(waited / 60)} min"
                not_started.append(f"{name} (queued {age} without starting)")
            else:
                pending.append(name)
        elif conclusion not in ("SUCCESS", "NEUTRAL", "SKIPPED"):
            failing.append(name)
    return failing, pending, not_started


def refresh_merge_state(ctx: Context) -> None:
    """`gh` reports UNKNOWN until GitHub computes mergeability, which a request
    triggers; ask once more if it is still computing."""
    for _ in range(2):
        if ctx.pr.get("mergeStateStatus") != "UNKNOWN":
            return
        view = run(gh_pr(ctx.repo_slug, "view", str(ctx.pr["number"]), "--json",
                         "mergeable,mergeStateStatus,baseRefName"), cwd=ctx.repo, check=False)
        ctx.pr.update(json.loads(view or "{}"))


# MARK: - Merge

def check_target_branch(actual: str | None, accepted: str) -> None:
    if actual != accepted:
        raise Refusal(f"the target branch changed after the merge was accepted: it is now {actual}, "
                      f"not {accepted}; check the pull request, then merge again")


def merge(ctx: Context, accepted: str | None, accepted_base: str | None) -> tuple[str, str, str]:
    """Returns the status, a description, and the accepted commit."""
    pr, number = ctx.pr, ctx.pr["number"]
    if accepted is not None:
        if not accepted_base:
            raise Refusal("the waiting merge has no accepted target branch; check the pull request, then merge again")
        check_target_branch(pr["baseRefName"], accepted_base)
    else:
        accepted_base = pr["baseRefName"]
    if accepted is None:
        # The click: what merges is the version in the clicked workspace, as
        # it was before this script fetched or asked GitHub anything.
        if ctx.worktree is None:
            raise Refusal(f"no worktree has the PR's branch {pr['headRefName']}")
        if not inside(ctx.checkout, ctx.worktree.path):
            # The annotation could name another task's PR.
            raise Refusal(f"this workspace's checkout is not the worktree of PR #{number} ({ctx.worktree.path})")
        accepted = ctx.clicked_head
        if not accepted:
            raise Refusal("could not read the commit in this workspace's checkout")
        if ctx.expected_head and accepted != ctx.expected_head:
            raise Refusal(f"the checkout is at {accepted[:8]}, not the checked commit {ctx.expected_head[:8]}; "
                          "check the new commits, then merge again")
        problem = worktree_problem(ctx.worktree, accepted)
        if problem:
            raise Refusal(problem + "; the merge would not be the version in this workspace")
        if pr["headRefOid"] != accepted:
            raise Refusal(f"the PR head {pr['headRefOid'][:8]} is not the commit in this workspace "
                          f"{accepted[:8]}; the merge would not be the version in this workspace")

    if pr["headRefOid"] != accepted:
        raise Refusal(f"new commits were pushed after the merge was accepted: the PR head is now "
                      f"{pr['headRefOid'][:8]}, not {accepted[:8]}")
    if pr["state"] == "MERGED":
        return "merged", f"PR #{number} has merged", accepted
    if pr["state"] != "OPEN":
        raise Refusal(f"PR #{number} is closed")
    if pr.get("autoMergeRequest"):
        raise Refusal(f"auto-merge is on for PR #{number}, so GitHub would also merge commits pushed later; "
                      "turn it off on GitHub, then merge again")
    refresh_merge_state(ctx)
    check_target_branch(pr["baseRefName"], accepted_base)
    failing, pending, not_started = check_summary(pr)
    reasons: list[str] = []
    if pr.get("mergeable") == "CONFLICTING" or pr.get("mergeStateStatus") == "DIRTY":
        reasons.append("it has merge conflicts")
    if pr.get("mergeStateStatus") == "BEHIND":
        reasons.append(f"its branch is behind {pr['baseRefName']} and must be updated")
    if failing and not ctx.allow_failing_checks:
        reasons.append("failing checks: " + ", ".join(failing))
    if failing and ctx.allow_failing_checks and not pending and pr.get("mergeStateStatus") == "BLOCKED":
        # Every check has finished, so a wait would not end: a check that
        # failed is required, or a review is.
        reasons.append("GitHub blocks the merge: a check that failed is required, or a review is "
                       f"(failing checks: {', '.join(failing)})")
    if reasons:
        raise Refusal("; ".join(reasons))
    method = next((flag for key, flag in MERGE_METHODS if ctx.repo_info.get(key)), None)
    if method is None:
        raise Refusal("the repository allows no merge method")

    if pr["isDraft"]:
        if ctx.release_preparation_url:
            check_release_preparation(ctx)
        ok, output = succeeds(gh_pr(ctx.repo_slug, "ready", str(number)), cwd=ctx.repo)
        if not ok:
            return "failed", f"could not mark draft PR #{number} ready: {output}", accepted
        return "waiting", f"marked draft PR #{number} ready; waiting for GitHub to allow the merge", accepted
    if pending:
        return "waiting", "waiting for checks: " + ", ".join(pending), accepted
    if pr.get("mergeStateStatus") not in MERGEABLE_STATES:
        # BLOCKED with no check running: a required review or a required check
        # that has not reported. UNKNOWN: GitHub is still computing.
        state = (pr.get("mergeStateStatus") or "unknown").lower()
        stuck = f"; not started: {', '.join(not_started)}" if not_started else ""
        return "waiting", f"waiting for GitHub to allow the merge (merge state {state}){stuck}", accepted
    # Recheck after the other calls. The API locks the head SHA, but has no
    # equivalent target-branch condition, so the final request still has a race.
    current = json.loads(run(gh_pr(ctx.repo_slug, "view", str(number), "--json", "baseRefName"), cwd=ctx.repo))
    check_target_branch(current.get("baseRefName"), accepted_base)
    if ctx.release_preparation_url:
        check_release_preparation(ctx)
    if ctx.clicked_head is None:
        # A waiting merge, checked last before the merge call: the user may
        # have cancelled it by clearing the done mark since Toastty started
        # this run. Toastty keeps the mark through new agent work, so a commit
        # in the clicked checkout that is not pushed yet also ends the
        # acceptance.
        if not ctx.release_preparation_url:
            workspace = next((w for w in toastty_workspaces() if w.get("workspaceID") == ctx.workspace_id), None)
            if workspace is None or not workspace.get("done"):
                raise Refusal("the workspace is no longer marked done, so the merge was cancelled")
        ok, head = succeeds(["git", "rev-parse", "HEAD"], cwd=ctx.checkout)
        if not ok:
            raise Refusal(f"could not read the commit in this workspace's checkout: {head}")
        if head != accepted:
            raise Refusal(f"the checkout moved after the merge was accepted: it is at {head[:8]}, "
                          f"not {accepted[:8]}")
    # GitHub's merge API merges now or fails; unlike `gh pr merge`, it never
    # turns on auto-merge or adds the PR to a merge queue. `sha` makes GitHub
    # refuse if the head is no longer the accepted commit.
    ok, output = succeeds(["gh", "api", "--method", "PUT", f"repos/{ctx.repo_slug}/pulls/{number}/merge",
                           "-f", f"sha={accepted}", "-f", f"merge_method={method}"], cwd=ctx.repo)
    if not ok:
        return "failed", f"GitHub did not merge PR #{number}: {output}", accepted
    view_fields = "state,mergeCommit" if ctx.release_preparation_url else "state"
    view = json.loads(run(gh_pr(ctx.repo_slug, "view", str(number), "--json", view_fields), cwd=ctx.repo,
                          check=False) or "{}")
    if view.get("state") == "MERGED":
        pr["mergeCommit"] = view.get("mergeCommit")
        skipped = f"; did not wait for {', '.join(not_started)}" if not_started else ""
        return "merged", f"merged PR #{number}{skipped}", accepted
    return "failed", f"GitHub reported the merge, but PR #{number} is {view.get('state', 'unknown').lower()}", accepted


def check_release_preparation(ctx: Context) -> None:
    workspace = next((w for w in toastty_workspaces() if w.get("workspaceID") == ctx.workspace_id), None)
    if workspace is None or workspace.get("releaseMergePullRequestURL") != ctx.release_preparation_url:
        raise Refusal("the release task no longer authorizes this preparation pull request merge")
    ok, branch = succeeds(["git", "symbolic-ref", "--short", "HEAD"], cwd=ctx.checkout)
    if not ok or branch != ctx.pr["headRefName"]:
        raise Refusal("the release checkout is no longer on the preparation pull request branch")


# MARK: - Clean up and close

def toastty_workspaces() -> list[dict]:
    """The full workspace list; refuses when it is unavailable or partial."""
    cli = os.environ.get("TOASTTY_CLI_PATH")
    if not cli:
        raise Refusal("TOASTTY_CLI_PATH is not set")
    answer = subprocess.run([cli, "--json", "query", "run", "workspace.list"], capture_output=True, text=True)
    try:
        response = json.loads(answer.stdout)
    except json.JSONDecodeError:
        response = {}
    if not isinstance(response, dict) or not response.get("ok"):
        why = answer.stderr.strip().splitlines()[-1:] or [f"exit status {answer.returncode}"]
        raise WorkspaceListUnavailable(f"could not read the full Toastty workspace list: {why[0]}")
    result = response.get("result") or {}
    if result.get("callerIsScoped") is not False:
        raise Refusal("could not read the full Toastty workspace list")
    return result.get("workspaces", [])


def match_workspaces(workspaces: list[dict], ctx: Context) -> list[Workspace]:
    """Matches by a terminal inside the worktree, then by a github-pr chip whose URL
    names this PR. Returns every match at the first level that has any; more than
    one means the match is ambiguous."""
    def chips(workspace: dict) -> list[dict]:
        return [a for a in workspace.get("annotations", []) if a.get("key") == "github-pr"]

    pr_url = re.compile(rf"github\.com/{re.escape(ctx.repo_slug)}/pull/{ctx.pr['number']}/?$", re.IGNORECASE)
    levels = [lambda w: any(pr_url.search(a.get("url") or "") for a in chips(w))]
    if ctx.worktree is not None:
        levels.insert(0, lambda w: any(inside(real(cwd), ctx.worktree.path) for cwd in w.get("terminalCwds", [])))
    if ctx.needs_exact_pr_link:
        # A detached, absent, or different-branch worktree requires an exact PR chip below.
        # Count chip matches elsewhere too, rather than hiding ambiguity
        # behind a terminal match.
        expected_url = (ctx.pr.get("url") or "").rstrip("/").lower()
        def exact_match(workspace: dict) -> bool:
            has_terminal = ctx.worktree is not None and any(inside(real(cwd), ctx.worktree.path)
                               for cwd in workspace.get("terminalCwds", []))
            has_chip = any((chip.get("url") or "").rstrip("/").lower() == expected_url
                           for chip in chips(workspace))
            return has_terminal or has_chip
        levels = [exact_match]
    for matches in levels:
        found = [
            Workspace(w["workspaceID"], w.get("title", ""), [real(c) for c in w.get("terminalCwds", [])],
                      chips(w), [s.get("agent") or "unknown" for s in w.get("activeSessions", [])],
                      w.get("busyTerminalCount", 0), w.get("unsavedDocumentCount", 0), w.get("done", False))
            for w in workspaces if matches(w)
        ]
        if found:
            return found
    return []


def workspace_problem(ctx: Context, require_done: bool) -> tuple[Workspace | None, str | None]:
    """Rereads the workspaces; returns the one to close, or why it is not safe to."""
    candidates = match_workspaces(toastty_workspaces(), ctx)
    if len(candidates) > 1:
        return None, "several workspaces match (" + ", ".join(w.label for w in candidates) + ")"
    found = candidates[0] if candidates else None
    if found is None or found.workspace_id != ctx.workspace_id:
        return None, f"the matching workspace is not {ctx.workspace_id[:8]} (found {found.label if found else 'none'})"
    if ctx.needs_exact_pr_link:
        expected_url = (ctx.pr.get("url") or "").rstrip("/").lower()
        if (len(found.chips) != 1 or
                (found.chips[0].get("url") or "").rstrip("/").lower() != expected_url):
            return None, f"{found.label} needs exactly one github-pr chip with this PR's exact URL for cleanup"
    if require_done and not found.done:
        return None, f"{found.label} is no longer marked done"
    if found.unsaved_documents:
        return None, f"{found.label} has unsaved document changes"
    other_worktrees = ctx.other_worktrees
    if ctx.worktree is None:
        if ctx.expected_worktree_path is None and (found.session_agents or found.busy_terminals):
            return None, f"{found.label} still has agent sessions or running commands"
        # Reread on each check: a branch may have gained a checkout while
        # the workspace list was being queried. Without a recorded path,
        # require the branch to remain absent; recorded cleanup uses only
        # its exact path and checks other branch checkouts before deletion.
        worktrees = list_worktrees(ctx.repo)
        if ctx.expected_worktree_path is None and any(w.branch == ctx.pr["headRefName"] for w in worktrees):
            return None, "the PR's worktree reappeared; workspace kept"
        other_worktrees = [w.path for w in worktrees]
    # A task's recorded cleanup closes the task space that the task record
    # names. A terminal there in another checkout, such as the session the
    # task started in the project's main checkout, is part of the task: the
    # close ends it like any other terminal in the space and changes no
    # files. Without a recorded worktree, such a terminal can mean that the
    # workspace holds other work, so it stays.
    if ctx.expected_worktree_path is None and any(
            inside(cwd, other) for cwd in found.cwds for other in other_worktrees):
        return None, f"{found.label} also has a terminal in another worktree"
    for chip in found.chips:
        match = PR_URL.search(chip.get("url") or "")
        if match and (match.group(1).lower(), int(match.group(2))) != (ctx.repo_slug.lower(), ctx.pr["number"]):
            return None, f"{found.label} carries a chip for a different PR"
    return found, None


def clean_up_local_task_branch(ctx: Context, branch: str, head: str) -> str:
    """Keep a task branch unless its pinned commit can be recovered from origin."""
    if branch in (ctx.default_branch, ctx.pr["baseRefName"]):
        return f"kept local branch {branch}: it is a base branch"
    # Only count tracking refs whose tips are still advertised by origin.
    # A failed fetch or a deleted remote branch can leave stale local refs.
    remote_ok, remote = succeeds(["git", "ls-remote", "--heads", "origin"], cwd=ctx.repo)
    if not remote_ok:
        return f"kept local branch {branch}: could not verify origin"
    tips = {line.split()[0] for line in remote.splitlines() if line.strip()}
    if head not in tips:
        ok, containing = succeeds(["git", "for-each-ref", "--contains", head,
                                   "--format=%(objectname)", "refs/remotes/origin/"], cwd=ctx.repo)
        if not ok or tips.isdisjoint(containing.splitlines()):
            return f"kept local branch {branch}: the task's commit is not confirmed on origin"
    if any(w.branch == branch for w in list_worktrees(ctx.repo, include_prunable=True)):
        return f"kept local branch {branch}: another worktree uses it"
    ok, _ = succeeds(["git", "update-ref", "--no-deref", "-d", f"refs/heads/{branch}", head], cwd=ctx.repo)
    return f"deleted local branch {branch}" if ok else f"kept local branch {branch}: it changed or could not be deleted"


def clean_up(ctx: Context, close_pr: bool) -> tuple[str, str]:
    """Closes the workspace, removes the worktree, and deletes both branches. Every
    guard runs before the first change; a failure after one reports what was done.
    With close_pr, an open PR is closed first, the workspace need not be marked
    done, and the remote branch is kept so the PR can be reopened."""
    pr, number = ctx.pr, ctx.pr["number"]
    if close_pr and pr["state"] == "MERGED":
        raise Refusal(f"PR #{number} has merged; nothing to close")
    if not close_pr and pr["state"] != "MERGED":
        raise Refusal(f"PR #{number} has not merged")
    worktree = ctx.worktree
    if worktree is None and close_pr:
        raise Refusal(f"no worktree has the PR's branch {pr['headRefName']}")
    head, branch = pr["headRefOid"], pr["headRefName"]
    # A detached release checkout can be at the PR head or the commit GitHub
    # created while merging. Keep the selected commit fixed for every reread;
    # branch deletion below still compares only against the PR head.
    cleanup_head = head
    head_label = "PR head"
    if worktree is not None and ctx.different_task_branch:
        cleanup_head = worktree.head
        head_label = "selected task head"
    elif worktree is not None and worktree.branch is None:
        merge_head = (pr.get("mergeCommit") or {}).get("oid")
        if close_pr or worktree.head not in {head, merge_head}:
            raise Refusal("the detached worktree HEAD is neither the PR head nor its merge commit")
        cleanup_head = worktree.head
        head_label = "selected cleanup HEAD"
    workspace, problem = workspace_problem(ctx, require_done=not close_pr)
    if problem:
        raise Refusal(problem)
    if worktree is not None and worktree.locked:
        raise Refusal("the worktree is locked")

    def checkout_problem() -> str | None:
        if worktree is not None:
            if ctx.different_task_branch:
                if os.path.islink(ctx.expected_worktree_path) or real(ctx.expected_worktree_path) != worktree.path:
                    return "the recorded worktree path changed"
                current = next((w for w in list_worktrees(ctx.repo) if w.path == worktree.path), None)
                if current is None or current.branch != ctx.expected_worktree_branch:
                    return "the worktree is no longer registered on the recorded branch"
                if current.locked:
                    return "the worktree is locked"
            # Git status does not show a checkout in an ignored folder, and
            # removing the worktree would delete it with its files.
            nested = [w.path for w in list_worktrees(ctx.repo)
                      if w.path != worktree.path and inside(w.path, worktree.path)]
            if nested:
                return f"another worktree is inside it ({nested[0]})"
            return worktree_problem(worktree, cleanup_head, head_label)
        path = ctx.expected_worktree_path
        if path is None:
            return None
        if os.path.lexists(path):
            return "the recorded worktree path exists; it was kept"
        if any(w.path == real(path) for w in list_worktrees(ctx.repo, include_prunable=True)):
            return "the recorded worktree directory is absent but its Git registration remains; resolve that registration before retrying"
        return None

    problem = checkout_problem()
    if problem:
        raise Refusal(problem)
    if close_pr:
        # The local branch goes, so the work must survive on GitHub at exactly
        # this head; an already-closed PR may have lost its branch.
        ok, output = succeeds(["git", "ls-remote", "--heads", "origin", branch], cwd=ctx.repo)
        if not ok:
            raise Refusal(f"could not query origin: {output}")
        remote = output.split()
        if not remote or remote[0] != head:
            raise Refusal("the PR's branch on GitHub is missing or at another commit, "
                          "so the local branch is the only copy of the work")

    done: list[str] = []

    def stop(message: str) -> tuple[str, str]:
        if done:
            return "partial", "; ".join(done + [message])
        return "stopped", message

    if close_pr and pr["state"] == "OPEN":
        ok, output = succeeds(gh_pr(ctx.repo_slug, "close", str(number)), cwd=ctx.repo)
        if not ok:
            return stop(f"could not close PR #{number}: {output}")
        done.append(f"closed PR #{number}")
    # Reread the workspace just before closing it: sessions, documents, and
    # terminals may have changed while the PR was queried or closed.
    try:
        workspace, problem = workspace_problem(ctx, require_done=not close_pr)
    except Refusal as refusal:
        if isinstance(refusal, WorkspaceListUnavailable) and not done:
            raise
        problem = str(refusal)
    if problem:
        return stop(f"{problem}; workspace kept")
    problem = checkout_problem()
    if problem:
        return stop(f"{problem}; workspace kept")
    # requireDone makes Toastty refuse in the same step as the close if new
    # work cleared the done mark after the reread above.
    ok, output = succeeds([os.environ["TOASTTY_CLI_PATH"], "--json", "action", "run", "workspace.close",
                           "--workspace", workspace.workspace_id,
                           *([] if close_pr else ["requireDone=true"]),
                           *([f"requirePullRequest={pr['url']}"] if ctx.different_task_branch else [])])
    try:
        ok = ok and json.loads(output).get("ok") is True
    except json.JSONDecodeError:
        ok = False
    if not ok:
        return stop(f"could not close {workspace.label}: {output}")
    ended = workspace.ended_by_close()
    done.append(f"closed {workspace.label}" + (f", ending {ended}" if ended else ""))
    if worktree is None and ctx.expected_worktree_path is None:
        return "cleaned", "; ".join(done + ["worktree already absent; kept all branches"])
    if ended:
        time.sleep(CLOSE_GRACE_SECONDS)
    problem = checkout_problem()
    if problem:
        return stop(f"{problem}; worktree kept")
    if worktree is not None:
        ok, output = succeeds(["git", "worktree", "remove", worktree.path], cwd=ctx.repo)
        if not ok:
            return stop(f"git worktree remove failed: {output}")
        done.append("removed worktree")
    else:
        done.append("worktree already absent")
    if ctx.different_task_branch:
        if worktree is None:
            return "cleaned", "; ".join(done + ["kept all branches"])
        done.append(clean_up_local_task_branch(ctx, worktree.branch, worktree.head))
        return "cleaned", "; ".join(done + ["kept both branches on GitHub"])
    # Compare-and-delete: the ref goes only if it still points at the PR head.
    # Squash merges leave it unmerged by ancestry, so `git branch -d` would refuse.
    checked_out = [w.path for w in list_worktrees(ctx.repo) if w.branch == branch]
    keep_branches = None
    if checked_out:
        keep_branches = "it is checked out in " + ", ".join(checked_out)
    elif worktree is None or worktree.branch is None:
        if branch == ctx.default_branch:
            keep_branches = "it is the repository's default branch"
        else:
            ok, output = succeeds(gh_pr(ctx.repo_slug, "list", "--head", branch, "--state", "open", "--json",
                                        "number,isCrossRepository,headRefName"), cwd=ctx.repo)
            try:
                open_prs = json.loads(output) if ok else None
            except json.JSONDecodeError:
                open_prs = None
            valid_prs = isinstance(open_prs, list) and all(
                isinstance(p, dict) and type(p.get("number")) is int
                and isinstance(p.get("isCrossRepository"), bool)
                and isinstance(p.get("headRefName"), str) for p in open_prs)
            if not valid_prs:
                keep_branches = "could not verify other open PRs using it"
            else:
                shared = [p["number"] for p in open_prs if p.get("headRefName") == branch
                          and p.get("isCrossRepository") is False and p.get("number") != number]
                if shared:
                    keep_branches = "another open PR uses it (" + ", ".join(f"#{n}" for n in shared) + ")"
    if keep_branches:
        complete = False
        done.append("local branch kept: " + keep_branches)
    else:
        ok, output = succeeds(["git", "for-each-ref", "--format=%(refname)", f"refs/heads/{branch}"],
                               cwd=ctx.repo)
        if not ok:
            complete = False
            keep_branches = f"could not read it: {output}"
            done.append("local branch kept: " + keep_branches)
        elif f"refs/heads/{branch}" not in output.splitlines():
            complete = True
            done.append("local branch already absent")
        else:
            ok, output = succeeds(["git", "update-ref", "-d", f"refs/heads/{branch}", head], cwd=ctx.repo)
            complete = ok
            done.append("deleted local branch" if ok else f"local branch kept: {output}")

    def finish() -> tuple[str, str]:
        # Last: the PR's remote branch may have been the only origin branch
        # with the recorded branch's commits.
        if ctx.recorded_task_branch:
            ok, task_head = succeeds(["git", "rev-parse", "--verify", "--quiet",
                                      f"refs/heads/{ctx.recorded_task_branch}"], cwd=ctx.repo)
            done.append(clean_up_local_task_branch(ctx, ctx.recorded_task_branch, task_head) if ok
                        else f"local branch {ctx.recorded_task_branch} already absent")
        return ("cleaned" if complete else "partial"), "; ".join(done)

    if close_pr or keep_branches:
        done.append("kept the branch on GitHub")
        return finish()
    ok, output = succeeds(["git", "ls-remote", "--heads", "origin", branch], cwd=ctx.repo)
    remote = output.split() if ok else []
    if not ok:
        complete = False
        done.append(f"remote branch kept: could not query origin: {output}")
    elif remote and remote[0] == head:
        ok, output = succeeds(["git", "push", f"--force-with-lease=refs/heads/{branch}:{head}",
                               "origin", f":refs/heads/{branch}"], cwd=ctx.repo)
        complete = complete and ok
        done.append("deleted remote branch" if ok else f"remote branch kept: {output}")
    elif remote:
        complete = False
        done.append(f"remote branch kept: it now points at {remote[0][:8]}")
    return finish()


# MARK: - Main

def origin_slug(repo: str) -> str:
    """owner/name from the origin remote's configured URL. Only the path is read,
    so a host alias such as git@github-work:owner/name still works."""
    ok, url = succeeds(["git", "config", "--get", "remote.origin.url"], cwd=repo)
    match = REMOTE_SLUG.search(url) if ok else None
    if not match:
        raise Refusal(f"could not read a GitHub repository from the checkout's origin remote ({url or 'none'})")
    return match.group(1)


def load(options: argparse.Namespace) -> Context:
    url_match = PR_URL.search(options.pr_url)
    if not url_match or int(url_match.group(2)) != options.pr:
        raise Refusal(f"{options.pr_url} is not the URL of a PR #{options.pr}")
    pr_slug = url_match.group(1)
    checkout = real(run(["git", "rev-parse", "--show-toplevel"], cwd=options.repo).strip())
    repo = main_checkout(checkout)
    clicked_head = None
    if options.action == "merge" and not options.head:
        ok, head = succeeds(["git", "rev-parse", "HEAD"], cwd=checkout)
        clicked_head = head if ok else ""
    # Ask about origin by name: GitHub resolves a renamed repository to its
    # current name, which must be the PR's repository.
    repo_info = json.loads(run(["gh", "repo", "view", origin_slug(repo), "--json",
                                "nameWithOwner,defaultBranchRef,mergeCommitAllowed,squashMergeAllowed,"
                                "rebaseMergeAllowed"], cwd=repo))
    if repo_info["nameWithOwner"].lower() != pr_slug.lower():
        raise Refusal(f"{options.pr_url} is not this repository's PR #{options.pr}: "
                      f"the checkout's origin is {repo_info['nameWithOwner']}")
    if not options.head:
        # A merge that is waiting reads only GitHub; it runs every 30 seconds.
        # FETCH_HEAD belongs to task start-work, which reads it under its own
        # lock; this fetch only refreshes the remote-tracking refs.
        subprocess.run(["git", "fetch", "--quiet", "--prune", "--no-write-fetch-head", "origin"], cwd=repo,
                       capture_output=True)
    pr = json.loads(run(gh_pr(repo_info["nameWithOwner"], "view", str(options.pr), "--json", PR_FIELDS), cwd=repo))
    if (pr.get("url") or "").rstrip("/").lower() != options.pr_url.rstrip("/").lower():
        # The number alone could name a PR in another repository.
        raise Refusal(f"{options.pr_url} is not this repository's PR #{options.pr} ({pr.get('url')})")
    if pr["isCrossRepository"]:
        raise Refusal(f"PR #{options.pr} comes from a fork")
    expected_path = real(options.worktree) if options.worktree else None
    worktrees = list_worktrees(repo, include_prunable=expected_path is not None)
    clicked = next((w for w in worktrees if w.path == checkout), None)
    if (options.action == "clean-up" and pr["state"] == "MERGED" and checkout == repo
            and clicked is not None and clicked.branch is None and options.worktree is None):
        raise Refusal("the detached primary checkout cannot be cleaned up")
    worktree = next((w for w in worktrees if w.branch == pr["headRefName"]), None)
    worktree_branch, recorded_task_branch = options.worktree_branch, None
    # A merge takes the task's recorded worktree only when no worktree is on
    # the PR's branch: one that is stays the PR's worktree, so another task
    # at the same commit cannot merge it.
    if expected_path is not None and not (options.action == "merge" and worktree is not None):
        if expected_path == repo:
            raise Refusal("the primary checkout cannot be cleaned up" if options.action == "clean-up"
                          else "the task's recorded worktree is the primary checkout")
        if os.path.islink(options.worktree):
            raise Refusal("the recorded worktree path is a symbolic link; it was kept")
        worktree = next((w for w in worktrees if w.path == expected_path), None)
        if worktree is not None:
            if worktree.locked:
                raise Refusal("the worktree is locked")
            if not os.path.isdir(worktree.path):
                raise Refusal("the recorded worktree directory is absent but its Git registration remains; resolve that registration before retrying")
            if worktree.branch == pr["headRefName"] and worktree_branch != pr["headRefName"]:
                # The task moved its worktree onto the branch of the PR it
                # merged last: the PR's branch now names the checkout.
                recorded_task_branch, worktree_branch = worktree_branch, pr["headRefName"]
            elif worktree.branch != worktree_branch and not (
                    worktree.branch is None and worktree_branch == pr["headRefName"]):
                raise Refusal("the worktree is no longer on the recorded branch or the PR's branch")
        elif os.path.lexists(options.worktree):
            raise Refusal("the recorded worktree path exists but is not registered in this repository; it was kept")
        elif options.action == "merge":
            raise Refusal(f"the task's worktree {options.worktree} is missing")
    elif options.action == "clean-up" and pr["state"] == "MERGED":
        detached = next((w for w in worktrees if w.branch is None and w.path != repo
                         and w.path == checkout), None)
        if detached is not None:
            worktree = detached
    if options.action == "clean-up" and worktree is not None and worktree.path == repo:
        raise Refusal("the primary checkout cannot be cleaned up")
    if options.expect_absent_worktree and worktree is not None:
        raise Refusal("the PR still has a worktree; the adopted task has no saved checkout, so nothing was removed")
    return Context(
        repo=repo, repo_slug=repo_info["nameWithOwner"], default_branch=repo_info["defaultBranchRef"]["name"],
        repo_info=repo_info, pr=pr, worktree=worktree,
        other_worktrees=[w.path for w in worktrees if worktree is None or w.path != worktree.path],
        workspace_id=options.workspace, checkout=checkout, clicked_head=clicked_head,
        expected_head=options.expect_head,
        allow_failing_checks=options.allow_failing_checks,
        release_preparation_url=options.pr_url if options.release_preparation else None,
        expected_worktree_path=options.worktree,
        expected_worktree_branch=worktree_branch, recorded_task_branch=recorded_task_branch)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("action", choices=("merge", "clean-up", "close"))
    parser.add_argument("--pr", type=int, required=True)
    parser.add_argument("--pr-url", required=True)
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--repo", required=True, help="any checkout of the repository")
    parser.add_argument("--head", help="with merge: the commit the user accepted, from an earlier waiting report")
    parser.add_argument("--base", help="with --head: the target branch from the earlier waiting report")
    parser.add_argument("--expect-head", help="with merge and no --head: the commit the checkout must be at")
    parser.add_argument("--allow-failing-checks", action="store_true",
                        help="with merge: let failing checks that GitHub does not require through")
    parser.add_argument("--release-preparation", action="store_true",
                        help="with merge: check release acceptance in place of a workspace Done mark")
    parser.add_argument("--worktree", help="with clean-up, or a merge without --head: the worktree path from "
                        "the task record")
    parser.add_argument("--worktree-branch", help="with --worktree: the branch from the task record")
    parser.add_argument("--expect-absent-worktree", action="store_true",
                        help="with clean-up: close only the workspace, and refuse if a worktree still exists")
    options = parser.parse_args()
    if options.head and options.action != "merge":
        parser.error("--head is only for merge")
    if options.base and not options.head:
        parser.error("--base is only for a merge with --head")
    if options.expect_head and (options.action != "merge" or options.head):
        parser.error("--expect-head is only for a merge without --head")
    if options.release_preparation and options.action != "merge":
        parser.error("--release-preparation is only for merge")
    if options.allow_failing_checks and options.action != "merge":
        parser.error("--allow-failing-checks is only for merge")
    if (options.worktree is not None or options.worktree_branch is not None) and (
            not (options.action == "clean-up" or (options.action == "merge" and not options.head))
            or not options.worktree or not options.worktree_branch):
        parser.error("--worktree and --worktree-branch are only valid together, with clean-up or a merge "
                     "without --head")
    if options.expect_absent_worktree and options.action != "clean-up":
        parser.error("--expect-absent-worktree is only for clean-up")
    if options.expect_absent_worktree and options.worktree is not None:
        parser.error("--expect-absent-worktree cannot be combined with a recorded --worktree")
    report: dict = {}
    try:
        ctx = load(options)
        if options.action == "merge":
            report["base"] = ctx.pr["baseRefName"]
            status, detail, report["head"] = merge(ctx, options.head, options.base)
            if options.release_preparation and status == "merged":
                report["mergeCommit"] = (ctx.pr.get("mergeCommit") or {}).get("oid")
                report["releaseBranch"] = ctx.default_branch
        else:
            status, detail = clean_up(ctx, close_pr=options.action == "close")
    except WorkspaceListUnavailable as unavailable:
        if options.action == "clean-up":
            # Nothing changed, and Toastty may answer again soon.
            sys.exit(f"workspace-pull-request: {unavailable}")
        status = "refused" if options.action == "merge" else "skipped"
        detail = str(unavailable)
    except Refusal as refusal:
        status = "refused" if options.action == "merge" else "skipped"
        detail = str(refusal)
    print(json.dumps({"status": status, "detail": detail, **report}))


if __name__ == "__main__":
    main()
