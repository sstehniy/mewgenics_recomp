"""Check the local PC build and optionally link only the two runtime inputs."""

import argparse
import hashlib
from pathlib import Path

GAME = Path(__file__).resolve().parents[1] / "game"
EXE = "Mewgenics.exe"
ARCHIVE = "resources.gpak"
EXE_SHA = "4127cd6a792ae528bca6f65a8873dd61789591937d87656c2b586a5e30eb77ea"
ARCHIVE_SHA = "74165b9bb8b38bb36f5d257ddf3b4ee567d0cdc7fd9c5e3c09be17f71b1a3069"
ARCHIVE_SIZE = 5_134_616_316


def check_hash(path, expected):
    with path.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256").hexdigest()
    if actual != expected:
        raise SystemExit(f"{path} does not match version 1.1.21239 (SHA-256 {actual})")


def validate(folder, full):
    for name in (EXE, ARCHIVE):
        if not (folder / name).is_file():
            raise SystemExit(f"Missing {folder / name}. Run ./setup.sh with the PC installation folder.")
    check_hash(folder / EXE, EXE_SHA)
    archive = folder / ARCHIVE
    if archive.stat().st_size != ARCHIVE_SIZE:
        raise SystemExit(f"Unexpected size for {archive}. Expected {ARCHIVE_SIZE} bytes.")
    if full:
        print("Checking the full resource archive...", flush=True)
        check_hash(archive, ARCHIVE_SHA)
    archive_check = "SHA-256" if full else "size"
    print(f"Mewgenics 1.1.21239 verified (EXE SHA-256, archive {archive_check})")


def link(folder):
    # Check both destinations before making any change. Never replace local files.
    for name in (EXE, ARCHIVE):
        target = GAME / name
        if (target.exists() or target.is_symlink()) and target.resolve() != (folder / name).resolve():
            raise SystemExit(f"Refusing to overwrite {target}. It points to a different installation.")
    GAME.mkdir(exist_ok=True)
    for name in (EXE, ARCHIVE):
        target = GAME / name
        if not target.exists():
            target.symlink_to((folder / name).resolve())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--full", action="store_true", help="hash the entire 5.1 GB archive")
    parser.add_argument("--link", type=Path, metavar="INSTALLATION")
    args = parser.parse_args()
    folder = args.link.expanduser().resolve() if args.link else GAME
    if not (folder / EXE).exists() and (folder / "Mewgenics" / EXE).is_file():
        folder = folder / "Mewgenics"
    validate(folder, args.full)
    if args.link:
        link(folder)
