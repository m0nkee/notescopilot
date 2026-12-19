#!/usr/bin/env python3
"""Reject model payloads or unexpected large files in a NotesCopilot app bundle."""

import argparse
import plistlib
from pathlib import Path

MAX_RESOURCE_BYTES = 8 * 1024 * 1024
MAX_BUNDLE_BYTES = 24 * 1024 * 1024
MODEL_SUFFIXES = {".mlmodel", ".mlmodelc", ".mlpackage", ".safetensors", ".ckpt", ".gguf", ".ggml",
                  ".onnx", ".pt", ".pth", ".bin", ".npy", ".npz", ".tar", ".zip", ".dmg"}
BLOCKED_NAMES = {"proofreadmodel", "weights", "ollama", "vocab.txt", "context.json", "ranker.json", "direct-ranker.json"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    app = parser.parse_args().app
    total = 0
    try:
        with (app / "Contents/Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        if {"NCProofreadManifestSHA256", "NCProofreadModelRevision"} & info.keys():
            raise ValueError("Legacy embedded model metadata")
        for path in app.rglob("*"):
            if path.is_symlink() or path.name.lower() in BLOCKED_NAMES or path.suffix.lower() in MODEL_SUFFIXES:
                raise ValueError(f"Unexpected model or link in application: {path.relative_to(app)}")
            if path.is_file():
                size = path.stat().st_size
                if "Resources" in path.relative_to(app).parts and size > MAX_RESOURCE_BYTES:
                    raise ValueError(f"Oversized resource: {path.relative_to(app)}")
                total += size
            elif not path.is_dir():
                raise ValueError(f"Unexpected file type in application: {path.relative_to(app)}")
        if total > MAX_BUNDLE_BYTES:
            raise ValueError(f"Application exceeds {MAX_BUNDLE_BYTES} bytes: {total} bytes")
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
    print(f"MODEL-FREE APP OK: {total} bytes")


if __name__ == "__main__":
    main()
