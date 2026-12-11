# Native verification on NoMac

[Toastty Verify](../../.agents/skills/toastty-verify/SKILL.md#native-verification-hosts)
selects the checks and says when a check needs the Mac mini.
`scripts/remote/test.sh` and `scripts/remote/validate.sh` do the NoMac work
themselves: run them through `sv exec --`, as for the Mac mini.

`scripts/remote/nomac.py` starts one disposable [NoMac](https://nomac.app/docs/api)
Mac for the run and sends it the selected source without ignored files, this
worktree's Ghostty artifact with the matching shell resources, and the current
`scripts/remote/`. There, `scripts/remote/nomac-guest.sh` installs the Node and
Tuist versions of the source, and the Codex CLI or Peekaboo that the check uses.
It then runs the same remote side of the wrapper that runs on the Mac mini. The
evidence comes back to the same place as from the Mac mini.

- `NOMAC_API_KEY` comes from `sv exec`. Only `nomac.py` gets it, and it sends it
  only to NoMac's API.
- The session is limited to the check's own time limit
  (`TOASTTY_REMOTE_TEST_TIMEOUT_SECONDS`, or one hour for `validate.sh`), 30
  minutes for setup and evidence, and 30 minutes for the queue. Its spend cap
  covers only the check's time limit and the 30 minutes for setup and evidence,
  because NoMac does not charge for the queue.
- When all Macs of the account are in use, a run waits up to 30 minutes, free.
  It then uses the Mac mini, unless `--host nomac` keeps it on NoMac.
- On NoMac, a run can therefore take its check's time limit plus about an hour.
  A fallback adds the Mac mini's admission wait
  (`TOASTTY_REMOTE_QUEUE_TIMEOUT_SECONDS`, one hour by default) and the check's
  own run there. If your agent stops a foreground command before then, run the
  wrapper in the background and wait for it to end.
- A run stops with its command: it does not detach, and it cannot be reattached.
  If the command is killed before it can stop the Mac, the Mac stops after 15
  idle minutes or at its limits.
- `nomac/session.json` in the run's artifacts has the session, the image with its
  macOS and Xcode, the cost and the cleanup. `run-metadata.json` has the Mac that
  ran the check (`executionTarget`) and the reason when it was not NoMac
  (`fallbackReason`).

The macOS suite skips the fish tests, because neither Mac has fish. The Xcode on
NoMac can differ from the hosted gate's pinned one in `.github/ios-xcode-version`.
