# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import os
import re
import subprocess
import sys
import typing
from pathlib import Path

import pytest

import fogsdk_v2
from fogsdk_v2 import types
from fogsdk_v2._generated.rules import PREVIEW

ROOT = Path(__file__).parents[1]
PACKAGE = ROOT / "src/fogsdk_v2"


def test_pk_1_the_version_is_its_own_and_stable_when_the_api_is() -> None:
    label = r"(a|b|rc)\d+" if PREVIEW else ""
    assert re.fullmatch(rf"\d+\.\d+\.\d+{label}", fogsdk_v2.__version__)


def imported(code: str, **environment: str) -> str:
    kept = {name: value for name, value in os.environ.items() if name != "FOG_SDK_SILENCE_PREVIEW"}
    done = subprocess.run(
        [sys.executable, "-c", code],
        env={**kept, "PYTHONPATH": str(ROOT / "src"), **environment},
        capture_output=True,
        text=True,
        check=True,
    )
    return done.stderr


def test_pk_2_the_import_says_preview_once_while_the_api_is_one() -> None:
    code = "import fogsdk_v2\nimport fogsdk_v2.types\nfrom fogsdk_v2 import FogClient"
    said = imported(code)
    if not PREVIEW:
        assert said == ""
        return
    assert said.count("FutureWarning: fogsdk_v2 is a preview") == 1
    # It points at the import and not at this package.
    assert said.startswith("<string>:1:")
    assert "preview" not in imported(code, FOG_SDK_SILENCE_PREVIEW="0")
    assert "preview" in imported(code, FOG_SDK_SILENCE_PREVIEW="")


def test_pk_2_the_package_text_says_preview_while_the_api_is_one() -> None:
    project = (ROOT / "pyproject.toml").read_text(encoding="utf-8")
    description = re.search(r"^description = .*", project, re.MULTILINE)
    assert description
    for text in (
        description.group(),
        (ROOT / "README.md").read_text(encoding="utf-8")[:200],
        fogsdk_v2.__doc__ or "",
    ):
        assert ("preview" in text.lower()) is PREVIEW


def test_pk_3_the_package_ships_its_types() -> None:
    assert (PACKAGE / "py.typed").exists()


def test_the_public_names() -> None:
    assert fogsdk_v2.__all__ == [
        "ClientCredentials",
        "Credential",
        "File",
        "FogApiError",
        "FogAuthenticationError",
        "FogClient",
        "FogConflictError",
        "FogConnectionError",
        "FogError",
        "FogIdempotencyError",
        "FogNotFoundError",
        "FogPermissionError",
        "FogPluginError",
        "FogPreconditionFailedError",
        "FogRateLimitError",
        "FogRequestError",
        "FogServerError",
        "FogTimeoutError",
        "FogValidationError",
        "FogWebhookSignatureError",
        "ListPage",
        "NotModified",
        "Pager",
        "Result",
        "StaticToken",
        "TokenAnswer",
        "TokenContext",
        "UntypedResource",
        "__version__",
        "is_known_event",
        "verify_webhook",
    ]
    assert all(hasattr(fogsdk_v2, name) for name in fogsdk_v2.__all__)
    # Nothing else is there without an underscore, but the public module.
    others = {name for name in vars(fogsdk_v2) if not name.startswith("_")}
    assert others - set(fogsdk_v2.__all__) <= {"types"}


def test_the_types_can_be_read_at_run_time() -> None:
    assert {"Host", "HostCreate", "HostPatch", "FogEvent", "ProblemCode"} <= set(types.__all__)
    for name in types.__all__:
        value = getattr(types, name)
        if isinstance(value, type):
            typing.get_type_hints(value)


@pytest.mark.parametrize("folder", ["src", "tests"])
def test_every_source_file_has_the_license_header(folder: str) -> None:
    files = list((ROOT / folder).rglob("*.py"))
    assert len(files) > 5
    for file in files:
        head = file.read_text(encoding="utf-8")[:200]
        assert "# MIT License\n# Copyright (c) 2026 FOG Project\n" in head, file
