#!/usr/bin/env python3
"""CI steps of the engines' releases (SPEC.md beside this file); stdlib only.

    ci.py version       before the builds: this run's version. On a release run
                        it reserves the day's next free tag by creating it at
                        GITHUB_SHA, so runs racing each other cannot both take it.
    ci.py unreserve T   after a run that did not release: deletes tag T again,
                        unless a release has it.
    ci.py reserve T     before releasing T: creates tag T at GITHUB_SHA again if
                        a failed or cancelled attempt gave it back (a re-run of
                        failed jobs does not re-run `version`).
    ci.py publish DIR T before uploading release T from DIR: stable file names
                        (no version in them), and latest.json /
                        latest-voiceless.json for the GUIs' updater from the
                        .sig files, which it then drops.

GitHub's API with GH_TOKEN and GH_REPO (owner/repo), as the workflow sets them.
"""

import datetime
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

API = "https://api.github.com"


def api(method, path, body=None):
    req = urllib.request.Request(
        API + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Authorization": "Bearer " + os.environ["GH_TOKEN"],
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, None


def mapped(year, month, day, n):
    """The three forms SPEC.md defines besides the tag."""
    calver = f"{year:04}.{month:02}.{day:02}" + (f".{n}" if n else "")
    return {
        "calver": calver,
        "tag": "v" + calver,
        "semver": f"{year}.{month}.{day * 100 + n}",
        "msi": f"{year - 2000}.{month}.{day * 100 + n}",
    }


def outputs(values):
    out = os.environ.get("GITHUB_OUTPUT")
    lines = [f"{k}={v}" for k, v in values.items()]
    if out:
        with open(out, "a") as f:
            f.write("\n".join(lines) + "\n")
    print("\n".join(lines))


def version():
    repo, sha = os.environ["GH_REPO"], os.environ["GITHUB_SHA"]
    now = datetime.datetime.now(datetime.timezone.utc)
    if os.environ.get("RELEASE") != "1":
        outputs({"calver": f"{now:%Y.%m.%d}-dev+{sha[:7]}", "tag": "", "semver": "", "msi": "", "tauri": ""})
        return
    for n in range(100):
        v = mapped(now.year, now.month, now.day, n)
        status, _ = api("POST", f"/repos/{repo}/git/refs", {"ref": "refs/tags/" + v["tag"], "sha": sha})
        if status == 201:
            tauri = {"version": v["semver"], "bundle": {"windows": {"wix": {"version": v["msi"]}}}}
            v["tauri"] = json.dumps(tauri, separators=(",", ":"))
            outputs(v)
            return
        if status != 422:
            sys.exit(f"creating tag {v['tag']}: HTTP {status}")
    sys.exit(f"{now:%Y.%m.%d} has 100 releases already")


def unreserve(tag):
    repo = os.environ["GH_REPO"]
    if api("GET", f"/repos/{repo}/releases/tags/{tag}")[0] == 200:
        print(f"{tag} was released; kept")
        return
    status, _ = api("DELETE", f"/repos/{repo}/git/refs/tags/{tag}")
    print(f"{tag}: deleted" if status == 204 else f"{tag}: HTTP {status}")


def reserve(tag):
    repo, sha = os.environ["GH_REPO"], os.environ["GITHUB_SHA"]
    status, _ = api("POST", f"/repos/{repo}/git/refs", {"ref": "refs/tags/" + tag, "sha": sha})
    if status == 201:
        print(f"{tag}: reserved again at {sha[:7]}")
        return
    if status != 422:
        sys.exit(f"creating tag {tag}: HTTP {status}")
    status, ref = api("GET", f"/repos/{repo}/git/ref/tags/{tag}")
    at = (ref or {}).get("object", {}).get("sha", "")
    if at == sha:
        print(f"{tag}: at {sha[:7]}")
        return
    # Every binary of this run has the version compiled in, so it cannot
    # release under another tag.
    sys.exit(f"{tag} was taken by another run (at {at[:7] or f'HTTP {status}'}) after this one gave it back; start a new run")


# Updater manifest keys (Tauri's {os}-{arch}[-{installer}]) for each kind of
# file; only installer-specific ones for Windows and Linux, so a .deb or the
# portable .exe never picks up an installer it cannot use.
KINDS = [
    (re.compile(r"_x64-setup\.exe$"), ["windows-x86_64-nsis"]),
    (re.compile(r"_x64_[A-Za-z-]+\.msi$"), ["windows-x86_64-msi"]),
    (re.compile(r"_x86-setup\.exe$"), ["windows-i686-nsis"]),
    (re.compile(r"_x86_[A-Za-z-]+\.msi$"), ["windows-i686-msi"]),
    (re.compile(r"_amd64\.AppImage$"), ["linux-x86_64-appimage"]),
    (re.compile(r"_aarch64\.AppImage$"), ["linux-aarch64-appimage"]),
    (re.compile(r"\.app\.tar\.gz$"), ["darwin-aarch64-app", "darwin-x86_64-app", "darwin-aarch64", "darwin-x86_64"]),
]
VERSION_IN_NAME = re.compile(r"_\d+\.\d+\.\d+(?=[_.])")


def publish(folder, tag):
    repo, d = os.environ["GH_REPO"], Path(folder)
    m = re.fullmatch(r"v(\d{4})\.(\d{2})\.(\d{2})(?:\.(\d+))?", tag)
    if not m:
        sys.exit(f"not a release tag: {tag}")
    v = mapped(int(m[1]), int(m[2]), int(m[3]), int(m[4] or 0))

    for f in sorted(d.iterdir()):
        stable = VERSION_IN_NAME.sub("", f.name, count=1)
        if stable != f.name:
            if (d / stable).exists():
                sys.exit(f"{f.name} and {stable} would collide")
            f.rename(d / stable)
            print(f"{f.name} -> {stable}")

    page = f"https://github.com/{repo}/releases/tag/{tag}"
    manifests = {}
    for sig in sorted(d.glob("*.sig")):
        f = d / sig.name[: -len(".sig")]
        keys = next((k for rx, k in KINDS if rx.search(f.name)), None)
        if f.exists() and keys:
            flavor = "voiceless" if "-voiceless_" in f.name else ""
            m = manifests.setdefault(flavor, {
                "version": v["semver"],
                "notes": f"{tag}: {page}",
                "pub_date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "page": page,
                "platforms": {},
            })
            for k in keys:
                m["platforms"][k] = {
                    "signature": sig.read_text().strip(),
                    "url": f"https://github.com/{repo}/releases/download/{tag}/{f.name}",
                }
        sig.unlink()
    for flavor, m in manifests.items():
        name = "latest-voiceless.json" if flavor else "latest.json"
        (d / name).write_text(json.dumps(m, indent=2) + "\n")
        print(f"{name}: " + ", ".join(sorted(m["platforms"])))


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "version":
        version()
    elif cmd == "unreserve" and len(sys.argv) == 3:
        unreserve(sys.argv[2])
    elif cmd == "reserve" and len(sys.argv) == 3:
        reserve(sys.argv[2])
    elif cmd == "publish" and len(sys.argv) == 4:
        publish(sys.argv[2], sys.argv[3])
    else:
        sys.exit(__doc__)
