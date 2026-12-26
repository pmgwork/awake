"""Stage a draft's checksum block without changing the author's release notes."""

import argparse
import hashlib
import json
from pathlib import Path
import re


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return f"{digest.hexdigest()}  {path.name}\n"


def update_notes(body, checksums):
    # Replace only the generated fenced block. A rewritten section needs
    # review before uploading anything, so never remove free-form prose.
    heading = r"^## SHA256[ \t]*\r?$"
    matches = list(re.finditer(heading, body, re.MULTILINE))
    if not matches:
        separator = "\n\n" if body else ""
        return f"{body}{separator}## SHA256\n\n```\n{checksums}```\n"
    start = matches[0].end()
    block = re.match(r"\n(?:[ \t]*\r?\n)*```\r?\n(.*?)^```(?=\r?$)",
                     body[start:], re.MULTILINE | re.DOTALL)
    if len(matches) != 1 or not block or not all(
        re.fullmatch(r"[a-fA-F0-9]{64}\s+[*]?Awake-[\w.-]+\.(zip|dmg)", line)
        for line in block.group(1).splitlines() if line.strip()
    ):
        raise ValueError("The draft SHA256 section has been customized. Check it before replacing assets.")
    newline = "\r\n" if "\r\n" in block.group(0) else "\n"
    return body[:start + block.start(1)] + checksums.replace("\n", newline) + body[start + block.end(1):]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--notes", type=Path)
    parser.add_argument("--draft-json", type=Path)
    args = parser.parse_args()
    archive = args.archive
    sidecar = archive.with_suffix(".sha256")
    existing = False
    if args.draft_json:
        draft = json.loads(args.draft_json.read_text())
        if not draft.get("draft") or draft.get("tag_name") != "v" + archive.stem[len("Awake-"):]:
            raise ValueError("Release is no longer the expected draft")
        body = draft.get("body") or ""
        existing = any(asset["name"] == sidecar.name for asset in draft.get("assets", []))
    else:
        body = args.notes.read_text() if args.notes else ""
    if not sidecar.exists() and not existing and not re.search(r"^## SHA256[ \t]*\r?$", body, re.MULTILINE):
        return
    dmg = archive.with_suffix(".dmg")
    checksums = checksum(archive) + (checksum(dmg) if dmg.is_file() else "")
    if sidecar.exists() and sidecar.read_text().strip() != checksums.strip():
        raise ValueError(f"{sidecar.name} does not match the artifacts. Rebuild before uploading.")
    if not sidecar.exists():
        (args.output / sidecar.name).write_text(checksums)
    if args.notes or args.draft_json:
        updated = update_notes(body, checksums)
        if updated != body or not args.draft_json:
            (args.output / "notes.md").write_text(updated)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(f"error: {error}")
