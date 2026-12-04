#!/usr/bin/env python3
"""Assemble librechat.yaml from the base config and the private bots file.

librechat.yaml = librechat.base.yaml + the bots file (the items of modelSpecs.list).
A line made of indentation, "@vault-text " and a path relative to the vault root is replaced
with the text of the single ```text block of that note, indented like the label.

Exit codes: 0 - output unchanged, 10 - output written (or would be, with --check), 1 - error.
Only the standard library is required; PyYAML, when importable, enables full validation.
"""

import argparse
import os
import re
import sys
import tempfile

LABEL = "@vault-text"
LABEL_RE = re.compile(r"^( +)" + re.escape(LABEL) + r" +(\S.*?)\s*$")
LIST_TAIL = "  list:"
LEFTOVER_RE = re.compile(r"^[ \t]*" + re.escape(LABEL) + r"\b", re.MULTILINE)
BOT_RE = re.compile(r"^    - name:", re.MULTILINE)

EXIT_SAME = 0
EXIT_CHANGED = 10
EXIT_ERROR = 1


class AssembleError(Exception):
    pass


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        sys.stderr.write("error: %s\n" % message)
        sys.exit(EXIT_ERROR)


def read_text(path, what):
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except FileNotFoundError:
        raise AssembleError("%s not found: %s" % (what, path))
    except IsADirectoryError:
        raise AssembleError("%s is a directory, not a file: %s" % (what, path))
    except OSError as e:
        raise AssembleError("cannot read %s %s: %s" % (what, path, e.strerror or e))
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        raise AssembleError("%s is not valid UTF-8 (%s, byte %d): %s" % (what, e.reason, e.start, path))
    return text.replace("\r\n", "\n")


def extract_text_block(note_path, display):
    """Return the lines of the single ```text block of a note."""
    text = read_text(note_path, "note")
    blocks = []
    current = None
    in_fence = False
    for line in text.split("\n"):
        stripped = line.rstrip()
        if not in_fence:
            if stripped.startswith("```"):
                in_fence = True
                if stripped[3:].strip() == "text":
                    current = []
            continue
        if stripped == "```":
            in_fence = False
            if current is not None:
                blocks.append(current)
                current = None
            continue
        if current is not None:
            current.append(line)
    if in_fence:
        raise AssembleError("note has an unclosed code fence: %s" % display)
    if len(blocks) != 1:
        raise AssembleError("note must contain exactly one ```text block, found %d: %s" % (len(blocks), display))
    lines = blocks[0]
    for n, line in enumerate(lines, 1):
        if "\t" in line:
            raise AssembleError("tab character in the text block (line %d of the block): %s" % (n, display))
    # YAML block scalars take their indentation from the first non-empty line.
    for line in lines:
        if line.strip():
            if line[0] == " ":
                raise AssembleError(
                    "the first non-empty line of the text block starts with a space "
                    "(breaks the YAML block scalar): %s" % display
                )
            break
    if not any(line.strip() for line in lines):
        raise AssembleError("the text block is empty: %s" % display)
    return lines


def substitute(bots, notes_root):
    cache = {}
    out = []
    count = 0
    root = os.path.realpath(notes_root)
    for line in bots.split("\n"):
        m = LABEL_RE.match(line)
        if not m:
            out.append(line)
            continue
        indent, rel = m.group(1), m.group(2)
        if rel not in cache:
            full = os.path.realpath(os.path.join(root, rel))
            if full != root and not full.startswith(root + os.sep):
                raise AssembleError("path leaves the vault root: %s" % rel)
            cache[rel] = extract_text_block(full, rel)
        for text_line in cache[rel]:
            out.append(indent + text_line if text_line.strip() else "")
        count += 1
    return "\n".join(out), count


