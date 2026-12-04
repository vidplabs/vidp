"""Record library drift against the stable archive selected at staging time."""

import argparse
import hashlib
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import BadZipFile, ZipFile


ARCHIVE = "vidp.app.zip"
INVENTORY = "vidp.app/Contents/Resources/licenses/VERSIONS.txt"
HEADING = "### Bundled library changes (staging snapshot)\n\n"
SCOPE = "This snapshot does not account for releases promoted after staging.\n\n"
TAG = re.compile(r"v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})")
ROW = re.compile(r"([A-Za-z0-9][A-Za-z0-9+@._-]*)\s+([A-Za-z0-9][A-Za-z0-9+~._-]*)")
CHECKSUM = re.compile(rb"([0-9a-f]{64})  vidp\.app\.zip\n?")
LIMIT = 64 * 1024


def version(tag):
    match = TAG.fullmatch(tag)
    if match is None:
        raise ValueError(f"unexpected release tag: {tag!r}")
    return tuple(int(part) for part in match.groups())


def inventory(archive, *, required):
    with ZipFile(archive) as bundle:
        entries = [item for item in bundle.infolist() if item.filename == INVENTORY]
        if not entries and not required:
            return None
        if len(entries) != 1 or entries[0].file_size > LIMIT:
            raise ValueError("missing, duplicated, or oversized bundled library inventory")
        contents = bundle.read(entries[0]).decode("utf-8")
    entries = {}
    for line in contents.splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        match = ROW.fullmatch(line)
        if match is None or match[1] in entries:
            raise ValueError("invalid or duplicated bundled library entry")
        entries[match[1]] = match[2]
    if not entries:
        raise ValueError("empty bundled library inventory")
    return entries


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as file:
        for block in iter(lambda: file.read(1024 * 1024), b""):
            sha.update(block)
    return sha.hexdigest()


def expected_checksum(path):
    with path.open("rb") as file:
        value = CHECKSUM.fullmatch(file.read(4096))
    if value is None:
        raise ValueError("invalid stable archive checksum file")
    return value[1].decode("ascii")


def report(stable_tag, stable, candidate):
    label = f"Compared with \x60{stable_tag}\x60, the stable release at staging time.\n\n"
    changes = []
    for name in sorted(stable.keys() | candidate.keys()):
        old, new = stable.get(name), candidate.get(name)
        if old == new:
            continue
        if old is None:
            changes.append(f"- Added \x60{name}\x60 \x60{new}\x60")
        elif new is None:
            changes.append(f"- Removed \x60{name}\x60 \x60{old}\x60")
        else:
            changes.append(f"- \x60{name}\x60: \x60{old}\x60 → \x60{new}\x60")
    return HEADING + label + SCOPE + ("\n".join(changes) or f"No bundled library changes relative to `{stable_tag}`.") + "\n"


def latest(repo):
    result = subprocess.run(["gh", "api", f"repos/{repo}/releases/latest"],
                            capture_output=True, check=False, timeout=60)
    if result.returncode:
        if b"(HTTP 404)" in result.stderr:
            # Distinguish an absent stable release from an inaccessible repo.
            subprocess.run(["gh", "api", "--silent", f"repos/{repo}"], check=True, timeout=60)
            return None
        raise ValueError(f"could not resolve GitHub Latest: {result.stderr.decode().strip()}")
    release = json.loads(result.stdout)
    if release["draft"] is not False or release["prerelease"] is not False:
        raise ValueError("GitHub Latest is not a published stable release")
    return release


def download_asset(repo, release, name, path):
    matches = [asset for asset in release["assets"] if asset["name"] == name]
    if len(matches) != 1:
        raise ValueError(f"expected exactly one {name} asset on {release['tag_name']}")
    asset = matches[0]
    if type(asset["id"]) is not int or asset["id"] <= 0 or asset["state"] != "uploaded":
        raise ValueError(f"invalid asset metadata for {name}")
    if name != ARCHIVE and not (0 < asset["size"] < 4096):
        raise ValueError("unexpected stable checksum file size")
    with path.open("wb") as file:
        subprocess.run(["gh", "api", "-H", "Accept: application/octet-stream",
                        f"repos/{repo}/releases/assets/{asset['id']}"],
                       stdout=file, check=True, timeout=240)
    if path.stat().st_size != asset["size"]:
        raise ValueError(f"stable release asset size mismatch: {name}")
    if asset.get("digest") and asset["digest"] != f"sha256:{digest(path)}":
        raise ValueError(f"stable release asset digest mismatch: {name}")


def compare(repo, candidate_tag, candidate_archive):
    candidate_version = version(candidate_tag)
    release = latest(repo)
    if release is None:
        inventory(candidate_archive, required=True)
        return HEADING + "Not compared: no published stable release existed at staging time.\n"
    stable_tag = release["tag_name"]
    if candidate_version <= version(stable_tag):
        return HEADING + f"Not compared: this build is not newer than \x60{stable_tag}\x60, the stable release at staging time.\n"
    current = inventory(candidate_archive, required=True)
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        checksum, archive = root / f"{ARCHIVE}.sha256", root / ARCHIVE
        download_asset(repo, release, checksum.name, checksum)
        expected = expected_checksum(checksum)
        download_asset(repo, release, archive.name, archive)
        if digest(archive) != expected:
            raise ValueError(f"stable ZIP failed the published SHA-256 check for {stable_tag}")
        previous = inventory(archive, required=False)
    if previous is None:
        return HEADING + f"Not compared: \x60{stable_tag}\x60, the stable release at staging time, has no bundled library inventory.\n"
    return report(stable_tag, previous, current)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("tag")
    parser.add_argument("archive", type=Path)
    args = parser.parse_args()
    try:
        print(compare(args.repo, args.tag, args.archive), end="")
    except (OSError, ValueError, KeyError, TypeError, BadZipFile, subprocess.SubprocessError) as exc:
        print(f"release library drift: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
