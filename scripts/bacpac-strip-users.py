#!/usr/bin/env python3
"""Writes a copy of a BACPAC without its database users, so it imports into SQL Server in Docker.

The live database is Entra-only: its users (the web app's managed identity, the admin group) are
created FROM EXTERNAL PROVIDER, which SQL Server outside Azure cannot create, so the import fails.
A local copy needs no database users at all (you connect as sa, the owner), so this removes every
SqlUser from the model together with the role memberships and permissions granted to them, and
updates the model checksum in Origin.xml that SqlPackage checks on import. Table data is copied
unchanged. The original file is never modified.

Usage: python3 -I scripts/bacpac-strip-users.py <source.bacpac> <target.bacpac>
"""

import hashlib
import re
import shutil
import sys
import xml.etree.ElementTree as ET
import zipfile

NS = "http://schemas.microsoft.com/sqlserver/dac/Serialization/2012/02"
Q = "{%s}" % NS

# Elements that only exist to give something to a user; removed with the user.
DEPENDENT_TYPES = {"SqlRoleMembership", "SqlPermissionStatement"}


def references(element):
    """Names this element points at (its References relationships)."""
    return {ref.get("Name") for ref in element.iter(Q + "References") if ref.get("Name")}


def strip_model(model_bytes):
    ET.register_namespace("", NS)
    root = ET.fromstring(model_bytes)
    model = root.find(Q + "Model")
    if model is None:
        raise SystemExit("model.xml has no Model element; is this a BACPAC?")

    users = {e.get("Name") for e in model.findall(Q + "Element") if e.get("Type") == "SqlUser"}
    removed = []
    for element in list(model.findall(Q + "Element")):
        kind = element.get("Type")
        if kind == "SqlUser" or (kind in DEPENDENT_TYPES and references(element) & users):
            model.remove(element)
            removed.append(f"{kind} {element.get('Name') or ''}".strip())

    # Anything else still pointing at a removed user (e.g. a schema owned by one) would fail the
    # import with a confusing message, so stop here and name it instead.
    left = [e.get("Name") or e.get("Type") for e in root.iter(Q + "Element") if references(e) & users]
    if left:
        raise SystemExit("These objects still reference a removed user: " + ", ".join(left))

    body = ET.tostring(root, encoding="utf-8", xml_declaration=True)
    return body, removed


def update_origin(origin_bytes, model_bytes):
    checksum = hashlib.sha256(model_bytes).hexdigest().upper()
    text = origin_bytes.decode("utf-8-sig")
    updated, count = re.subn(
        r'(<Checksum Uri="/model\.xml">)[0-9A-Fa-f]+(</Checksum>)',
        lambda m: m.group(1) + checksum + m.group(2),
        text,
    )
    if count != 1:
        raise SystemExit("Origin.xml has no model.xml checksum to update.")
    return updated.encode("utf-8")


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    source, target = sys.argv[1], sys.argv[2]

    with zipfile.ZipFile(source) as src:
        model, removed = strip_model(src.read("model.xml"))
        origin = update_origin(src.read("Origin.xml"), model)
        with zipfile.ZipFile(target, "w", compression=zipfile.ZIP_DEFLATED, allowZip64=True) as dst:
            for info in src.infolist():
                if info.filename == "model.xml":
                    dst.writestr("model.xml", model)
                elif info.filename == "Origin.xml":
                    dst.writestr("Origin.xml", origin)
                else:
                    with src.open(info) as reader, dst.open(info.filename, "w", force_zip64=True) as writer:
                        shutil.copyfileobj(reader, writer, 1024 * 1024)

    print(f"Removed {len(removed)} user-related object(s): " + (", ".join(removed) or "none"))


if __name__ == "__main__":
    main()
