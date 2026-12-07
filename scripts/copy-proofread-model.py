"""Copy only the exact local Core ML pack used for the v2.16.2 distribution."""

import argparse
import hashlib
import json
import shutil
from pathlib import Path


MANIFEST_SHA256 = "9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec"


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()

    manifest = (args.source / "manifest.json").read_bytes()
    if hashlib.sha256(manifest).hexdigest() != MANIFEST_SHA256:
        parser.error("unrecognized proofreading model manifest")
    files = json.loads(manifest)["files"]
    expected = {**files, "manifest.json": MANIFEST_SHA256}
    found = set()
    for path in args.source.rglob("*"):
        if path.is_symlink() or not (path.is_dir() or path.is_file()):
            parser.error("model pack must contain only regular files and directories")
        if path.is_file():
            found.add(path.relative_to(args.source).as_posix())
    if found != set(expected):
        parser.error("model pack files differ from the release manifest")
    args.destination.mkdir()
    try:
        for name, digest in expected.items():
            target = args.destination / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(args.source / name, target)
            if sha256(target) != digest:
                raise ValueError(f"model checksum mismatch for {name}")
    except BaseException:
        shutil.rmtree(args.destination)
        raise


if __name__ == "__main__":
    main()
