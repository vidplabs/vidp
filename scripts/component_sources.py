"""Generate corresponding-source directions from the exact keg build inputs."""

import hashlib
import json
import re
import subprocess
import tarfile
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit
from zipfile import ZIP_DEFLATED, ZipFile

HEX_SHA = re.compile(r"[0-9a-f]{64}")
GIT_SHA = re.compile(r"[0-9a-f]{40}")
# Homebrew rewrites tap_git_head on bottle pour. For those kegs use an
# audited recipe and patch, ignoring only generated bottle metadata.
CORE_RAW = "https://raw.githubusercontent.com/Homebrew/homebrew-core"
BOTTLE_BLOCK = re.compile(
    rb"^  bottle do\n"
    rb'(?:    root_url "https://[^"\\\n]+"\n|    rebuild [0-9]+\n'
    rb'|    manifest_sha256 "[0-9a-f]{64}"\n'
    rb'|    sha256 (?:cellar: (?::[a-z0-9_]+|"[^"\\\n]+"), )?'
    rb'[a-z0-9_]+:[ \t]+"[0-9a-f]{64}",?\n'
    rb'|     +[a-z0-9_]+:[ \t]+"[0-9a-f]{64}",?\n)+'
    rb"  end\n(?:\n|(?=  |end)|$)", re.MULTILINE,
)
LOCAL_PATCHES = {
    ("glib", "7352a67a6a1a15554d996d38886812e858bebbbcbf3985901724cab444ee3b3b",
     "Patches/glib/hardcoded-paths.diff"): (
        "https://raw.githubusercontent.com/Homebrew/homebrew-core/"
        "7d5406968ff7cf006dbd1a5a67fcc3274e3f2396/Patches/glib/hardcoded-paths.diff",
        "d846efd0bf62918350da94f850db33b0f8727fece9bfaf8164566e3094e80c97",
    ),
    # GLib 2.90.2: same audited patch, new stable source and recipe.
    ("glib", "a3f0dd2461f07b56abfd00d166974b9fc656c0b201045c30c9a6d2dba2045baf",
     "Patches/glib/hardcoded-paths.diff"): (
        "https://raw.githubusercontent.com/Homebrew/homebrew-core/"
        "895708bce66cee7741a8a2c96fb87c8b20943e3e/Patches/glib/hardcoded-paths.diff",
        "d846efd0bf62918350da94f850db33b0f8727fece9bfaf8164566e3094e80c97",
    ),
}


def need(ok, reason):
    if not ok:
        raise ValueError(reason)


def https_url(url):
    need(isinstance(url, str) and not re.search(r"[\s<>\\]", url), f"invalid source URL: {url!r}")
    p = urlsplit(url)
    need(p.scheme == "https" and p.hostname and "." in p.hostname
         and p.username is None and p.password is None and p.path.startswith("/")
         and (p.port is None or p.port == 443), f"invalid source URL: {url!r}")
    return p


def source_download(spec, context):
    url = spec["url"]
    p = https_url(url)
    checksum = spec.get("checksum")
    if checksum:
        need(HEX_SHA.fullmatch(checksum), f"{context}: invalid SHA-256")
        return url, checksum
    rev = spec.get("revision")
    need(rev and GIT_SHA.fullmatch(rev) and not spec.get("submodules"),
         f"{context}: source needs an archive checksum or an exact Git commit without submodules")
    if p.hostname == "github.com":
        repo = p.path.removesuffix(".git").strip("/")
    elif p.hostname == "code.videolan.org" and p.path == "/videolan/x264.git":
        repo = "mirror/x264"
    else:
        raise ValueError(f"{context}: no supported archive provider for {url}")
    need(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo),
         f"{context}: invalid Git repository")
    return f"https://github.com/{repo}/archive/{rev}.tar.gz", None


