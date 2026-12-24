"""Promote or roll back one digest in a dedicated, unlabeled ACA app."""
import argparse
import json
import os
import re
import subprocess
import time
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


def release(resource_group, app, *, image=None, suffix=None, rollback=None):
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
        serving = [w for w in weights if int(w["weight"]) > 0]
        if (config["activeRevisionsMode"] != "Multiple" or any(w.get("label") for w in weights)
                or len(serving) != 1 or int(serving[0]["weight"]) != 100):
            raise RuntimeError("Expected Multiple mode, no labels, and one revision at 100%")
        if serving[0].get("latestRevision"):
            ready = props.get("latestReadyRevisionName")
            if not allow_latest or not ready or ready != props.get("latestRevisionName"):
                raise RuntimeError("Latest routing is not pinned or has a pending revision")
            traffic(f"{ready}=100", "latest=0")
            return route(show())
        return serving[0]["revisionName"]
    if rollback is None:
        if not image or not re.fullmatch(r"[a-z0-9.-]+/[a-z0-9/_-]+@sha256:[0-9a-f]{64}", image):
            raise ValueError("Expected a registry image pinned by digest")
        if not suffix or not re.fullmatch(r"r[0-9]+-[0-9]+", suffix):
            raise ValueError("Expected a unique run-based revision suffix")
    elif not re.fullmatch(re.escape(app) + r"--[a-z0-9-]+", rollback):
        raise ValueError("Expected a full revision name for this app")

    props = show()
    host = props["configuration"]["ingress"]["fqdn"]
    old = route(props, allow_latest=True)
    if rollback == old:
        smoke(host, old)
        return
    if rollback is None:
        candidate = f"{app}--{suffix}"
        # Fixed routing leaves the new revision at 0% on the app hostname.
        az("revision", "copy", *scope, "--from-revision", old, "--container-name", "app",
           "--image", image, "--revision-suffix", suffix)
    else:
        candidate = rollback
        if not revision("show", candidate)["properties"]["active"]:
            revision("activate", candidate)
    info = revision("show", candidate)["properties"]
    if route(show()) != old:
        raise RuntimeError("Traffic changed before the smoke test; stop and inspect")
    if image and not any(c["name"] == "app" and c["image"] == image
                         for c in info["template"]["containers"]):
        raise RuntimeError("Candidate does not contain the requested digest")
    smoke(info["fqdn"], candidate)
    try:
        traffic(f"{candidate}=100", f"{old}=0")
        smoke(host, candidate)
    except Exception:
        print(f"Cutover failed; restoring {old}", flush=True)
        traffic(f"{old}=100", f"{candidate}=0")
        smoke(host, old)
        revision("deactivate", candidate)
        raise
    revision("deactivate", old)
    print(f"Serving: {candidate}. Retained for rollback: {old}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--image")
    mode.add_argument("--rollback")
    parser.add_argument("--suffix")
    release(os.environ["ACA_RESOURCE_GROUP"], os.environ["ACA_APP_NAME"], **vars(parser.parse_args()))
