#!/usr/bin/env python3
"""Upload recorded sessions to a Hugging Face dataset repository.

Each session goes to its own folder, sessions/<leader>-<robot>/<session>/, so
uploads never overwrite each other. Before uploading, every camera's JPEG
frames are packed into one .tar per camera (lossless; the Hugging Face Hub
handles few large files better than many small ones).

    openarm upload --repo-id USER/NAME [--private] [--delete-local] [SESSION ...]

With no SESSION, every session under dora-openarm-data-collection/data/ that
is not uploaded yet is uploaded. --delete-local removes a session from this
PC only after the files on the Hub match the local files. Log in once with:
openarm hf-login
"""

import argparse
import hashlib
import json
import os
import pathlib
import shutil
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
DATA = ROOT / "dora-openarm-data-collection" / "data"
MARKER = ".uploaded.json"  # written into a session after a verified upload
CONFIG = ROOT / ".openarm-upload"  # remembers the last repository id


def find_sessions(paths):
    """Return the session directories to upload."""
    if paths:
        sessions = [pathlib.Path(p).resolve() for p in paths]
    else:
        sessions = sorted(p.parent for p in DATA.glob("*/*/metadata.yaml"))
    for session in sessions:
        if not (session / "metadata.yaml").is_file():
            sys.exit(f"Not a recorded session (no metadata.yaml): {session}")
    return sessions


def repo_folder(session):
    """sessions/<leader>-<robot>/<session> in the repository."""
    return f"sessions/{session.parent.name}/{session.name}"


def local_files(session):
    """Map repository-relative path to size for the files of a session."""
    return {
        str(path.relative_to(session)): path.stat().st_size
        for path in session.rglob("*")
        if path.is_file() and path.name != MARKER
    }


def pack(session):
    """Pack camera frames into tar archives (no-op if already packed)."""
    import openarm_dataset
    from openarm_dataset.upload import pack_cameras_as_tar

    pack_cameras_as_tar(openarm_dataset.Dataset(str(session)))


def remote_files(api, repo_id, folder):
    """Map path (relative to folder) to size for the files on the Hub."""
    files = {}
    prefix = folder + "/"
    for entry in api.list_repo_tree(repo_id, path_in_repo=folder,
                                    repo_type="dataset", recursive=True):
        if getattr(entry, "size", None) is not None and entry.path.startswith(prefix):
            files[entry.path[len(prefix):]] = entry.size
    return files


def summary(session):
    """One line describing a session."""
    import yaml

    meta = yaml.safe_load((session / "metadata.yaml").read_text())
    episodes = meta.get("episodes", [])
    good = sum(1 for e in episodes if e.get("success"))
    size = sum(local_files(session).values()) / 1e6
    return f"{len(episodes)} episodes ({good} success), {size:.0f} MB"


def main():
    """Upload sessions."""
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("sessions", nargs="*", help="Session folders (default: all)")
    parser.add_argument("--repo-id", help="USER/NAME of the dataset repository "
                        "(remembered after the first upload)")
    parser.add_argument("--private", action="store_true",
                        help="Create the repository as private if it is new")
    parser.add_argument("--delete-local", action="store_true",
                        help="Delete each session from this PC after a verified upload")
    parser.add_argument("--again", action="store_true",
                        help="Upload sessions that were uploaded before, too")
    parser.add_argument("--dry-run", action="store_true",
                        help="Show what would happen; change nothing")
    args = parser.parse_args()

    repo_id = args.repo_id or os.getenv("HF_DATASET_REPO") or (
        CONFIG.read_text().strip() if CONFIG.is_file() else None)
    if not repo_id or "/" not in repo_id:
        sys.exit("Give the dataset repository once: openarm upload --repo-id USER/NAME")

    sessions = find_sessions(args.sessions)
    todo = [s for s in sessions if args.again or not (s / MARKER).is_file()]
    done = [s for s in sessions if s not in todo]
    print(f"Repository: https://huggingface.co/datasets/{repo_id}")
    for session in done:
        print(f"  already uploaded: {session.name}  (--again to upload it again)")
    if not todo:
        print("Nothing to upload.")
        return
    for session in todo:
        print(f"  to upload: {repo_folder(session)}  {summary(session)}")
    if args.dry_run:
        print("Dry run: nothing uploaded.")
        return

    from huggingface_hub import HfApi
    from huggingface_hub.errors import HfHubHTTPError

    api = HfApi()
    try:
        user = api.whoami()["name"]
    except Exception:
        sys.exit("Not logged in to Hugging Face. Run: openarm hf-login")
    print(f"Logged in as {user}")
    api.create_repo(repo_id, repo_type="dataset", private=args.private, exist_ok=True)
    CONFIG.write_text(repo_id + "\n")

    failed = False
    for session in todo:
        folder = repo_folder(session)
        print(f"\n==> {folder}")
        pack(session)
        try:
            api.upload_folder(
                repo_id=repo_id, repo_type="dataset", folder_path=str(session),
                path_in_repo=folder, ignore_patterns=[MARKER],
                commit_message=f"Add {folder}",
            )
            local, remote = local_files(session), remote_files(api, repo_id, folder)
        except HfHubHTTPError as error:
            print(f"  upload failed: {error}")
            failed = True
            continue
        missing = sorted(p for p, size in local.items() if remote.get(p) != size)
        if missing:
            print(f"  NOT verified: {len(missing)} files differ, e.g. {missing[:3]}")
            failed = True
            continue
        digest = hashlib.sha256(json.dumps(sorted(local.items())).encode()).hexdigest()
        (session / MARKER).write_text(json.dumps(
            {"repo_id": repo_id, "folder": folder, "files": len(local),
             "bytes": sum(local.values()), "digest": digest}, indent=2))
        print(f"  uploaded and verified: {len(local)} files")
        if args.delete_local:
            shutil.rmtree(session)
            print("  deleted from this PC")
    if failed:
        sys.exit("Some sessions were not uploaded; they are still on this PC.")


if __name__ == "__main__":
    main()
