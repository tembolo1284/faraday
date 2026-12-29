"""Stage the shared libraries one desk watcher needs. No base image."""
import re, shutil, subprocess, sys
from pathlib import Path

root = Path(sys.argv[1])
deps = subprocess.check_output(["ldd", root / "usr/local/bin/desk"], text=True)
if "not found" in deps:
    raise SystemExit(f"Missing runtime: {deps}")
for lib in re.findall(r"(/[^\s]+) \(0x", deps):
    dest = root / Path(lib).relative_to("/")
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy(lib, dest)
