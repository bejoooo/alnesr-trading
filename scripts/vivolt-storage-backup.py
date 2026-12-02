#!/usr/bin/env python3
"""Download every object from one Supabase Storage bucket, preserving paths.

Required environment:
  SUPABASE_URL
  SUPABASE_SERVICE_ROLE_KEY

Example:
  python3 scripts/vivolt-storage-backup.py product-images ./VIVOLT-BACKUP/storage

The output directory must not already exist. No files are uploaded or deleted.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

PAGE_SIZE = 1000
TIMEOUT_SECONDS = 120


def request_json(url: str, headers: dict[str, str], payload: dict[str, Any]) -> Any:
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(url, data=body, headers={**headers, "Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT_SECONDS) as response:
            return json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Storage list failed (HTTP {exc.code}): {detail}") from exc


def download_bytes(url: str, headers: dict[str, str]) -> bytes:
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT_SECONDS) as response:
            return response.read()
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Storage download failed (HTTP {exc.code}): {detail}") from exc


def safe_relative_path(parts: list[str]) -> Path:
    if not parts or any(part in ("", ".", "..") or "/" in part or "\\" in part for part in parts):
        raise RuntimeError(f"Unsafe Storage object path: {parts!r}")
    return Path(*parts)


def main() -> int:
    parser = argparse.ArgumentParser(description="Create a complete local copy of one Supabase Storage bucket.")
    parser.add_argument("bucket", help="Storage bucket name, e.g. product-images")
    parser.add_argument("output", help="New output directory; it must not already exist")
    args = parser.parse_args()

    base_url = os.environ.get("SUPABASE_URL", "").rstrip("/")
    service_key = os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "")
    if not base_url.startswith("https://") or not service_key:
        parser.error("Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY in the local environment; do not paste them into chat or commit them.")

    output = Path(args.output).expanduser()
    if output.exists():
        parser.error(f"Output directory already exists: {output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    output.mkdir(exist_ok=False)

    headers = {"apikey": service_key, "Authorization": f"Bearer {service_key}"}
    bucket_encoded = urllib.parse.quote(args.bucket, safe="")
    api_root = f"{base_url}/storage/v1"
    downloaded: list[dict[str, Any]] = []
    seen_files: set[str] = set()

    def list_all(prefix: str = "") -> None:
        offset = 0
        while True:
            endpoint = f"{api_root}/object/list/{bucket_encoded}"
            entries = request_json(
                endpoint,
                headers,
                {"prefix": prefix, "limit": PAGE_SIZE, "offset": offset, "sortBy": {"column": "name", "order": "asc"}},
            )
            if not isinstance(entries, list):
                raise RuntimeError(f"Unexpected list response for prefix {prefix!r}")
            for item in entries:
                name = item.get("name")
                if not isinstance(name, str) or name in ("", ".", "..") or "/" in name or "\\" in name:
                    raise RuntimeError(f"Unexpected Storage entry under {prefix!r}: {item!r}")
                relative = f"{prefix}{name}" if not prefix else f"{prefix}{name}"
                metadata = item.get("metadata")
                if metadata is None:
                    list_all(relative + "/")
                    continue
                if relative in seen_files:
                    raise RuntimeError(f"Duplicate Storage object returned by listing: {relative}")
                seen_files.add(relative)
                parts = relative.split("/")
                local_path = output / safe_relative_path(parts)
                local_path.parent.mkdir(parents=True, exist_ok=True)
                encoded_path = urllib.parse.quote(relative, safe="/")
                file_url = f"{api_root}/object/authenticated/{bucket_encoded}/{encoded_path}"
                content = download_bytes(file_url, headers)
                local_path.write_bytes(content)
                digest = hashlib.sha256(content).hexdigest()
                downloaded.append({
                    "path": relative,
                    "bytes": len(content),
                    "sha256": digest,
                    "storage_metadata": metadata,
                })
                print(f"Downloaded {relative} ({len(content)} bytes)")
            offset += len(entries)
            if len(entries) < PAGE_SIZE:
                break

    try:
        list_all("")
        manifest = {
            "format": "vivolt-storage-backup-v1",
            "bucket": args.bucket,
            "project_host": urllib.parse.urlparse(base_url).netloc,
            "created_at": datetime.now(timezone.utc).isoformat(),
            "file_count": len(downloaded),
            "total_bytes": sum(item["bytes"] for item in downloaded),
            "files": downloaded,
        }
        manifest_path = output / "storage-manifest.json"
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"\nCompleted: {len(downloaded)} files, {manifest['total_bytes']} bytes")
        print(f"Manifest: {manifest_path}")
        return 0
    except Exception as exc:
        print(f"\nERROR: {exc}", file=sys.stderr)
        print("This output is incomplete and must not be treated as a valid backup.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
