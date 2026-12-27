# MIT License
# Copyright (c) 2026 FOG Project
"""Keep the calls of an earlier v1 client working, in a copy of the document.

Usage: v1compat.py DOCUMENT OUT

FOG renames and tightens its schemas without a change on the wire. The generator
turns both into a change of the Python API, so this undoes them before it reads.
"""

import json
import sys
from pathlib import Path

# Fields that a later document marks required. The server decides: a script can
# still create an object without one, and read an object that has none.
OPTIONAL = {
    "Filedeletequeue": "stateID",
    "Image": "imagePartitionTypeID",
    "Multicastsession": "storagegroupID",
    "Snapintask": "stateID",
    "Storagenode": "storagegroupID",
}

# FOG stores 0, 1 or 2 in these. It answers true or false for 0 and 1, and the
# number 2, but the document says boolean. A client that checks the type refuses
# the 2, and the whole answer with it. So these have no type.
UNTYPED = {
    "Imageassociation": "newest",
    "ImageassociationUpdate": "newest",
    "Task": "diskselect",
    "TaskUpdate": "diskselect",
}


def main(source, out):
    document = json.loads(Path(source).read_text(encoding="utf-8"))
    schemas = document["components"]["schemas"]

    # A document of another FOG, from -Web or -Live, may hold none of these.
    for name, field in OPTIONAL.items():
        required = schemas.get(name, {}).get("required", [])
        if field in required:
            required.remove(field)

    for name, field in UNTYPED.items():
        schemas.get(name, {}).get("properties", {}).get(field, {}).pop("type", None)

    # The generated client sends the default of each field that a script does not
    # set. In an update that would reset the field, so an update has no defaults.
    for name, schema in schemas.items():
        if name.endswith("Update"):
            for field in schema.get("properties", {}).values():
                field.pop("default", None)

    # POST /host/{id}/task has a schema of its own now. Its body stays
    # TaskRequest, with the added fields, and HostTaskRequest is a subclass, so
    # the argument task_request takes either one and a dict.
    host = schemas.get("HostTaskRequest")
    if host and "TaskRequest" in schemas:
        task = schemas["TaskRequest"]
        for field, schema in host["properties"].items():
            task["properties"].setdefault(field, schema)
        task["x-parent"] = True
        schemas["HostTaskRequest"] = {"allOf": [{"$ref": "#/components/schemas/TaskRequest"}]}
        body = document["paths"]["/host/{id}/task"]["post"]["requestBody"]
        body["content"]["application/json"]["schema"] = {"$ref": "#/components/schemas/TaskRequest"}

    Path(out).write_text(json.dumps(document), encoding="utf-8")


main(*sys.argv[1:])
