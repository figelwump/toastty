#!/usr/bin/env python3
"""Runs one prepared check on a disposable NoMac cloud Mac (https://nomac.app/docs/api).

test.sh and validate.sh call this through toastty_try_nomac in run-support.sh.
The inputs archive has the source, the remote controller and nomac-guest.sh,
which installs the tools, runs the check and packs its evidence on that Mac.

Exit status: 0 when the check ended and its evidence came back, 75 when
something failed on the way, 130 when the caller stopped. <out>/result.json
exists as soon as the check ended, so a later failure does not hide its result.
The Mac is stopped in each case, and <out>/session.json records the session,
its image and its cost.
"""

import argparse
import hashlib
import json
import os
import pathlib
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid

API = "https://nomac.app/api/v1"
KEY = os.environ.pop("NOMAC_API_KEY", "")
GUEST = "/Users/agent/workspace/toastty"
GUEST_SCRIPT = GUEST + "/run/controller/scripts/remote/nomac-guest.sh"
# A start waits in line, free, for this long before the caller uses the Mac mini.
QUEUE_SECONDS = 1800
# Time for the tools, the evidence and the stop, besides the check's own limit.
OVERHEAD_SECONDS = 1800
USD_PER_HOUR = 0.90
PARENT = os.getppid()
SIGNALS = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)


class NoResult(Exception):
    """NoMac cannot run the check, or stopped before the check ended."""


class CallerStopped(BaseException):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """urllib would send the key on to the new address."""

    def redirect_request(self, *_):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def check_caller():
    if os.getppid() != PARENT:
        raise CallerStopped()


def log(message):
    print("[nomac] " + message, flush=True)


def call(method, path, body=None, idempotency_key=None, stopping=False):
    """One API request. Repeats it after a network error or a server error."""
    headers = {"Content-Type": "application/json", "Authorization": "Bearer " + KEY}
    if idempotency_key:
        headers["Idempotency-Key"] = idempotency_key
    data = None if body is None else json.dumps(body).encode()
    for attempt in range(7):
        if not stopping:
            check_caller()
        try:
            request = urllib.request.Request(API + path, data, headers, method=method)
            with OPENER.open(request, timeout=75) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            try:
                detail = json.load(error).get("error", {})
            except ValueError:
                detail = {}
            failure = "%s %s" % (detail.get("code", "HTTP %d" % error.code), detail.get("message", ""))
            if error.code not in (408, 425, 429) and error.code < 500:
                raise NoResult(failure.strip())
        except (urllib.error.URLError, OSError, ValueError) as error:
            failure = "no answer from the NoMac API (%s)" % type(error).__name__
        time.sleep(min(2 ** attempt, 20))
    raise NoResult(failure.strip())


class Mac:
    def __init__(self):
        self.session = {}
        self.image = {}

    def start(self, time_limit):
        # Billing counts only ready time, so the spend cap leaves out the queue.
        # NoMac does not say when the time limit starts: it also covers the queue.
        billable = time_limit + OVERHEAD_SECONDS
        # A signal must not lose the ID of a Mac that just started.
        signal.pthread_sigmask(signal.SIG_BLOCK, SIGNALS)
        try:
            self.read(call("POST", "/mac/sessions", {
                "access": {"drive": "none"},
                "parallel": True,
                "queue_seconds": QUEUE_SECONDS,
                "limits": {
                    "max_duration_seconds": QUEUE_SECONDS + billable,
                    "idle_timeout_seconds": 900,
                    "spend_cap_microunits": str(round(billable / 3600 * USD_PER_HOUR * 1.1 * 1_000_000)),
                },
            }, idempotency_key="toastty-" + str(uuid.uuid4()), stopping=True))
        finally:
            signal.pthread_sigmask(signal.SIG_UNBLOCK, SIGNALS)

    @property
    def path(self):
        return "/mac/sessions/" + self.session["id"]

    def read(self, response):
        self.session = response.get("session", response)
        # Only a ready Mac tells its image.
        if response.get("image"):
            self.image = {key: response["image"].get(key) for key in ("macos", "xcode", "xcode_build", "simulator_runtimes")}
        return self.session.get("state")

    def wait_until_ready(self):
        deadline = time.monotonic() + QUEUE_SECONDS + 300
        while self.session.get("state") != "ready":
            if self.session.get("state") in ("failed", "stopping", "stopped") or time.monotonic() > deadline:
                raise NoResult("the Mac did not start: %s" % (self.session.get("failure_code") or self.session.get("state")))
            self.read(call("GET", self.path + "?wait=45"))

    def guest(self, action, timeout=300):
        return self.run(["/bin/bash", "-l", GUEST_SCRIPT, action], timeout)

    def run(self, arguments, timeout=300):
        """Runs a command on the Mac. Returns its exit status, output and error output."""
        job = call("POST", self.path + "/jobs?wait=50", {
            "argv": arguments, "timeout_seconds": timeout,
        }, idempotency_key=str(uuid.uuid4()))
        job = job.get("job", job)
        deadline = time.monotonic() + timeout + 120
        while job.get("exit_code") is None:
            if job.get("state") not in ("queued", "starting", "running") or time.monotonic() > deadline:
                raise NoResult("%s on the Mac ended as %s" % (arguments[-1], job.get("state")))
            job = call("GET", "%s/jobs/%s?wait=50" % (self.path, job["id"]))
            job = job.get("job", job)
        return job["exit_code"], job.get("stdout") or "", job.get("stderr") or ""

    def upload(self, local, remote):
        response = call("POST", self.path + "/links", {
            "direction": "upload", "path": remote, "expires_in_minutes": 30,
        })
        transfer(response["upload_url"], "--upload-file", local)
        self.finish_link(response, "POST", "placed")

    def download(self, remote, local):
        response = call("POST", self.path + "/links", {
            "direction": "download", "path": remote, "expires_in_minutes": 30, "wait_seconds": 45,
        })
        transfer(self.finish_link(response, "GET", "ready")["download_url"], "--output", local)

    def finish_link(self, link, method, state):
        token = link["url"].split("?")[0].rstrip("/").split("/")[-1]
        deadline = time.monotonic() + 600
        while link.get("state") != state:
            if link.get("state") in ("failed", "expired") or time.monotonic() > deadline:
                raise NoResult("a file transfer ended as %s" % link.get("state"))
            link = call(method, "/mac/links/" + token + "?wait=20", {} if method == "POST" else None)
        return link

    def stop(self):
        call("DELETE", self.path, stopping=True)
        deadline = time.monotonic() + 180
        while True:
            self.read(call("GET", self.path + "?wait=20", stopping=True))
            if self.session.get("cleanup_confirmed") or time.monotonic() > deadline:
                return


