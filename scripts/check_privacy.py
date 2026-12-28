#!/usr/bin/env python3
"""Refuse personal data and secrets in this repository.

    check_privacy.py             tracked files as they are now
    check_privacy.py --staged    what the next commit would contain (used by the hook)
    check_privacy.py --history   every file version, message and author in all commits

Words only the owner knows (names, streets, servers) go one per line in the
ignored file .private/privacy-terms.txt. A match prints where and which rule,
never the matched text. Exit 1 means something was found.
"""
import argparse
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
TERMS = ROOT / ".private" / "privacy-terms.txt"
MAX_BYTES = 4 * 1024 * 1024

# Invented names that tests and documentation may use.
PEOPLE = r"(?:someone|you|user|me|name|example|sam|runner|fixture|dev|test|x|u|a)"
RULES = (
    ("home folder", r"/(?:Users|home)/(?!%s(?![\w.-]))[A-Za-z][\w.-]*" % PEOPLE),
    ("private network name", r"(?i)(?<![\w-])(?!(?:(?:[\w-]+\.)?example|your-mac)\.ts\.net)[\w-]+(?:\.[\w-]+)*\.ts\.net\b"),
    ("Apple team", r"DEVELOPMENT_TEAM\s*=\s*\"?(?!ABCDE12345)[A-Z0-9]{10}\b"),
    ("device identifier", r"\b0000[0-9A-F]{4}-[0-9A-F]{16}\b"),
    ("private key", r"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----\s+[A-Za-z0-9+/=]{16}"),
    ("access token", r"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_\w{40,}|sk-(?:ant-|proj-|or-)?[\w-]{32,}"
                     r"|AKIA[0-9A-Z]{16}|xox[abprs]-[\w-]{20,}|AIza[\w-]{35}|glpat-[\w-]{20,}|tskey-[\w-]{20,})"),
    ("signed token", r"\beyJ[\w-]{16,}\.eyJ[\w-]{16,}\.[\w-]{16,}"),
    ("e-mail address", r"(?i)\b[\w.+-]+@(?!(?:[\w-]+\.)*(?:example(?:\.\w+)?|invalid|test|localhost)\b"
                       r"|users\.noreply\.github\.com|\dx\b)"
                       r"(?:[a-z0-9-]+\.)+(?:com|org|net|nl|de|fr|uk|io|dev|ai|app|me|eu|be|sa|edu|gov|info)\b"),
)
COMPILED = tuple((name, re.compile(pattern)) for name, pattern in RULES)
AUTHOR = re.compile(r"(?i)^(?:[\w.+-]+@users\.noreply\.github\.com|noreply@github\.com)$")


def git(*args, data=None):
    return subprocess.run(("git", *args), cwd=ROOT, input=data, check=True,
                          capture_output=True).stdout


def owner_terms(path=TERMS):
    if not path.is_file():
        return ()
    words = (line.strip() for line in path.read_text(encoding="utf-8").splitlines())
    return tuple(re.compile(r"(?i)(?<![^\W_])%s(?![^\W_])" % re.escape(word))
                 for word in words if word and not word.startswith("#"))


def findings(text, terms=()):
    """(line number, rule) for every match; the matched text is never returned."""
    found = []
    for name, pattern in COMPILED + tuple(("owner's private word", term) for term in terms):
        for match in pattern.finditer(text):
            # Synthetic userinfo in URL-rejection fixtures is not an e-mail
            # address. Do not exempt those names in ordinary addresses.
            if name == "e-mail address":
                prefix = text[max(0, match.start() - 13):match.start()]
                local = match.group().partition("@")[0].lower()
                if (local == "user" and prefix.endswith("https://")) or (
                    local in ("pass", "secret") and prefix.endswith("https://user:")
                ):
                    continue
            found.append((text.count("\n", 0, match.start()) + 1, name))
    return sorted(set(found))


def readable(raw):
    if len(raw) > MAX_BYTES or b"\0" in raw[:8192]:
        return None
    return raw.decode("utf-8", "replace")


def tracked():
    for name in git("ls-files", "-z").decode().split("\0"):
        path = ROOT / name
        if name and path.is_symlink():
            yield name, name + "\n" + str(path.readlink())
        elif name and path.is_file():
            yield name, name + "\n" + (readable(path.read_bytes()) or "")


def staged():
    names = git("diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z").decode()
    for name in filter(None, names.split("\0")):
        yield name, name + "\n" + (readable(git("show", ":" + name)) or "")


def history():
    listed = git("rev-list", "--objects", "--all", "HEAD").decode("utf-8", "replace").splitlines()
    names = dict((line.partition(" ")[0], line.partition(" ")[2]) for line in listed)
    stream = git("cat-file", "--batch", data=("\n".join(names) + "\n").encode())
    at = 0
    while at < len(stream):
        end = stream.index(b"\n", at)
        oid, kind, size = stream[at:end].decode().split()
        body = stream[end + 1:end + 1 + int(size)]
        at = end + 2 + int(size)
        if kind == "blob":
            yield "%s:%s" % (oid[:9], names[oid]), names[oid] + "\n" + (readable(body) or "")


def history_names():
    # One blob may occur under several paths. `rev-list --objects` reports only
    # one path per object, so inspect commit changes separately for every name.
    raw = git("log", "--all", "HEAD", "--format=", "--name-only", "-z",
              "--root", "-m", "--no-renames")
    for name in sorted(set(filter(None, raw.decode("utf-8", "replace").split("\0")))):
        name = name.lstrip("\n")
        if name:
            yield name, name


def commits(terms):
    log = git("log", "-z", "--all", "HEAD", "--format=%H%x00%ae%x00%ce%x00%an%x00%cn%x00%B").decode("utf-8", "replace")
    fields = log.removesuffix("\0").split("\0")
    for i in range(0, len(fields), 6):
        oid, author, committer, an, cn, message = fields[i:i + 6]
        short, people = oid[:7], an + " " + cn
        initial = False
        if (author == committer == "contributors@example.invalid" and an == cn == "Coco Contributors"
                and message == "Initial Coco source release\n"):
            headers = git("cat-file", "commit", oid).split(b"\n\n", 1)[0]
            roots = git("rev-list", "--max-parents=0", "--all", "HEAD").splitlines()
            initial = b"\nparent " not in headers and roots == [oid.encode()]
        if not initial and not (AUTHOR.match(author) and AUTHOR.match(committer)):
            yield "commit " + short, 0, "author address is not a GitHub noreply address"
        for line, rule in findings("\n".join((people, author, committer, message)), terms):
            yield "commit " + short, line, rule


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--staged", action="store_true")
    scope.add_argument("--history", action="store_true")
    args = parser.parse_args(argv)
    terms, total, seen = owner_terms(), 0, 0
    source = staged() if args.staged else history() if args.history else tracked()
    for where, text in source:
        seen += 1
        for line, rule in findings(text, terms):
            total += 1
            # The name is searched as line 1, so file lines start at 2.
            location = where if not findings(where, terms) else "[private filename]"
            print("%s:%s: %s" % (location, line - 1 if line > 1 else "name", rule))
    if args.history:
        for where, text in history_names():
            for _, rule in findings(text, terms):
                total += 1
                print("[historical filename]: %s" % rule)
        for where, line, rule in commits(terms):
            total += 1
            print("%s: %s" % (where, rule))
    print("Privacy check: %d files, %d problems%s." % (
        seen, total, "" if terms else " (no private word list)"))
    return 1 if total else 0


if __name__ == "__main__":
    sys.exit(main())
