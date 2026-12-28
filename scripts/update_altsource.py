#!/usr/bin/env python3
"""
Update AltSource source.json with the newly built IPA's version, build number,
download URL, byte size, SHA-256 checksum, and release notes.
Compatible with BariStore, SideStore, and AltStore.
"""

import argparse
import datetime
import hashlib
import json
import os


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def main():
    parser = argparse.ArgumentParser(description="Update source.json for BariStore/SideStore/AltStore")
    parser.add_argument("--source-json", default="source.json")
    parser.add_argument("--ipa", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build-version", default="1")
    parser.add_argument("--download-url", required=True)
    parser.add_argument("--notes", default="")
    parser.add_argument("--min-os", default="16.0")
    args = parser.parse_args()

    size = os.path.getsize(args.ipa)
    digest = sha256_file(args.ipa)
    now_iso = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    with open(args.source_json, "r", encoding="utf-8") as f:
        doc = json.load(f)

    entry = {
        "version": args.version,
        "buildVersion": str(args.build_version),
        "date": now_iso,
        "localizedDescription": args.notes.strip() or f"版本 {args.version} 更新",
        "downloadURL": args.download_url,
        "size": size,
        "sha256": digest,
        "minOSVersion": args.min_os,
    }

    app = doc["apps"][0]
    existing = [v for v in app.get("versions", []) if v.get("version") != args.version]
    app["versions"] = [entry] + existing[:19]

    with open(args.source_json, "w", encoding="utf-8") as f:
        json.dump(doc, f, ensure_ascii=False, indent=2)
        f.write("\n")

    print(
        f"Updated {args.source_json}: version={args.version} ({args.build_version}), "
        f"size={size}, sha256={digest[:12]}..."
    )


if __name__ == "__main__":
    main()
