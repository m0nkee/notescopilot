#!/usr/bin/env python3
"""Build and verify the independent, byte-range addressable proofreading model release."""

import argparse
import hashlib
import json
import subprocess
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INDEX = ROOT / "resources/proofread-model-index.json"
VERSION = "macbert-csc-domain-context-v3"
MANIFEST_SHA256 = "9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec"
ARCHIVE = f"NotesCopilot-ProofreadModel-{VERSION}.tar"
RELEASE_TAG = "proofread-model-v1"


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest() if hasattr(hashlib, "file_digest") else stream_sha256(stream)


def stream_sha256(stream):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


def regular_files(root):
    if root.is_symlink() or not root.is_dir():
        raise ValueError(f"Expected a model directory: {root}")
    files = {}
    for path in root.rglob("*"):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError(f"Unexpected file type: {path}")
        if path.is_file():
            files[path.relative_to(root).as_posix()] = path
    return files


def build(source, output, proposed_index):
    files = regular_files(source)
    manifest = files["manifest.json"]
    if sha256(manifest) != MANIFEST_SHA256:
        raise ValueError("Unrecognized source model manifest")
    raw = json.loads(manifest.read_bytes())
    expected = {**raw["files"], "manifest.json": MANIFEST_SHA256}
    if raw["revision"] != VERSION or files.keys() != expected.keys():
        raise ValueError("Model paths or revision differ from the pinned manifest")
    for name, path in files.items():
        if sha256(path) != expected[name]:
            raise ValueError(f"Source checksum mismatch: {name}")
    inputs = {f"ProofreadModel/{name}": path for name, path in files.items()}
    inputs.update({f"ProofreadLicenses/{name}": path for name, path in regular_files(ROOT / "licenses/proofreading").items()})

    archive = output / ARCHIVE
    index = output / f"{ARCHIVE}.manifest.json"
    checksum = output / f"{ARCHIVE}.sha256"
    for path in (archive, index, checksum):
        if path.exists() or path.is_symlink():
            raise ValueError(f"Output already exists: {path}")
    with tarfile.open(archive, "x", format=tarfile.USTAR_FORMAT) as tar:
        for name, path in sorted(inputs.items()):
            entry = tarfile.TarInfo(name)
            entry.mode = 0o644
            entry.size = path.stat().st_size
            with path.open("rb") as stream:
                tar.addfile(entry, stream)
    with tarfile.open(archive, "r:") as tar:
        entries = [{"path": entry.name, "offset": entry.offset_data, "size": entry.size,
                    "sha256": stream_sha256(tar.extractfile(entry))} for entry in tar]
    for entry in entries:
        name = entry["path"].removeprefix("ProofreadModel/")
        if name in expected and entry["sha256"] != expected[name]:
            raise ValueError(f"Copied model data changed: {name}")
    metadata = {"format": 1, "revision": VERSION, "releaseTag": RELEASE_TAG, "archive": ARCHIVE,
                "size": archive.stat().st_size, "sha256": sha256(archive), "modelManifestSHA256": MANIFEST_SHA256,
                "entries": entries}
    index_bytes = (json.dumps(metadata, indent=2) + "\n").encode()
    if not proposed_index and index_bytes != INDEX.read_bytes():
        raise ValueError("Generated index differs from the application index")
    with index.open("xb") as stream:
        stream.write(index_bytes)
    with checksum.open("x") as stream:
        stream.write(f'{metadata["sha256"]}  {archive.name}\n')
    print(f'{archive}  {metadata["size"]} bytes  SHA-256 {metadata["sha256"]}')
    print(f'{index}  SHA-256 {sha256(index)}')


def verify(archive, index):
    if index.read_bytes() != INDEX.read_bytes():
        raise ValueError("Index differs from the application index")
    metadata = json.loads(index.read_bytes())
    if archive.stat().st_size != metadata["size"] or sha256(archive) != metadata["sha256"]:
        raise ValueError("Archive size or SHA-256 differs from its index")
    with tarfile.open(archive, "r:") as tar:
        entries = [{"path": entry.name, "offset": entry.offset_data, "size": entry.size,
                    "sha256": stream_sha256(tar.extractfile(entry))} for entry in tar if entry.isreg()]
    if entries != metadata["entries"]:
        raise ValueError("Archive entries differ from their index")
    print(f'Verified {archive} ({len(entries)} files, SHA-256 {metadata["sha256"]})')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    create = commands.add_parser("build")
    create.add_argument("source", type=Path)
    create.add_argument("output", type=Path)
    create.add_argument("--propose-index", action="store_true", help="Create an index for review without using the checked-in index")
    check = commands.add_parser("verify")
    check.add_argument("archive", type=Path)
    check.add_argument("index", type=Path)
    stage = commands.add_parser("stage", help="Create an independent draft prerelease using gh")
    stage.add_argument("output", type=Path)
    stage.add_argument("--target", required=True, help="Reviewed Git commit to tag")
    args = parser.parse_args()
    try:
        if args.action == "build":
            args.output.mkdir(parents=True, exist_ok=True)
            build(args.source, args.output, args.propose_index)
        elif args.action == "verify":
            verify(args.archive, args.index)
        else:
            archive = args.output / ARCHIVE
            index = args.output / f"{ARCHIVE}.manifest.json"
            checksum = args.output / f"{ARCHIVE}.sha256"
            verify(archive, index)
            if checksum.read_text() != f"{sha256(archive)}  {archive.name}\n":
                raise ValueError("Detached checksum does not match the archive")
            subprocess.run(["gh", "release", "create", RELEASE_TAG, str(archive), str(index), str(checksum),
                            "--repo", "m0nkee/notescopilot", "--target", args.target, "--draft", "--prerelease",
                            "--latest=false", "--title", f"NotesCopilot proofreading model {VERSION}",
                            "--notes", "Independent Apple Silicon proofreading model and its source notices. "
                                       "Import the verified TAR from the local proofreading settings."], check=True)
    except (ValueError, OSError, KeyError, tarfile.TarError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
