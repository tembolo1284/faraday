"""Stage the trusted paper package's Linux runtime without a base image."""
import argparse, hashlib, json, os, re, secrets, shutil, signal, socket
import struct, subprocess, sys, sysconfig, tempfile
from pathlib import Path

root = Path(sys.argv[1])
paper = root / "paper"
stdlib = Path(sysconfig.get_path("stdlib"))

def copy(path):
    dest = root / path.relative_to("/")
    if not dest.exists():
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(path, dest)

for f in stdlib.rglob("*.py"):
    if not f.is_symlink() and not {"site-packages","dist-packages","__pycache__"} & set(f.parts):
        copy(f)

tools = [Path("/bin/bash")]
tools += [Path("/usr/bin") / x for x in
          "python3 tar mkdir cp cmp cat realpath dirname sha256sum stdbuf".split()]
env = subprocess.check_output(["stdbuf", "-oL", "env"], text=True)
tools.append(Path(re.search(r"^LD_PRELOAD=(/[^\n]+)$", env, re.M)[1]))
tools += [Path(m.__file__) for m in list(sys.modules.values())
          if str(getattr(m, "__file__", "")).endswith(".so")]
for f in tools:
    copy(f)
apps = [*paper.glob("build/apps/*"), *paper.glob("target/debug/examples/*"),
        paper / "target/debug/maxwell-server"]
for f in tools + apps:
    deps = subprocess.check_output(["ldd", f], text=True)
    if "not found" in deps:
        raise SystemExit(f"Missing runtime for {f}: {deps}")
    for lib in re.findall(r"(/[^\s]+) \(0x", deps):
        copy(Path(lib))
