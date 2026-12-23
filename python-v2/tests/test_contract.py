# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import re
from pathlib import Path

HERE = Path(__file__).parent


def test_every_rule_of_the_contract_has_a_test_that_names_it() -> None:
    contract = (HERE.parents[1] / "docs/v2-client-contract.md").read_text(encoding="utf-8")
    rules = re.findall(r"^- \*\*([A-Z]{2}-\d+)\*\*", contract, re.MULTILINE)
    assert len(rules) > 40
    named = {
        f"{group.upper()}-{number}"
        for file in HERE.glob("test_*.py")
        for group, number in re.findall(
            r"^def test_([a-z]{2})_(\d+)_", file.read_text(encoding="utf-8"), re.MULTILINE
        )
    }
    assert [rule for rule in rules if rule not in named] == []
