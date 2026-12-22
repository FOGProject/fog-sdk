# MIT License
# Copyright (c) 2026 FOG Project
"""Record, or check, the public surface of the generated v1 Python client.

The generated client is not committed, so a new document or generator could
rename or drop a public name and change no tracked file. python/surface.txt is
the small file that shows it in review: one line for each API method, model
field and enum value.

Usage: surface.py [--check]
"""

import ast
import difflib
import sys
from pathlib import Path

PYTHON = Path(__file__).resolve().parents[1]
PACKAGE = PYTHON / "src" / "fogsdk"
SNAPSHOT = PYTHON / "surface.txt"
HEADER = """\
# The public surface of the generated v1 Python client. GENERATED, do not edit.
# Write it again with python/builders/surface.py, in the same commit as an
# intended change. A trailing * marks a required parameter or field.
"""
# The generator adds these to every method, and two variants of each method.
PLUMBING = {"self", "_request_timeout", "_request_auth", "_content_type", "_headers", "_host_index"}
VARIANTS = ("_with_http_info", "_without_preload_content")


def parameters(method):
    args = method.args
    names = [arg.arg for arg in args.posonlyargs + args.args]
    required = len(names) - len(args.defaults)
    for i, name in enumerate(names):
        if name not in PLUMBING:
            yield name + ("*" if i < required else "")


def fields(model):
    for item in model.body:
        if isinstance(item, ast.AnnAssign) and isinstance(item.target, ast.Name):
            name = item.target.id
            if name.startswith("_") or name == "model_config":
                continue
            required = item.value is None or (
                isinstance(item.value, ast.Call)
                and not item.value.args
                and not any(k.arg in ("default", "default_factory") for k in item.value.keywords)
            )
            yield f"{name}: {ast.unparse(item.annotation)}" + ("*" if required else "")
        elif isinstance(item, ast.Assign) and isinstance(item.targets[0], ast.Name):
            name = item.targets[0].id
            if not name.startswith("_") and name != "model_config":
                yield f"{name} = {ast.unparse(item.value)}"


def surface():
    lines = []
    for folder in ("api", "models"):
        for path in sorted((PACKAGE / folder).glob("*.py")):
            for node in ast.parse(path.read_text(encoding="utf-8")).body:
                if not isinstance(node, ast.ClassDef):
                    continue
                lines.append(f"{folder}.{node.name}")
                if folder == "models":
                    lines += [f"    {field}" for field in fields(node)]
                    continue
                for method in node.body:
                    if (
                        isinstance(method, ast.FunctionDef)
                        and not method.name.startswith("_")
                        and not method.name.endswith(VARIANTS)
                    ):
                        returns = ast.unparse(method.returns) if method.returns else ""
                        lines.append(f"    {method.name}({', '.join(parameters(method))}) -> {returns}")
    return lines


def main():
    if sys.argv[1:] not in ([], ["--check"]):
        sys.exit(__doc__)
    lines = surface()
    methods = sum(") -> " in line for line in lines)
    if not methods:
        sys.exit(f"No API methods in {PACKAGE}. Run the Generate stage first.")
    text = HEADER + "\n".join(lines) + "\n"
    if not sys.argv[1:]:
        SNAPSHOT.write_text(text, encoding="utf-8", newline="\n")
        print(f"wrote {SNAPSHOT}: {methods} methods")
        return
    old = SNAPSHOT.read_text(encoding="utf-8")
    if old == text:
        print(f"the surface matches: {methods} methods")
        return
    sys.stdout.writelines(
        difflib.unified_diff(old.splitlines(True), text.splitlines(True), "surface.txt", "generated", n=0)
    )
    sys.exit("The generated surface differs. If it is intended, run python/builders/surface.py.")


if __name__ == "__main__":
    main()
