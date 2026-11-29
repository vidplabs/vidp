#!/usr/bin/env python3
"""Inventory the exact Homebrew kegs that supplied the copied dylibs."""
import argparse
import json
import os
import re
import subprocess
from pathlib import Path
from urllib.parse import urlsplit

from component_sources import generate

HEX_SHA = re.compile(r"[0-9a-f]{64}")
FORMULA_NAME = re.compile(r"[a-z0-9][a-z0-9@.+-]*")
GPL2_ONLY = re.compile(r"(?<![\w.-])GPL-2\.0(?:-only)?(?![\w.-])")
ZSTD_DUAL_LICENSE = "(BSD-3-Clause OR GPL-2.0-only) AND BSD-2-Clause AND MIT"
HELPER = Path(__file__).with_name("read-keg-recipe.rb")


def require(condition, why):
    if not condition:
        raise ValueError(why)


def inventory(libraries, cellar):
    kegs = {}
    for line in libraries.read_text(encoding="utf-8").splitlines():
        actual = Path(line).resolve(strict=True)
        require(actual.is_file() and actual.is_relative_to(cellar),
                f"bundled library is not in a Homebrew keg: {line}")
        parts = actual.relative_to(cellar).parts
        require(len(parts) >= 3 and FORMULA_NAME.fullmatch(parts[0]),
                f"could not resolve the bundled version for {line}")
        name, version = parts[:2]
        require(kegs.get(name, version) == version, f"multiple bundled versions of {name}")
        kegs[name] = version
    require(kegs, "no bundled Homebrew kegs")
    return dict(sorted(kegs.items()))


def installed_recipes(kegs, cellar):
    recipes, receipts = {}, {}
    for name, version in kegs.items():
        keg = cellar / name / version
        receipt_path = keg / "INSTALL_RECEIPT.json"
        recipe = keg / ".brew" / f"{name}.rb"
        for path in (receipt_path, recipe):
            require(path.is_file() and path.resolve() == path,
                    f"{name}: missing regular keg evidence at {path}")
        receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
        source = receipt.get("source", {})
        require(source.get("tap") == "homebrew/core" and source.get("spec", "stable") == "stable",
                f"{name}: receipt does not identify a stable homebrew/core keg")
        receipts[name] = receipt
        recipes[name] = str(recipe)
    # Homebrew parses the stored recipes; never substitute today's catalog metadata.
    raw = subprocess.check_output(["brew", "ruby", str(HELPER)],
                                  input=json.dumps(recipes), text=True)
    return json.loads(raw), receipts


def spreadsheet(kegs, formulas, receipts):
    yield [
        "formula", "bundled keg", "SPDX expression", "source URL",
        "source SHA-256", "formula revision", "source git ref",
        "installed recipe SHA-256", "receipt tap", "receipt Homebrew version",
        "receipt tap git head (if recorded)",
    ]
    for name, version in kegs.items():
        f = formulas[name]
        receipt = receipts[name]
        source = receipt["source"]
        require(f["pkg_version"] == version,
                f"{name}: bundled {version} does not match installed recipe {f['pkg_version']}")
        stable = source.get("versions", {}).get("stable")
        require(not stable or stable == f["stable"], f"{name}: receipt and recipe disagree on version")
        revision = f["revision"]
        require(isinstance(revision, int) and revision >= 0, f"{name}: missing revision")
        src = f["source"]
        url = src["url"]
        require(urlsplit(url).scheme == "https" and urlsplit(url).hostname, f"{name}: invalid source URL")
        checksum = src.get("checksum")
        git_ref = src.get("revision") or src.get("tag")
        require(
            bool(checksum and HEX_SHA.fullmatch(checksum)) or
            bool(not checksum and git_ref and src.get("using") in (None, "git")),
            f"{name}: no valid archive checksum or Git source ref",
        )
        license = f.get("license")
        # Select the BSD-3-Clause alternative for zstd; BSD-2-Clause and MIT still apply.
        zstd_bsd_option = name == "zstd" and license == ZSTD_DUAL_LICENSE
        require(license and (not GPL2_ONLY.search(license) or zstd_bsd_option),
                f"{name}: missing license or GPL-2.0-only expression; resolve before distribution")
        yield [name, version, license, url, checksum or "-", str(revision), git_ref or "-",
               f["recipe_sha256"], source["tap"], receipt.get("homebrew_version") or "-",
               source.get("tap_git_head") or "-"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("libraries", type=Path, help="Paths of the dylibs copied into the app")
    parser.add_argument("versions", type=Path, help="Output path for the release version index")
    parser.add_argument("--release-resources", type=Path, help="Generate and verify release source assets")
    args = parser.parse_args()
    try:
        cellar = Path(subprocess.check_output(["brew", "--cellar"], text=True).strip()).resolve(strict=True)
        kegs = inventory(args.libraries, cellar)
        formulas, receipts = installed_recipes(kegs, cellar)
        rows = list(spreadsheet(kegs, formulas, receipts))
        for row in rows:
            require(all(not any(c in value for c in "\t\r\n") for value in row),
                    "unexpected control character in keg metadata")
        args.versions.write_text("# Bundled library versions from the resolved dylib paths\n" +
                                 "".join(f"{name} {version}\n" for name, version in kegs.items()),
                                 encoding="utf-8")
        if args.release_resources:
            generate(kegs, formulas, receipts, cellar, args.release_resources, Path("Package.resolved"),
                     os.environ["VIDP_RELEASE_REPO_URL"], os.environ["VIDP_RELEASE_TAG"],
                     os.environ["VIDP_BUILD_SHA"])
        print("# Bundled Homebrew kegs; metadata from each installed recipe and receipt.")
        print("# This inventory does not replace the release’s corresponding-source links and patches.")
        for row in rows:
            print("\t".join(row))
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"source manifest: {error}\n")


if __name__ == "__main__":
    main()
