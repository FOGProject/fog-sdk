# MIT License
# Copyright (c) 2026 FOG Project

import platform

# The SDK's own version. The package metadata is read from this line.
__version__ = "0.1.0a1"


def user_agent(app_id: str | None) -> str:
    own = (
        f"fog-sdk-python/{__version__} python/{platform.python_version()} "
        f"({platform.system().lower()} {platform.machine()})"
    )
    return f"{app_id} {own}" if app_id else own
