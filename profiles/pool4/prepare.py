"""Prepare a clean Basalt source tree for the 5060 Ti profile without touching a running service."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import tarfile
from tempfile import TemporaryDirectory

VERSION = "0.11.0"
SHA256 = "d618c4821fd89fb5324ffee363ac3adc57fb8d33d058828ec31cdcbcfe5e62bd"
URL = f"https://codeload.github.com/jesdga95/basalt/tar.gz/refs/tags/v{VERSION}"
SOURCE = f"basalt-{VERSION}"
PATCH = Path(__file__).with_name(f"{SOURCE}.patch")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="Local copy of the GitHub tag source archive")
    parser.add_argument("--dest", type=Path, default=Path("results/pool4") / SOURCE,
                        help="New directory for the patched source tree")
    args = parser.parse_args()
    dest = args.dest.absolute()
    if dest.exists() or dest.is_symlink():
        parser.error(f"Destination already exists. Choose a fresh --dest ({dest})")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=dest.parent) as tmp:
        archive = args.archive
        if archive is None:
            archive = Path(tmp) / "src.tar.gz"
            subprocess.run(["curl", "-fL", "--limit-rate", "1M", "--retry", "2", "-o", archive, URL], check=True)
        with archive.open("rb") as fh:
            if hashlib.file_digest(fh, "sha256").hexdigest() != SHA256:
                parser.error(f"SHA-256 mismatch. Expected the v{VERSION} source archive from {URL}")
            fh.seek(0)
            with tarfile.open(fileobj=fh, mode="r:gz") as tar:
                tar.extractall(tmp, filter="data")
        src = Path(tmp) / SOURCE
        with PATCH.open("rb") as patch:
            result = subprocess.run(["patch", "--batch", "--forward", "--fuzz=0", "-p1"],
                                    stdin=patch, cwd=src, capture_output=True, text=True,
                                    env=dict(os.environ, LC_ALL="C"))
        if result.returncode or "offset " in result.stdout or "fuzz " in result.stdout:
            raise SystemExit(result.stdout + result.stderr)
        src.rename(dest)
    print(f"Basalt {VERSION} + {PATCH.name} -> {dest}")


if __name__ == "__main__":
    main()
