"""Promote or roll back one digest in a dedicated, unlabeled ACA app."""
import argparse
import json
import os
import re
import subprocess
import time
from html import escape
from urllib.request import urlopen


def az(*args):
    result = subprocess.check_output(["az", "containerapp", *args, "--only-show-errors",
                                      "--output", "json"], text=True, timeout=180)
    return json.loads(result) if result.strip() else None


def smoke(fqdn, revision):
    if not fqdn or not re.fullmatch(r"[a-z0-9.-]+", fqdn):
        raise RuntimeError(f"No valid FQDN for {revision}")
    for attempt in range(12):
        try:
            with urlopen(f"https://{fqdn}/ready", timeout=5) as response:
                if json.load(response) != {"status": "ok"}:
                    raise ValueError("Not ready")
            with urlopen(f"https://{fqdn}/version", timeout=5) as response:
                info = json.load(response)
                if info["revision"] == revision and info["version"]:
                    return
                raise ValueError("Unexpected revision or missing version")
        except (OSError, ValueError, KeyError) as error:
            if attempt == 11:
                raise RuntimeError(f"Smoke check failed for {revision} at {fqdn}") from error
            time.sleep(5)


def image_version(image, source):
    match = re.fullmatch(r"[a-z0-9.-]+/[a-z0-9/_-]+:([0-9]{1,128})@sha256:[0-9a-f]{64}", image or "")
    if not match:
        raise ValueError(f"{source} needs an integer run-number tag and a SHA-256 digest")
    return int(match[1])


def revision_version(props, source):
    image = next((c.get("image") for c in props["template"]["containers"] if c["name"] == "app"), None)
    return image_version(image, source)


def append_summary(text):
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as stream:
            stream.write(f"{text}\n\n")