def digest(path):
    with path.open("rb") as file:
        h = hashlib.sha256()
        for block in iter(lambda: file.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def download(url, path):
    https_url(url)
    subprocess.run(
        ["curl", "--fail", "--silent", "--show-error", "--location",
         "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "20",
         "--max-time", "540", "--retry", "1", "--retry-max-time", "600",
         "--output", str(path), "--", url], check=True,
    )


def fetch_verified(url, expected, path):
    download(url, path)
    actual = digest(path)
    if expected:
        need(actual == expected, f"source SHA-256 mismatch: {url}")
    else:
        need(tarfile.is_tarfile(path), f"pinned Git source is not a tar archive: {url}")
    return actual


def verify_inputs(inputs, directory):
    def one(index, url, expected):
        dest = directory / str(index)
        return url, (fetch_verified(url, expected, dest), dest)

    with ThreadPoolExecutor(max_workers=12) as pool:
        futures = [pool.submit(one, i, url, expected)
                   for i, (url, expected) in enumerate(inputs.items())]
        return dict(task.result() for task in futures)


def recipe_without_bottle(contents):
    # Inline DATA patches are source, not bottle metadata.
    code, separator, data = contents.partition(b"\n__END__\n")
    return BOTTLE_BLOCK.sub(b"", code, count=1) + separator + data


def local_patch_source(name, filename, recipe, receipt):
    source = receipt.get("source", {})
    revision = source.get("tap_git_head")
    normalized = recipe_without_bottle(recipe)
    if (source.get("tap") == "homebrew/core" and receipt.get("poured_from_bottle") is False
            and isinstance(revision, str) and GIT_SHA.fullmatch(revision)):
        root = f"{CORE_RAW}/{revision}"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "recipe.rb"
            download(f"{root}/Formula/{name[0]}/{name}.rb", path)
            need(recipe_without_bottle(path.read_bytes()) == normalized,
                 f"{name}: installed recipe does not match recorded tap revision {revision}")
        return f"{root}/{filename}", None
    key = (name, hashlib.sha256(normalized).hexdigest(), filename)
    need(key in LOCAL_PATCHES, f"{name}: cannot verify local patch {filename}; audit the new recipe")
    return LOCAL_PATCHES[key]


def verify_pinned_patch(url, path):
    download(url, path)
    contents = path.read_bytes()
    # Only fixed Homebrew commit URLs constructed by local_patch_source use
    # this path. Reject HTML, pointers and empty responses.
    need(re.search(rb"^--- .+\n\+\+\+ .+\n@@ ", contents, re.MULTILINE),
         f"not a unified build patch: {url}")
    return hashlib.sha256(contents).hexdigest()


def generate(kegs, formulas, receipts, cellar, output, package_resolved, repo, tag, commit):
    https_url(repo)
    need(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag) and GIT_SHA.fullmatch(commit),
         "invalid release tag or build commit")
    downloads = {}
    recipes = {}
    local_patches = {}
    per_formula = {}
    pinned_patches = set()

    def record(url, checksum):
        need(downloads.get(url, checksum) == checksum, f"conflicting checksums for {url}")
        downloads[url] = checksum
        return url

    for name, version in kegs.items():
        spec = formulas[name]
        recipe = cellar / name / version / ".brew" / f"{name}.rb"
        need(digest(recipe) == spec["recipe_sha256"], f"{name}: installed recipe changed")
        recipes[f"recipes/{name}.rb"] = recipe
        url, checksum = source_download(spec["source"] | {"submodules": spec["submodules"]}, name)
        items = [("Source", record(url, checksum))]
        for resource in spec["resources"]:
            need(not resource["has_patches"], f"{name}: build resource patches require review")
            items.append((f"Build input: {resource['name']}",
                          record(*source_download(resource, name))))
        for patch in spec["patches"]:
            if patch.get("data"):
                continue  # The exact recipe archived below carries the inline patch.
            if filename := patch.get("file"):
                path = PurePosixPath(filename)
                need(not path.is_absolute() and ".." not in path.parts
                     and re.fullmatch(r"Patches/[A-Za-z0-9_.\-/]+", filename),
                     f"{name}: invalid local patch path")
                link, checksum = local_patch_source(name, filename, recipe.read_bytes(), receipts[name])
                if checksum:
                    record(link, checksum)
                else:
                    pinned_patches.add(link)
                local_patches[f"recipes/{name}/{filename}"] = link
                items.append(("Build patch", link))
            else:
                checksum = patch.get("sha256")
                need(checksum and HEX_SHA.fullmatch(checksum), f"{name}: unverified external patch")
                items.append(("Build patch", record(patch["url"], checksum)))
        per_formula[name] = items

    pin = next(p for p in json.loads(package_resolved.read_text())["pins"] if p["identity"] == "vingine")
    vingine = pin["state"]["revision"]
    need(GIT_SHA.fullmatch(vingine), "Vingine must be pinned to a Git commit")
    vu, vs = source_download({"url": pin["location"], "revision": vingine}, "Vingine")
    record(vu, vs)
    release = f"{repo}/releases/tag/{tag}"
    notes = ["## Corresponding source", "",
             f"- Vidp app and build scripts: <{repo}/tree/{commit}>",
             f"- Vingine {pin['state']['version']} at `{vingine}`: <{vu}>",
             f"- [Exact Homebrew build recipes and in-tree patches]({repo}/releases/download/{tag}/SOURCE-RECIPES.zip)",
             f"- [Release page]({release})",
             "", "### Bundled library sources", ""]
    with tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        checked = verify_inputs(downloads, directory)
        for index, url in enumerate(sorted(pinned_patches - checked.keys())):
            path = directory / f"patch-{index}"
            checked[url] = (verify_pinned_patch(url, path), path)
        with ZipFile(output / "SOURCE-RECIPES.zip", "w", compression=ZIP_DEFLATED) as kit:
            for name, path in recipes.items():
                kit.write(path, name)
            for name, url in local_patches.items():
                kit.write(checked[url][1], name)
        for name, items in per_formula.items():
            notes.append(f"- {name} {kegs[name]}")
            for title, url in items:
                notes.append(f"  - {title}: <{url}> (SHA-256 `{checked[url][0]}`)")
    (output / "COMPONENT-SOURCES.md").write_text("\n".join(notes) + "\n", encoding="utf-8")
