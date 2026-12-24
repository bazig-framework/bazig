import hashlib
from pathlib import Path
import re
import subprocess
import sys
import shutil
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
FENCE = re.compile(r"^```zig( compile)?\n(.*?)^```", re.S | re.M)
FR = ROOT / "docs" / "fr"
FR_SOURCES = {
    "tutoriel.md": "docs/tutorial.md",
    "deploiement.md": "docs/deployment.md",
    "compatibilite.md": "docs/compatibility.md",
    "stabilite-api.md": "docs/api-stability.md",
    "http.md": "docs/http.md",
    "donnees.md": "docs/data.md",
    "identite.md": "docs/identity.md",
    "depannage.md": "docs/troubleshooting.md",
    "demarrage.md": "README.md",
}
SOURCE_MARKER = re.compile(r"^<!-- source-sha256: ([0-9a-f]{64}) -->$", re.M)
# shortcut: supports fenced code, inline links and ATX headings used in the guides, use a Markdown parser if the syntax expands.
CODE_FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})[^\n]*\n.*?^ {0,3}\1[`~]*[ \t]*$", re.S | re.M)
INLINE_CODE = re.compile(r"`[^`\n]+`")
LOCAL_LINK = re.compile(r"\[[^\]\n]*\]\(<?([^<>\s)]+)>?(?:\s+\"[^\"\n]*\")?\)")
HEADING = re.compile(r"^ {0,3}#{1,6}[ \t]+(.+?)[ \t]*#*[ \t]*$", re.M)

BUILD = """const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const bazig = b.dependency("bazig", .{ .target = target, .optimize = .Debug }).module("bazig");
    const all = b.step("test", "Compile every sample");
    for (samples) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .imports = &.{.{ .name = "bazig", .module = bazig }},
        });
        all.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    }
}
const samples = [_][]const u8{ %s };
"""
ZON = """.{ .name = .doc_samples, .version = "0.0.0", .fingerprint = 0xc670dfa94ff1d510,
  .minimum_zig_version = "0.17.1", .dependencies = .{ .bazig = .{ .path = "%s" } },
  .paths = .{ "build.zig", "build.zig.zon", "src" } }
"""
FORCE = "\ntest {\n    @import(\"std\").testing.refAllDecls(@This());\n}\n"


def blocks(path):
    text = path.read_text(encoding="utf8")
    for m in FENCE.finditer(text):
        yield text.count("\n", 0, m.start()) + 1, bool(m.group(1)), m.group(2)


def parses(src):
    """Syntax only: `zig fmt --stdin` parses without resolving names, so fragments may use free variables."""
    for body in (src, "fn sample() !void {\n" + src + "\n}\n"):
        if subprocess.run(["zig", "fmt", "--stdin"], input=body.encode(), capture_output=True).returncode == 0:
            return True
    return False


def markdown_anchors(path):
    anchors = set()
    for heading in HEADING.findall(CODE_FENCE.sub("", path.read_text(encoding="utf8"))):
        slug = re.sub(r"[^\w -]", "", heading.lower()).replace(" ", "-")
        anchor = slug
        suffix = 1
        while anchor in anchors:
            anchor = f"{slug}-{suffix}"
            suffix += 1
        anchors.add(anchor)
    return anchors


def french_failures(paths):
    for path in paths:
        where = path.relative_to(ROOT).as_posix()
        if not path.is_file():
            yield f"{where}: missing French guide"
            continue
        contents = path.read_text(encoding="utf8")
        if path.name in FR_SOURCES:
            source = ROOT / FR_SOURCES[path.name]
            marker = SOURCE_MARKER.search(contents)
            source_name = source.relative_to(ROOT).as_posix()
            if not marker:
                yield f"{where}: missing source-sha256 marker for {source_name}"
            elif not source.is_file():
                yield f"{where}: missing English source {source_name}"
            else:
                # read_text normalizes line endings so Windows and Linux agree on the source.
                digest = hashlib.sha256(source.read_text(encoding="utf8").encode()).hexdigest()
                if marker.group(1) != digest:
                    yield f"{where}: translation is stale; review {source_name} and update source-sha256 to {digest}"
        for link in LOCAL_LINK.findall(INLINE_CODE.sub("", CODE_FENCE.sub("", contents))):
            url = urlsplit(link)
            if url.scheme or url.netloc:
                continue
            relative = unquote(url.path)
            if relative.startswith("/"):
                target = ROOT / relative.lstrip("/")
            else:
                target = path.parent / relative if relative else path
            if not target.exists():
                yield f"{where}: broken local link {link}"
            elif url.fragment and target.suffix.lower() == ".md":
                if unquote(url.fragment) not in markdown_anchors(target):
                    yield f"{where}: broken Markdown anchor {link}"


def main(argv):
    verbose = "-v" in argv
    selected = [ROOT / "docs" / a for a in argv if not a.startswith("-")]
    files = selected or sorted((ROOT / "docs").glob("*.md"))
    french = sorted(set(FR.glob("*.md")) | {FR / name for name in FR_SOURCES})
    failures = list(french_failures([path for path in selected if path.parent == FR] if selected else french))
    parsed, compiled = 0, []
    # Inside the build root's cache so the framework is a relative path dependency.
    tmp = ROOT / ".zig-cache" / "doc-samples"
    shutil.rmtree(tmp, ignore_errors=True)
    (tmp / "src").mkdir(parents=True)
    if True:
        for path in files:
            if path.parent == FR and not path.is_file():
                continue
            for line, compile_it, src in blocks(path):
                where = f"{path.name}:{line}"
                if compile_it:
                    name = f"s{len(compiled)}"
                    (tmp / "src" / f"{name}.zig").write_text(src + FORCE, encoding="utf8")
                    compiled.append((name, where))
                elif parses(src):
                    parsed += 1
                else:
                    failures.append(f"{where}: does not parse")
        if compiled:
            (tmp / "build.zig").write_text(BUILD % ", ".join(f'"{n}"' for n, _ in compiled), encoding="utf8")
            (tmp / "build.zig.zon").write_text(ZON % "../..", encoding="utf8")
            r = subprocess.run(["zig", "build", "test"], cwd=tmp,
                               capture_output=True, text=True)
            if r.returncode:
                names = dict(compiled)
                err = r.stderr
                for n, w in compiled:
                    err = err.replace(f"src/{n}.zig", w).replace(f"src\\{n}.zig", w)
                failures.append("compile failed:\n" + "\n".join(err.splitlines()[:30]))
    print(f"{parsed} samples parse, {len(compiled)} compile, {len(failures)} failed")
    if verbose or failures:
        print("\n".join(failures))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