def validate(text):
    """Return the number of bots. Full check with PyYAML, a basic one without it."""
    try:
        import yaml
    except ImportError:
        yaml = None
    if yaml is None:
        sys.stderr.write("warning: PyYAML is not installed, only a basic check was done\n")
        if LEFTOVER_RE.search(text):
            raise AssembleError("%s labels are left in the assembled config" % LABEL)
        n = len(BOT_RE.findall(text))
        if n == 0:
            raise AssembleError("no bots found: expected items like '    - name: ...' after 'list:'")
        return n
    try:
        data = yaml.safe_load(text)
    except yaml.YAMLError as e:
        msg = " ".join(str(e).split())
        raise AssembleError("assembled config is not valid YAML: %s" % msg)
    specs = data.get("modelSpecs") if isinstance(data, dict) else None
    items = specs.get("list") if isinstance(specs, dict) else None
    if not isinstance(items, list) or not items:
        raise AssembleError("modelSpecs.list is missing, empty or not a list")
    names = set()
    for i, item in enumerate(items, 1):
        if not isinstance(item, dict):
            raise AssembleError("modelSpecs.list item %d is not a mapping" % i)
        name = item.get("name")
        if not isinstance(name, str) or not name.strip():
            raise AssembleError("modelSpecs.list item %d has no name" % i)
        if name in names:
            raise AssembleError("duplicate bot name: %s" % name)
        names.add(name)
        preset = item.get("preset")
        if not isinstance(preset, dict) or not preset:
            raise AssembleError("bot %s has no preset" % name)
        for key in ("endpoint", "model", "promptPrefix"):
            value = preset.get(key)
            if not isinstance(value, str) or not value.strip():
                raise AssembleError("bot %s: preset.%s is missing or empty" % (name, key))
        if LEFTOVER_RE.search(preset["promptPrefix"]):
            raise AssembleError("bot %s: %s is left in promptPrefix" % (name, LABEL))
    return len(items)


def write_atomic(path, data):
    directory = os.path.dirname(os.path.abspath(path))
    try:
        fd, tmp = tempfile.mkstemp(prefix=".librechat-", suffix=".tmp", dir=directory)
    except OSError as e:
        raise AssembleError("cannot write to %s: %s" % (directory, e.strerror or e))
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        # mkstemp creates 0600; the container may read the file as another user.
        umask = os.umask(0)
        os.umask(umask)
        os.chmod(tmp, 0o666 & ~umask)
        os.replace(tmp, path)
    except OSError as e:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise AssembleError("cannot write %s: %s" % (path, e.strerror or e))


def run(args):
    if os.path.isdir(args.out):
        raise AssembleError(
            "%s is a directory (Docker creates one when the file is missing at mount time): "
            "remove it with 'rmdir' and run again" % args.out
        )
    base = read_text(args.base, "base config")
    if base.rstrip("\n").split("\n")[-1].rstrip() != LIST_TAIL:
        raise AssembleError("base config must end with the line '%s': %s" % (LIST_TAIL, args.base))
    bots = read_text(args.bots, "bots file")
    if not bots.strip():
        raise AssembleError("bots file is empty: %s" % args.bots)
    bots, labels = substitute(bots, args.notes)
    result = base.rstrip("\n") + "\n" + bots.rstrip("\n") + "\n"
    bot_count = validate(result)
    data = result.encode("utf-8")
    try:
        with open(args.out, "rb") as f:
            same = f.read() == data
    except FileNotFoundError:
        same = False
    except OSError as e:
        raise AssembleError("cannot read %s: %s" % (args.out, e.strerror or e))
    if same:
        status = "unchanged"
    elif args.check:
        status = "would change"
    else:
        write_atomic(args.out, data)
        status = "written"
    print("bots: %d, vault texts substituted: %d, %s: %s" % (bot_count, labels, args.out, status))
    return EXIT_SAME if same else EXIT_CHANGED


def main():
    p = Parser(description="Assemble librechat.yaml from the base config and the bots file.")
    p.add_argument("--base", required=True, help="base config (ends with 'list:')")
    p.add_argument("--bots", required=True, help="bots file (items of modelSpecs.list)")
    p.add_argument("--notes", required=True, help="vault root, for @vault-text labels")
    p.add_argument("--out", required=True, help="output file")
    p.add_argument("--check", action="store_true", help="do not write; exit 10 if the output would change")
    args = p.parse_args()
    try:
        return run(args)
    except AssembleError as e:
        sys.stderr.write("error: %s\n" % e)
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
