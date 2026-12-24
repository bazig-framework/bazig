import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
SNAPSHOT = ROOT / "api-surface.txt"
CLI = ROOT / "zig-out/bin" / ("bazig.exe" if os.name == "nt" else "bazig")
PUB = re.compile(r"^\s*pub (?:const|var|fn|inline fn|extern fn|threadlocal var)\b")
IMPORT = re.compile(r'@import\("([^"]+\.zig)"\)')


def decls(path, seen, out):
    if path in seen:
        return
    seen.add(path)
    lines = path.read_text(encoding="utf-8").splitlines()
    rel = path.relative_to(ROOT).as_posix()
    out.append(f"# {rel}")
    follow = []
    for line in lines:
        if "// internal" in line:
            continue
        if path.name == "config.zig" and re.match(r"^\w+: ", line):
            out.append(line.rstrip())
        if PUB.match(line):
            out.append(re.sub(r"\s*\{\s*$", "", line.rstrip()))
            m = IMPORT.search(line)
            if m and (path.parent / m[1]).is_file():
                follow.append((path.parent / m[1]).resolve())
    for f in follow:
        decls(f, seen, out)


def surface():
    out, seen = [], set()
    roots = [ROOT / "src/root.zig", *sorted(ROOT.glob("src/*/root.zig"))]
    for r in roots:
        decls(r, seen, out)
    env = sorted({m for p in [*ROOT.glob("src/**/*.zig"), *ROOT.glob("cli/*.zig")]
                  for m in re.findall(r'\.get\("([A-Z][A-Z_0-9]+)"\)', p.read_text(encoding="utf-8"))})
    out += ["# environment", *env]
    out += ["# bazig --help", subprocess.check_output([CLI, "--help"], text=True).replace("\r\n", "\n").rstrip()]
    return "\n".join(out) + "\n"


def main():
    now = surface()
    if "--update" in sys.argv:
        SNAPSHOT.write_text(now, encoding="utf-8", newline="\n")
        return 0
    old = SNAPSHOT.read_text(encoding="utf-8") if SNAPSHOT.is_file() else ""
    if now == old:
        return 0
    import difflib
    sys.stdout.writelines(difflib.unified_diff(old.splitlines(True), now.splitlines(True), "api-surface.txt", "current", n=0))
    print("\nPublic API changed. Review it, then run: python tests/api_surface.py --update")
    return 1


if __name__ == "__main__":
    sys.exit(main())