def release(resource_group, app, *, image=None, suffix=None, rollback=None,
            confirm_live=None, live_version=None, target_version=None, lost_features=None, reason=None):
    scope = ("--resource-group", resource_group, "--name", app)

    def show():
        return az("show", *scope)["properties"]

    def revision(command, name):
        return az("revision", command, *scope, "--revision", name)

    def traffic(*weights):
        az("ingress", "traffic", "set", *scope, "--revision-weight", *weights)

    def route(props, *, allow_latest=False):
        config = props["configuration"]
        weights = config["ingress"]["traffic"]
        if any(type(w["weight"]) is not int or not 0 <= w["weight"] <= 100 for w in weights):
            raise RuntimeError("Invalid ingress traffic weights")
        serving = [w for w in weights if w["weight"] > 0]
        if (config["activeRevisionsMode"] != "Multiple" or any(w.get("label") for w in weights)
                or len(serving) != 1 or serving[0]["weight"] != 100):
            raise RuntimeError("Expected Multiple mode, no labels, and one revision at 100%")
        if serving[0].get("latestRevision"):
            ready = props.get("latestReadyRevisionName")
            if not allow_latest or not ready or ready != props.get("latestRevisionName"):
                raise RuntimeError("Latest routing is not pinned or has a pending revision")
            return ready
        return serving[0]["revisionName"]

    def deactivate(target, live):
        try:
            if target == live or route(show()) != live:
                raise RuntimeError("Unexpected serving revision")
        except Exception as error:
            message = (f"Refusing to deactivate {target}: check ingress has {live}=100%, "
                       f"{target}=0% and no weighted latest or label routes.")
            print(message, flush=True)
            raise RuntimeError(message) from error
        revision("deactivate", target)
        for attempt in range(12):
            if revision("show", target)["properties"]["active"] is False:
                return
            if attempt < 11:
                time.sleep(5)
        raise RuntimeError(f"Deactivation of {target} did not converge; check revision state and ingress")

    if rollback is None:
        candidate_version = image_version(image, "Candidate image")
        if not suffix or not re.fullmatch(r"r[0-9]+-[0-9]+", suffix):
            raise ValueError("Expected a unique run-based revision suffix")
    elif not re.fullmatch(re.escape(app) + r"--[a-z0-9-]+", rollback):
        raise ValueError("Expected a full revision name for this app")
    elif (not confirm_live or type(live_version) is not int or type(target_version) is not int
          or not lost_features or not lost_features.strip() or not reason or not reason.strip()):
        raise ValueError("Rollback requires --confirm-live, integer --live-version and --target-version, "
                         "and nonblank --lost-features and --reason")

    props = show()
    old = route(props, allow_latest=True)
    if rollback is not None and confirm_live != old:
        raise RuntimeError(f"Rollback confirmation does not match serving revision {old}; inspect ingress")
    old_version = revision_version(revision("show", old)["properties"], f"Serving revision {old}")
    if rollback is None:
        if candidate_version < old_version:
            raise RuntimeError(f"Candidate version {candidate_version} is older than serving version "
                               f"{old_version}; use the reviewed rollback workflow to revert")
    else:
        target_props = revision("show", rollback)["properties"]
        candidate_version = revision_version(target_props, f"Target revision {rollback}")
        if (old_version, candidate_version) != (live_version, target_version):
            raise RuntimeError(f"Rollback version confirmation mismatch: serving {old} is version {old_version} "
                               f"(requested {live_version}); target {rollback} is version {candidate_version} "
                               f"(requested {target_version}). Submit a new rollback request.")
        details = escape(f"Serving: {old} (version {old_version})\n"
                         f"Target: {rollback} (version {candidate_version})\n"
                         f"Lost features: {lost_features.strip()}\nReason: {reason.strip()}")
        append_summary(f"### Rollback request (verified versions)\n\n<pre>{details}</pre>")

    props = show()
    if route(props, allow_latest=True) != old:
        raise RuntimeError("Serving revision changed; inspect ingress before retrying")
    ingress = props["configuration"]["ingress"]
    host = ingress["fqdn"]
    if rollback == old:
        smoke(host, old)
        return
    if any(w.get("latestRevision") and w["weight"] for w in ingress["traffic"]):
        traffic(f"{old}=100", "latest=0")
        if route(show()) != old:
            raise RuntimeError("Traffic pin did not converge; inspect ingress before retrying")
    if rollback is None:
        candidate = f"{app}--{suffix}"
        # Fixed routing leaves the new revision at 0% on the app hostname.
        az("revision", "copy", *scope, "--from-revision", old, "--container-name", "app",
           "--image", image, "--revision-suffix", suffix)
    else:
        candidate = rollback
        if not target_props["active"]:
            revision("activate", candidate)
    info = revision("show", candidate)["properties"]
    if route(show()) != old:
        raise RuntimeError("Traffic changed before the smoke test; stop and inspect")
    if image and not any(c["name"] == "app" and c["image"] == image
                         for c in info["template"]["containers"]):
        raise RuntimeError("Candidate does not contain the requested image reference")
    smoke(info["fqdn"], candidate)
    if route(show()) != old:
        raise RuntimeError("Traffic changed before cutover; stop and inspect ingress")
    try:
        traffic(f"{candidate}=100", f"{old}=0")
        smoke(host, candidate)
    except Exception:
        print(f"Cutover failed; restoring {old}", flush=True)
        traffic(f"{old}=100", f"{candidate}=0")
        smoke(host, old)
        deactivate(candidate, old)
        raise
    deactivate(old, candidate)
    result = (f"Serving: {candidate} (version {candidate_version}). "
              f"Retained for rollback: {old} (version {old_version})")
    print(result, flush=True)
    append_summary(result)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--image")
    mode.add_argument("--rollback")
    parser.add_argument("--suffix")
    parser.add_argument("--confirm-live")
    parser.add_argument("--live-version", type=int)
    parser.add_argument("--target-version", type=int)
    parser.add_argument("--lost-features")
    parser.add_argument("--reason")
    release(os.environ["ACA_RESOURCE_GROUP"], os.environ["ACA_APP_NAME"], **vars(parser.parse_args()))
