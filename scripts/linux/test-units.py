#!/usr/bin/env python3
"""Split the Linux tests into runs for scripts/linux/test.sh.

  test-units.py < tests.txt
      Reads `swift test list` and prints one `swift test --filter` pattern for
      each run, in starting order.
  test-units.py --count LOG... --listed tests.txt
      Fails unless the runs together ran as many tests as were listed.

Suites of the GUI and app-logic targets run one by one, as they take most of
the time. Each of the other targets is one run.
"""

import re
import sys

# In starting order: GUI suites take the longest.
SPLIT_TARGETS = ["ToasttyLinuxPanelsTests", "ToasttyLinuxTests", "ToasttyAppLogicTests"]
# The slow suites of ToasttyAppLogicTests start before its others, so that none is left for the end.
SLOW_SUITES = ["RemoteAccessServiceSafetyTests", "CoordinatorWakeTests", "TaskLifecycleTests"]
# Quick suites that share one run. A run costs about a second to start.
SUITES_PER_RUN = 6


def units(tests):
    suites = {}
    for test in tests:
        target, _, name = test.partition(".")
        # A test outside a suite is `Target.test()`.
        suite = name.split("/")[0] if "/" in name else ""
        suites.setdefault(target, {})[suite] = None
    for target in SPLIT_TARGETS:
        names = list(suites.pop(target, {}))
        free = "" in names
        names = [name for name in names if name]
        if target == "ToasttyAppLogicTests":
            groups = [[name] for name in SLOW_SUITES if name in names]
            quick = [name for name in names if name not in SLOW_SUITES]
            groups += [quick[start:start + SUITES_PER_RUN] for start in range(0, len(quick), SUITES_PER_RUN)]
        else:
            groups = [[name] for name in names]
        for group in groups:
            yield rf"^{target}\.({'|'.join(map(re.escape, group))})/"
        if free:
            yield rf"^{target}\.[^/]*$"
    for target in suites:
        yield rf"^{target}\."


def count(logs):
    total = 0
    for log in logs:
        with open(log, encoding="utf-8", errors="replace") as file:
            text = file.read()
        total += sum(int(number) for number in re.findall(r"Test run with (\d+) tests?", text))
        # XCTest prints a line for each suite and one for all of them, and more
        # lines with 0 for the test bundles that the filter leaves empty.
        total += max((int(number) for number in re.findall(r"Executed (\d+) tests?", text)), default=0)
    return total


def main():
    if sys.argv[1:2] == ["--count"]:
        split = sys.argv.index("--listed")
        with open(sys.argv[split + 1], encoding="utf-8") as file:
            listed = sum(1 for line in file if line.strip())
        ran = count(sys.argv[2:split])
        print(f"test.sh: ran {ran} of {listed} tests")
        sys.exit(ran != listed)
    for unit in units(line.strip() for line in sys.stdin if line.strip()):
        print(unit)


if __name__ == "__main__":
    main()
