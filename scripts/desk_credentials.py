"""Rules for the credentials file of the view-only desk watchers. Never prints a value."""
import base64, os, re, stat, sys
from pathlib import Path

NAMES = ["COINBASE_API_KEY_NAME", "COINBASE_API_SECRET"]
PART = r"[A-Za-z0-9_-]{1,128}"


def stop(message):
    sys.exit(f"STOP - {message}")


def entries(path):
    """Name, value and raw line of every assignment in a dotenv file."""
    found = []
    for raw in Path(path).read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        name, value = line.split("=", 1)
        found.append((name.removeprefix("export ").strip(), value.strip().strip("'\""), raw))
    return found


def check(path):
    """The file is private and holds the View-only key and nothing else."""
    file = Path(path)
    if file.is_symlink() or not file.is_file():
        stop(f"no credentials file at {file}")
    info = file.stat()
    if stat.S_IMODE(info.st_mode) not in (0o400, 0o600) or info.st_uid != os.getuid():
        stop(f"{file} must be yours with permissions 400 or 600")
    found = entries(file)
    names = sorted(name for name, _, _ in found)
    if names != NAMES:
        extra = sorted(set(names) - set(NAMES))
        if extra:
            stop(f"{file} holds more than the View-only key: {', '.join(extra)}. "
                 "A watcher must never be given a trading key")
        stop(f"{file} must hold exactly {' and '.join(NAMES)}")
    values = {name: value for name, value, _ in found}
    key, secret = (values[name] for name in NAMES)
    if not re.fullmatch(rf"{PART}|organizations/{PART}/apiKeys/{PART}", key):
        stop("the key name is not a key ID or organizations/ORG/apiKeys/KEY")
    try:
        size = len(base64.b64decode("".join(secret.split()), validate=True))
    except ValueError:
        size = -1
    if size not in (32, 64) or len(secret) > 256:
        stop("the secret is not an Ed25519 secret")
    return found


def distinct(path, other):
    """Two accepted files that do not hold the same key."""
    first, second = ({name: value for name, value, _ in check(p)} for p in (path, other))
    if any(first[name] == second[name] for name in NAMES):
        stop(f"{path} and {other} hold the same key")


def split(source, target):
    """Copy only the two View-only lines of a larger dotenv file into a private file."""
    wanted = [(name, raw) for name, _, raw in entries(source) if name in NAMES]
    rows = [raw for _, raw in wanted]
    if sorted(name for name, _ in wanted) != NAMES:
        stop(f"{source} does not hold {' and '.join(NAMES)} exactly once each")
    text = "\n".join(rows) + "\n"
    out = Path(target)
    if out.exists() or out.is_symlink():
        if out.is_symlink() or out.read_text(encoding="utf-8") != text:
            stop(f"{out} already exists and differs. Move it away first")
        print(f"{out} is already in place")
    else:
        out.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        handle = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            stream.write(text)
        print(f"Wrote {out} with the View-only key only")
    check(out)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        check(sys.argv[2])
        print(f"Credentials file accepted: {', '.join(NAMES)} and nothing else")
    elif len(sys.argv) == 4 and sys.argv[1] == "split":
        split(sys.argv[2], sys.argv[3])
    elif len(sys.argv) == 4 and sys.argv[1] == "distinct":
        distinct(sys.argv[2], sys.argv[3])
    else:
        stop("usage: desk_credentials.py check FILE | split SOURCE TARGET | distinct FILE OTHER")
