#!/usr/bin/env python3
# MIT License
# Copyright (c) 2026 FOG Project
"""Check the files in dist/ before anybody can publish them.

dist/ must hold exactly one file of each kind for each client, at the version
its source says. Each archive must hold the license, and no test, fixture,
virtual environment, token or path of the build machine. Each link into this
repository must name a file that exists here. Each changelog and the README
table must state the version of its source.

Usage: ci/check-packages.py [dist]
"""

import json
import re
import sys
import tarfile
import zipfile
from pathlib import Path, PurePosixPath

REPO = Path(__file__).resolve().parents[1]

BAD_FOLDERS = {"test", "tests", "__tests__", "fixtures", "__pycache__", ".venv", "venv",
               "node_modules", ".git"}
BAD_NAMES = re.compile(
    r"(\.Tests\.ps1|\.test\.[cm]?[jt]s|^test_.*\.py|_test\.py|^conftest\.py|\.pyc|\.pdb"
    r"|^\.env|^\.npmrc|^\.pypirc)$"
)
# A FOG token, an npm token, a PyPI token, a private key.
SECRET = re.compile(rb"fog_[0-9a-fA-F]{32,}|npm_[A-Za-z0-9]{36}|pypi-[A-Za-z0-9_-]{50,}"
                    rb"|-----BEGIN [A-Z ]*PRIVATE KEY-----")


def source(path: str, pattern: str) -> str:
    found = re.search(pattern, (REPO / path).read_text(encoding="utf-8"), re.MULTILINE)
    if not found:
        sys.exit(f"No version in {path}.")
    return found.group(1)


def expected() -> dict[str, str]:
    """File name to version. Each version comes from the one place that holds it."""
    v1_ps = source("spec/generators/autorest-readme.md", r"^module-version:\s*(\S+)")
    v1_py = json.loads((REPO / "spec/generators/openapi-generator-config.json").read_text())[
        "packageVersion"]
    ps_version = source("spec/generators/v2/emit-ps.mjs", r"^const VERSION = '([^']+)'")
    ps_label = source("spec/generators/v2/emit-ps.mjs", r"^const PRERELEASE = '([^']+)'")
    v2_ps = f"{ps_version}-{ps_label}"
    v2_py = source("python-v2/src/fogsdk_v2/_version.py", r'^__version__ = "([^"]+)"')
    ts = json.loads((REPO / "typescript/package.json").read_text())["version"]
    return {
        f"FogSdk.{v1_ps}.nupkg": v1_ps,
        f"FogSdk.V2.{v2_ps}.nupkg": v2_ps,
        f"fogsdk-{v1_py}-py3-none-any.whl": v1_py,
        f"fogsdk-{v1_py}.tar.gz": v1_py,
        f"fogsdk_v2-{v2_py}-py3-none-any.whl": v2_py,
        f"fogsdk_v2-{v2_py}.tar.gz": v2_py,
        f"fogproject-sdk-{ts}.tgz": ts,
    }


# A link to a file or folder of this repository. The packages link to main.
LINK = re.compile(rb"github\.com/FOGProject/fog-sdk/(?:blob|tree)/main/([^\s\"'`<>()\[\]#?]*)")


def source_problems() -> list[str]:
    """The version that each changelog and the README table state."""
    wanted = expected()
    version = {re.match(r"(FogSdk\.V2|FogSdk|fogsdk_v2|fogsdk|fogproject-sdk)", n).group(1): v
               for n, v in wanted.items()}
    clients = {  # folder: (file name prefix, row of the README table, is a preview)
        "pwsh": ("FogSdk", "FogSdk", False),
        "python": ("fogsdk", "fogsdk", False),
        "pwsh-v2": ("FogSdk.V2", "FogSdk.V2", True),
        "python-v2": ("fogsdk_v2", "fogsdk-v2", True),
        "typescript": ("fogproject-sdk", "@fogproject/sdk", True),
    }
    found = []
    for folder, (prefix, row, preview) in clients.items():
        # The newest entry is the first "## " heading.
        newest = source(f"{folder}/CHANGELOG.md", r"^## (\S+)")
        if newest != version[prefix]:
            found.append(f"{folder}/CHANGELOG.md starts at {newest}, the source says {version[prefix]}")
        state = source("README.md", rf"^\| \[`{re.escape(row)}`\][^|]*\|[^|]*\|[^|]*\|\s*([^|]+?)\s*\|")
        want = "preview" if preview else version[prefix]
        if state != want:
            found.append(f"README.md says {state} for {row}, expected {want}")
        if preview and "-" not in version[prefix] and not re.search(r"\d(a|b|rc)\d", version[prefix]):
            found.append(f"README.md says preview for {row}, {version[prefix]} is not a pre-release")
    return found


