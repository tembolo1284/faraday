"""Offline Gate 4 rehearsal. Never boot a restored venue."""

import hashlib
import json
from pathlib import Path
import re
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile

SRC, BIN, OUT = (Path(s).resolve(strict=True) for s in sys.argv[1:4])
IMAGE = sys.argv[4] if len(sys.argv) == 5 else None
CAT = Path(__file__).resolve().parents[1] / "fixtures/gate2-btc-usd.txt"
TEST = SRC / "tests/e2e/managed_report_replay.py"
FILES = ("catalog", "venue/venue.identity", "venue/venue.checkpoint",
         "venue/shard-00.journal")


def require(ok, msg):
    if not ok:
        raise RuntimeError(msg)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def invoke(base, tool, *args, image=None):
    cmd = [BIN / tool]
    if image:
        cmd = ["docker", "run", "--rm", "--network=none", "--read-only",
               "--cap-drop=ALL", "--security-opt=no-new-privileges",
               "--user", f"{base.stat().st_uid}:{base.stat().st_gid}",
               "--mount", f"type=bind,src={base},dst=/case,readonly",
               "--workdir", "/case", "--entrypoint", "/usr/local/bin/" + tool, image]
    return subprocess.check_output(cmd + list(args), cwd=base, text=True, timeout=45)


def audit(base, image=None):
    check = invoke(base, "planck-checkpoint", "--verify", "--journal", "venue", image=image)
    state = invoke(base, "planck-state-audit", "--journal", "venue", "--symbols", "1",
                   "--shards", "1", "--orders", "1024", "--instruments", "catalog", image=image)
    replay = invoke(base, "planck-replay", "--file", FILES[-1], "--dump", image=image)
    match = re.match(r"audit_version=1 history=([0-9a-f]{32}) generation=2\n", state)
    require(match and check.startswith(f"history={match[1]} checkpoint_generation=2 current_generation=2\n")
            and " appended=0 " in check and check.endswith("checkpoint verified\n")
            and " reports=5 events=3 trades=1 resting=0\n" in state
            and state.endswith("state audit verified\n")
            and " new_orders=2 " in replay and replay.endswith("intact\n"), "unexpected venue state")
    return dict(history=match[1], checkpoint=check, audit=state, replay=replay)


def digests(root):
    return {f: sha(root / f) for f in FILES}


def verify(root, expected):
    if digests(root) != expected:
        raise ValueError("recovery set mismatch")


def trial(work, death, other):
    root = work / death.name
    root.mkdir()
    runpy.run_path(str(TEST))["test"](BIN, root, death)
    require((root / "catalog").read_bytes() == CAT.read_bytes(), "wrong BTC catalog")
    invoke(root, "planck-checkpoint", "--capture", "--journal", "venue", "--shards", "1")
    before = audit(root)
    expected = digests(root)
    archive = root / "archive"
    for name in FILES:
        dest = archive / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, dest)
    verify(archive, expected)
    manifest = archive / "manifest.json"
    manifest.write_text(json.dumps(expected, sort_keys=True))
    seal = sha(manifest)

    def restore(src, target):
        frozen = src / "manifest.json"
        if sha(frozen) != seal:
            raise ValueError("manifest changed")
        hashes = json.loads(frozen.read_bytes())
        require(set(hashes) == set(FILES), "incomplete manifest")
        target.mkdir()
        (target / "venue").mkdir()
        for name in FILES:
            shutil.copyfile(src / name, target / name)
        verify(target, hashes)
        (target / "venue/venue.identity.lock").touch(exist_ok=False)

    copy = root / "restored"
    restore(archive, copy)
    require(audit(copy) == before, "native audit mismatch")
    if IMAGE:
        require(audit(copy, IMAGE) == before, "image audit mismatch")
    verify(copy, expected)

    rejected = []
    for fault in ("manifest", "missing", "short", "catalog", "identity", "mixed"):
        if fault == "mixed" and other is None:
            continue
        bad = root / ("bad-" + fault)
        shutil.copytree(archive, bad)
        journal = bad / FILES[-1]
        if fault == "manifest":
            (bad / "manifest.json").write_text("{}")
        elif fault == "missing":
            journal.unlink()
        elif fault == "short":
            journal.write_bytes(journal.read_bytes()[:-1])
        elif fault == "mixed":
            shutil.copyfile(other / FILES[1], bad / FILES[1])
        else:
            path = bad / FILES[0 if fault == "catalog" else 1]
            path.write_bytes(path.read_bytes() + b"x")
        try:
            restore(bad, root / ("check-" + fault))
        except (FileNotFoundError, ValueError):
            rejected.append(fault)
        else:
            raise RuntimeError("accepted " + fault)
    verify(root, expected)
    print(death.name, before["history"], "restored, rejected", rejected)
    return dict(mode=death.name, manifest_sha256=seal, inputs=expected,
                evidence=before, rejected=rejected), copy


require(sha(TEST) == "f713e686a470b5e96ca02d600eefc61bab550231d133b5b63117899722741690",
        "unexpected Planck rehearsal")
require(sha(CAT) == "78f311fff7437b5a56cfd4c6e2486036293f1593725cc7a4fdb7f39e7bb652c5",
        "unexpected catalog")
with tempfile.TemporaryDirectory() as temp:
    first, prior = trial(Path(temp), signal.SIGTERM, None)
    second, _ = trial(Path(temp), signal.SIGKILL, prior)
    require(first["evidence"]["history"] != second["evidence"]["history"], "reused history")

report = dict(schema="faraday-local-restore-v1", runs=[first, second],
              maintenance_image=IMAGE, release=(OUT / "source.txt").read_text().splitlines(),
              aws_verified=False, gate4_closed=False, live_trading=False)
with (OUT / "report.json").open("x") as f:
    json.dump(report, f, indent=2, sort_keys=True)
    f.write("\n")
print("Local paper restore passed", OUT / "report.json")