def transfer(url, option, local):
    """Moves one file. The URL grants access to it, so it stays off the command line."""
    curl = subprocess.Popen(
        ["/usr/bin/curl", "--silent", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https",
         "--retry", "3", "--connect-timeout", "15", "--max-time", "1200", option, str(local), "--config", "-"],
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
    try:
        # A JSON string is also a quoted curl value, so the URL stays one value.
        curl.stdin.write("url = %s\n" % json.dumps(url))
        curl.stdin.close()
        while curl.poll() is None:
            check_caller()
            time.sleep(0.5)
    finally:
        curl.kill()
        curl.wait()
    if curl.returncode != 0:
        raise NoResult("a file transfer failed with curl status %d" % curl.returncode)


def run_check(mac, inputs, out, time_limit):
    started = time.monotonic()
    mac.wait_until_ready()
    log("%s is ready: macOS %s, Xcode %s" % (mac.session["id"], mac.image.get("macos"), mac.image.get("xcode")))
    archive = GUEST + "/inputs.tar.gz"
    mac.upload(inputs, archive)
    status, output, errors = mac.run(["/usr/bin/tar", "-xzf", archive, "-C", GUEST])
    if status == 0:
        status, output, errors = mac.guest("setup", timeout=1200)
    if status != 0:
        (out / "setup.log").write_text(output + errors)
        raise NoResult("the tools could not be set up on the Mac; see %s" % (out / "setup.log"))
    mac.guest("start")
    log("Check started after %d s" % (time.monotonic() - started))
    deadline = time.monotonic() + time_limit + 600
    reported = time.monotonic()
    while True:
        status, output, _ = mac.guest("wait", timeout=90)
        if status == 0:
            (out / "result.json").write_text(output)
            break
        if time.monotonic() > deadline:
            raise NoResult("the check did not end in %d minutes" % ((time_limit + 600) // 60))
        if time.monotonic() - reported > 120:
            reported = time.monotonic()
            log("%d min: %s" % ((time.monotonic() - started) // 60, output.strip()[-160:]))
    status, output, errors = mac.guest("evidence", timeout=900)
    if status != 0:
        raise NoResult("the evidence could not be packed on the Mac: " + errors.strip()[-200:])
    archive = out / "evidence.tar.gz"
    mac.download(GUEST + "/evidence.tar.gz", archive)
    digest = hashlib.sha256()
    with archive.open("rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            digest.update(block)
    if digest.hexdigest() != output.split()[0]:
        raise NoResult("the copied evidence differs from the Mac's")
    (out / "evidence").mkdir()
    subprocess.run(["/usr/bin/tar", "-xzf", str(archive), "-C", str(out / "evidence")], check=True)
    archive.unlink()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--inputs", type=pathlib.Path, required=True)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    parser.add_argument("--time-limit", type=int, required=True)
    options = parser.parse_args()

    def stop_for_signal(*_):
        raise CallerStopped()
    for number in SIGNALS:
        signal.signal(number, stop_for_signal)

    mac, status, failure = Mac(), 0, None
    try:
        mac.start(options.time_limit)
        run_check(mac, options.inputs, options.out, options.time_limit)
    except NoResult as error:
        status, failure = 75, str(error)
    except (KeyError, subprocess.CalledProcessError) as error:
        status, failure = 75, "unexpected answer: %r" % error
    except CallerStopped:
        status, failure = 130, "the caller stopped"
    finally:
        for number in SIGNALS:
            signal.signal(number, signal.SIG_IGN)
        options.inputs.unlink()
        if mac.session:
            try:
                mac.stop()
            except NoResult as error:
                log("WARNING: could not stop %s (%s). It stops by itself when idle or at its limits." % (mac.session["id"], error))
            log("%s %s" % (mac.session["id"], mac.session.get("cost", {}).get("summary", "cost unknown")))
        record = {key: mac.session.get(key) for key in (
            "id", "state", "created_at", "ready_at", "cleanup_confirmed", "end_reason", "cost")}
        record["image"] = mac.image
        record["failure"] = failure
        (options.out / "session.json").write_text(json.dumps(record, indent=2) + "\n")
    if failure:
        log("Stopped early: " + failure)
    return status


if __name__ == "__main__":
    sys.exit(main())