def members(path: Path) -> dict[str, bytes]:
    if path.suffix in (".nupkg", ".whl"):
        with zipfile.ZipFile(path) as z:
            return {n: z.read(n) for n in z.namelist() if not n.endswith("/")}
    with tarfile.open(path) as t:
        return {m.name: t.extractfile(m).read() for m in t.getmembers() if m.isfile()}


def declared(name: str, files: dict[str, bytes]) -> str:
    """The version the archive says about itself."""
    if name.endswith(".nupkg"):
        text = next(v for n, v in files.items() if n.endswith(".nuspec")).decode("utf-8-sig")
        return re.search(r"<version>([^<]+)</version>", text).group(1)
    if name.endswith(".tgz"):
        return json.loads(files["package/package.json"])["version"]
    end = ".dist-info/METADATA" if name.endswith(".whl") else "/PKG-INFO"
    text = next(v for n, v in files.items() if n.endswith(end) and n.count("/") == 1)
    return re.search(rb"^Version: (\S+)", text, re.MULTILINE).group(1).decode()


def license_member(name: str, files: dict[str, bytes]) -> str | None:
    if name.endswith(".nupkg"):
        wanted = "LICENSE"
    elif name.endswith(".tgz"):
        wanted = "package/LICENSE"
    elif name.endswith(".whl"):
        return next((n for n in files if n.endswith(".dist-info/licenses/LICENSE")), None)
    else:
        return next((n for n in files if n.count("/") == 1 and n.endswith("/LICENSE")), None)
    return wanted if wanted in files else None


def local_paths() -> list[bytes]:
    paths = {str(REPO), str(Path.home())}
    # UTF-8, and the UTF-16 of a .NET assembly.
    return [p.encode(e) for p in paths if len(p) > 4 for e in ("utf-8", "utf-16-le")]


def problems(path: Path, version: str) -> list[str]:
    found = []
    files = members(path)
    says = declared(path.name, files)
    if says != version:
        found.append(f"says version {says}, the source says {version}")
    mit = license_member(path.name, files)
    if mit is None or b"MIT License" not in files[mit] or b"FOG Project" not in files[mit]:
        found.append("the LICENSE of the repository is not in it")
    # The v1 assembly holds Microsoft's MIT and Apache 2.0 code. Its notices
    # must ship, and the generator's license.txt must not.
    if path.name.startswith("FogSdk.") and not path.name.startswith("FogSdk.V2."):
        notices = files.get("THIRD-PARTY-NOTICES.txt", b"")
        for part in (b"MIT License", b"Copyright (c) Microsoft Corporation", b"Apache License",
                     b"Version 2.0, January 2004", b"Files under the MIT license",
                     b"Files under the Apache license"):
            if part not in notices:
                found.append(f"THIRD-PARTY-NOTICES.txt lacks '{part.decode()}'")
        if "license.txt" in files:
            found.append("holds license.txt")
    needles = local_paths()
    for name, data in files.items():
        parts = PurePosixPath(name).parts
        if BAD_FOLDERS.intersection(p.lower() for p in parts[:-1]) or BAD_NAMES.search(parts[-1]):
            found.append(f"holds {name}")
        if SECRET.search(data):
            found.append(f"a token or key is in {name}")
        if any(n in data for n in needles):
            found.append(f"a path of this machine is in {name}")
        for link in LINK.findall(data):
            target = link.decode("utf-8", "replace").rstrip(".,:;")
            if not (REPO / target).exists():
                found.append(f"{name} links to {target}, which is not in the repository")
    return found


def main() -> int:
    dist = Path(sys.argv[1]) if len(sys.argv) > 1 else REPO / "dist"
    wanted = expected()
    present = {p.name for p in dist.iterdir()} if dist.is_dir() else set()
    bad = [f"missing: {n}" for n in sorted(set(wanted) - present)]
    bad += [f"not expected: {n}" for n in sorted(present - set(wanted))]
    bad += source_problems()
    for name in sorted(set(wanted) & present):
        found = problems(dist / name, wanted[name])
        bad += [f"{name}: {p}" for p in found]
        if not found:
            print(f"ok  {name}  {(dist / name).stat().st_size} bytes")
    for line in bad:
        print(f"FAIL  {line}", file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
