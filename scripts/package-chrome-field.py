#!/usr/bin/env python3
"""Create or verify the deterministic Chrome Web Store upload ZIP."""
import argparse
import io
import json
import re
import struct
import zipfile
from hashlib import sha256
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "tools" / "chrome-field"
MANIFEST_KEYS = {
    "manifest_version", "name", "version", "minimum_chrome_version", "permissions",
    "action", "background", "content_security_policy",
}
PERMISSIONS = {"activeTab", "scripting", "nativeMessaging"}
CSP = "script-src 'self'; object-src 'none'; connect-src 'none'"


def package():
    extension = ROOT / "extension"
    manifest = json.loads((extension / "manifest.json").read_bytes())
    if set(manifest) != MANIFEST_KEYS or manifest["manifest_version"] != 3:
        raise ValueError("Manifest fields changed. Review Web Store permissions and packaging.")
    if set(manifest["permissions"]) != PERMISSIONS or len(manifest["permissions"]) != len(PERMISSIONS):
        raise ValueError("Unexpected Chrome permissions")
    if manifest["background"] != {"service_worker": "worker.js"}:
        raise ValueError("Unexpected service worker entry")
    if manifest["content_security_policy"] != {"extension_pages": CSP}:
        raise ValueError("Unexpected extension content security policy")
    version = manifest["version"]
    if not re.fullmatch(r"(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){0,3}", version):
        raise ValueError("Unexpected extension version")
    parts = [int(part) for part in version.split(".")]
    if not any(parts) or max(parts) > 65535:
        raise ValueError("Unexpected extension version")
    manifest["description"] = "Write and proofread in Chrome text fields on your Mac with NotesCopilot."
    manifest["icons"] = {"128": "icon128.png"}
    icon = (ROOT / "store-icon-128.png").read_bytes()
    if icon[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" or struct.unpack(">II", icon[16:24]) != (128, 128):
        raise ValueError("Expected the NotesCopilot 128-pixel PNG icon")

    members = {
        "manifest.json": (json.dumps(manifest, sort_keys=True, ensure_ascii=False, indent=2) + "\n").encode(),
        "field.js": (extension / "field.js").read_bytes(),
        "worker.js": (extension / "worker.js").read_bytes(),
        "icon128.png": icon,
        "LICENSE.txt": (ROOT.parent.parent / "LICENSE").read_bytes(),
    }
    raw = io.BytesIO()
    # No platform metadata, source timestamps or compressor-dependent bytes.
    with zipfile.ZipFile(raw, "w", compression=zipfile.ZIP_STORED) as archive:
        for name, data in sorted(members.items()):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)
    return raw.getvalue(), members


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("zip", type=Path)
    parser.add_argument("--verify", action="store_true", help="Check that the ZIP matches this checkout byte for byte")
    args = parser.parse_args()
    try:
        expected, members = package()
        if args.verify:
            if args.zip.read_bytes() != expected:
                raise ValueError("ZIP differs from the expected release archive")
        else:
            args.zip.parent.mkdir(parents=True, exist_ok=True)
            with args.zip.open("xb") as stream:
                stream.write(expected)
        with zipfile.ZipFile(args.zip) as archive:
            if archive.testzip() or sorted(archive.namelist()) != sorted(members):
                raise ValueError("Archive has a damaged or unexpected member")
    except (KeyError, OSError, ValueError, zipfile.BadZipFile, struct.error) as error:
        parser.exit(1, f"{error}\n")
    print(f"{sha256(expected).hexdigest()}  {args.zip.name}")
    for name, data in sorted(members.items()):
        print(f"{sha256(data).hexdigest()}  {name}")


if __name__ == "__main__":
    main()
