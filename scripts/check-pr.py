#!/usr/bin/env python3
"""Check the form of a pull request title and description.

Form only: it cannot judge scope, duplicate work, test results or screenshots.
The title and body are untrusted, so no output ever repeats them.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from typing import NamedTuple, NoReturn

SUCCESS = "PR title and description look complete. Reviewers still check scope and duplicates."
TITLE_PROBLEM = "Title must be `type(scope): summary`, scope optional, with type one of feat, fix, perf, refactor, docs, test, build, ci, chore, style, revert. Example: fix(update): keep the rollback copy"
DESCRIPTION_PROBLEM = "Describe the change in at least 8 words outside Related work, Testing and Evidence. Example under `## Problem`: The updater leaves a partial download behind when the network drops."
PROBLEM_PROBLEM = "The Problem section is empty or a placeholder. Say what is wrong or missing and why it matters. Example: A failed download leaves a partial file behind."
CHANGES_PROBLEM = "The Changes section is empty or a placeholder. Describe the approach. Example: Download to a temporary file and rename it after verification."
ISSUE_PROBLEM = "feat, fix, perf and refactor PRs need an issue. Add `Refs DEV-12` or `Refs #12` (`Closes` only if this finishes the issue), or give a reason: `Issue: none, typo spotted while reading`."
PRS_PROBLEM = "feat, fix, perf and refactor PRs need a Related PRs answer. Search open and closed PRs, then add their links or `Related PRs: none`."
TESTING_PROBLEM = "Add test evidence: a Testing section or a `Testing:` line with at least 3 words. Example: `Testing: blood test passes` or `Testing: not run, docs only`."

TITLE = re.compile(r"(?P<type>feat|fix|perf|refactor|docs|test|build|ci|chore|style|revert)(?:\([^()\n]+\))?!?: \S.*")
NEEDS_ISSUE = {"feat", "fix", "perf", "refactor"}

LINE_START = re.compile(r"(?P<indent> *)(?P<marker>(?:[-*+]|\d{1,9}[.)])[ \t]+)?")
FENCE = re.compile(r"`{3,}|~{3,}")
INLINE_TOKEN = re.compile(r"`+|<!--")
ATX_HEADING = re.compile(r" {0,3}(#{1,6})(?=[ \t]|$)")
BOLD_LEVEL = 7
LABEL = re.compile(
    r" {0,3}(?P<bullet>[-*+] |\d{1,9}[.)] )?(?P<box>\[[ xX]\] )?(?P<bold>\*\*|__)?"
    r"(?P<name>no issue|linked issue|issues?|ticket|related or competing prs|related pull requests"
    r"|related prs?|competing prs|testing|tested|tests|verification|verified|not tested|untested)"
    r"(?P=bold)?[ \t]*:(?P=bold)?",
    re.IGNORECASE,
)
UNTESTED_LABELS = {"not tested", "untested"}
TESTED_LINE = re.compile(r" {0,3}(?:tested (?:with|on|by|using|in|locally)|verified (?:with|on|by|using|in))\b", re.IGNORECASE)
UNFINISHED = re.compile(
    r"\s*(?:(?:[-*+]|\d{1,9}[.)])\s+)?(?:\[ ?\]|(?:\[[xX]\]\s*)?(?:\*\*|__)?(?:todo|tbd|wip)(?![^\W_]))",
    re.IGNORECASE,
)
REFERENCE_LINE = re.compile(
    r" {0,3}(?:[-*+] |\d{1,9}[.)] )?"
    r"(?:close[sd]?|fix(?:es|ed)?|resolve[sd]?|refs?|references|part of|relate[sd] to|contributes to)"
    r"(?::[ \t]*|[ \t]+)(?P<target>\S+)",
    re.IGNORECASE,
)
NONE = re.compile(r"\W*none\b", re.IGNORECASE)

EVIDENCE_HEADINGS = {"evidence", "screenshots", "recording", "recordings", "performance", "benchmarks", "ui evidence", "ui or performance evidence"}
PRS_HEADING = re.compile(r"(?:related|competing|overlapping|duplicate)\b[\w /,&-]*\b(?:prs?|pull requests?)")
ISSUE_HEADING = re.compile(r"(?:(?:linked|related) )?(?:issues?|tickets?)")
RELATED_HEADING = re.compile(r"related (?:work|links|references)")
TESTING_HEADING = re.compile(
    r"(?:(?:manual|automated|how to|how i|how this was|what i) )?"
    r"(?:test|tests|tested|testing|verify|verified|verification|validation)"
    r"(?: this)?(?: (?:run|plan|results|steps|evidence|notes|instructions))?(?: (?:and|&) .+)?"
)

URL = re.compile(r"https?://[^\s<>()\[\]\"'`]+")
ISSUE_URL = re.compile(
    r"https://(?:github\.com/quiet-ghost/ghost-cast/issues/[1-9]\d*|linear\.app/[\w-]+/issue/DEV-[1-9]\d*)(?:[/?#].*)?",
    re.IGNORECASE,
)
PR_URL = re.compile(r"https://github\.com/quiet-ghost/ghost-cast/pull/[1-9]\d*(?:[/?#].*)?", re.IGNORECASE)
BARE_REF = re.compile(
    r"(?<![\w/.-])quiet-ghost/ghost-cast#[1-9]\d{0,5}(?!\w)"
    r"|(?<![\w/&#])#[1-9]\d{0,5}(?!\w)"
    r"|\b(?:DEV|GH)-[1-9]\d*\b",
    re.IGNORECASE,
)
NO_PRS_PHRASE = re.compile(
    r"\bno (?:related|competing|overlapping|duplicate)(?: (?:or|and) (?:related|competing|overlapping|duplicate))?"
    r" (?:prs?|pull requests?)\b",
    re.IGNORECASE,
)

CHECKBOX = re.compile(r"\[[ xX]?\]")
UNANSWERED = {"", "todo", "tbd", "wip", "nil", "xxx", "placeholder", "same as above", "to do", "coming soon"}
PLACEHOLDERS = UNANSWERED | {"n a", "na", "none"}


class Line(NamedTuple):
    """A visible line: HTML comments removed, `prose` also without any code."""

    text: str
    prose: str
    fenced: bool


class Block(NamedTuple):
    """Lines owned by one heading or label; `level` is 0 outside headings."""

    kind: str
    level: int
    lines: list[Line]


def visible_lines(body: str) -> list[Line]:
    """Hide what GitHub hides. An unclosed comment hides the rest; code never opens one.

    Runs in linear time because the body may be hostile.
    """
    result: list[Line] = []
    fence = ""
    depth = limit = 0  # open fence: its list item's column and its deepest closer
    item = 0  # content column of the latest list item, 0 outside lists
    in_comment = False
    for raw in body.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        start = LINE_START.match(raw)
        assert start  # every part of the pattern is optional
        indent = len(start["indent"])
        if fence:
            if indent >= depth or not raw.strip():
                marker = FENCE.match(raw, indent)
                if marker and indent <= limit and marker[0].startswith(fence) and not raw[marker.end() :].strip():
                    fence = ""
                else:
                    result.append(Line(raw, "", True))
                continue
            fence = ""  # leaving the list item ends its fence
        if not in_comment and raw.strip():
            reachable = indent <= (12 if item else 3)  # deeper is indented code
            marked = reachable and start["marker"] is not None
            if marked:
                item = start.end()
            elif not indent:
                item = 0
            column = start.end() if marked else indent
            marker = FENCE.match(raw, column)
            if reachable and marker and not (marker[0][0] == "`" and "`" in raw[marker.end() :]):
                fence = marker[0]
                depth = column if marked else item if indent >= item else 0
                limit = column + 3 if depth or column > 3 else 3
                continue

        tokens = list(INLINE_TOKEN.finditer(raw))
        closers: dict[int, int] = {}
        next_same: dict[int, int] = {}
        for token in reversed(tokens):
            if token[0][0] == "`":
                size = len(token[0])
                if size in next_same:
                    closers[token.start()] = next_same[size]
                next_same[size] = token.end()

        text: list[str] = []
        prose: list[str] = []
        position = 0
        if in_comment:
            end = raw.find("-->")
            in_comment = end < 0
            position = len(raw) if in_comment else end + 3
        for token in tokens:
            start = token.start()
            if start < position:
                continue
            if token[0] == "<!--":
                text.append(raw[position:start])
                prose.append(raw[position:start])
                end = raw.find("-->", start + 2)
                in_comment = end < 0
                position = len(raw) if in_comment else end + 3
            elif start in closers:
                text.append(raw[position : closers[start]])
                prose.append(raw[position:start] + " ")
                position = closers[start]
        text.append(raw[position:])
        prose.append(raw[position:])
        result.append(Line("".join(text), "".join(prose), False))
    return result


def parse_heading(text: str) -> tuple[int, str] | None:
    """Return level and normalised name; a bold-only line is the deepest level."""
    atx = ATX_HEADING.match(text)
    if atx:
        level, name = len(atx[1]), text[atx.end() :].strip().rstrip("#")
    else:
        name = text.strip().removesuffix(":").rstrip()
        mark = name[:2]
        if mark not in ("**", "__") or len(name) < 5 or not name.endswith(mark) or mark in name[2:-2]:
            return None
        level, name = BOLD_LEVEL, name[2:-2]
    return level, " ".join(name.strip(" \t*_").removesuffix(":").split()).lower()


def heading_kind(name: str) -> str:
    """Classify a normalised heading name; unknown names are description."""
    if len(name) > 60:
        return "description"
    # `✅ Testing` and `Testing (Linux)` read as `testing`.
    name = re.sub(r"^\W+|\s*\([^()]*\)\W*$|\W+$", "", name)
    if name in EVIDENCE_HEADINGS:
        return "evidence"
    if PRS_HEADING.fullmatch(name):
        return "prs"
    if ISSUE_HEADING.fullmatch(name):
        return "issue"
    if RELATED_HEADING.fullmatch(name):
        return "related"
    return "testing" if TESTING_HEADING.fullmatch(name) else "description"


def label_kind(name: str) -> str:
    """Classify a label name matched by LABEL."""
    name = name.lower()
    if name == "no issue":
        return "noissue"
    if "issue" in name or name == "ticket":
        return "issue"
    return "prs" if name.startswith(("related", "competing")) else "testing"


def is_content(label: re.Match[str], rest: str) -> bool:
    """True when a label-like line under a description heading is only prose."""
    kind = label_kind(label["name"])
    if kind == "testing":
        return label["bullet"] is not None
    return kind == "issue" and bool(rest.strip()) and not (NONE.match(rest) or has_issue(rest))


def testing_rest(label: re.Match[str], rest: Line) -> Line:
    """Apply what a testing label itself says: unchecked is no evidence, "untested" is."""
    if label["box"] == "[ ] ":
        return Line("", "", False)
    name = label["name"]
    if name.lower() in UNTESTED_LABELS and normalise(rest.text) not in PLACEHOLDERS and not UNFINISHED.match(rest.text):
        return rest._replace(text=f"{name}: {rest.text}")
    return rest


def opens_with_issue(prose: str) -> bool:
    """True for a line such as `Closes #N`, which ends a filled label."""
    reference = REFERENCE_LINE.match(prose)
    return reference is not None and has_issue(reference["target"])


def parse_blocks(body: str) -> tuple[list[Block], list[tuple[str, list[Line]]]]:
    """Split a body into typed blocks, plus the content under Problem and Changes."""
    section = current = Block("description", 0, [])
    blocks = [section]
    watched: list[tuple[str, list[Line]]] = []
    watch: tuple[int, list[Line]] | None = None
    filled = False  # the open label has content; a flag keeps blank runs linear
    for line in visible_lines(body):
        heading = None if line.fenced else parse_heading(line.text)
        if heading:
            level, name = heading
            kind = heading_kind(name)
            if watch and level <= watch[0]:
                watch = None
            if name in ("problem", "changes"):
                watch = (level, [])
                watched.append((name, watch[1]))
            # A sub-heading stays in its section; only "Related work" has typed parts.
            stays = level > section.level and section.kind != "description" and (section.kind != "related" or kind == "description")
            if not stays:
                section = Block(kind, level, [])
                blocks.append(section)
            current, filled = section, False
            continue

        label = None if line.fenced else LABEL.match(line.text)
        if label and section.level and section.kind == "description" and is_content(label, line.text[label.end() :]):
            label = None
        if label:
            prose = LABEL.match(line.prose)
            rest = Line(line.text[label.end() :], line.prose[prose.end() :] if prose else "", False)
            filled = bool(rest.text.strip())
            kind = label_kind(label["name"])
            current = Block(kind, 0, [testing_rest(label, rest) if kind == "testing" else rest])
            blocks.append(current)
            continue

        blank = not line.fenced and not line.text.strip()
        if filled and (blank or opens_with_issue(line.prose)):
            current = section
        filled = current is not section and (filled or bool(line.text.strip()))
        current.lines.append(line)
        if watch and current is section:
            watch[1].append(line)
    return blocks, watched


def joined(lines: list[Line]) -> str:
    """Visible content including code."""
    return "\n".join(line.text for line in lines)


def normalise(content: str) -> str:
    """Reduce content to bare lowercase words, for placeholder comparison."""
    return " ".join(re.split(r"[\W_]+", CHECKBOX.sub(" ", content).lower())).strip()


def has_issue(content: str) -> bool:
    """True for a reference to an issue of this repository or of Linear."""
    if any(ISSUE_URL.fullmatch(url.rstrip(".,;:!*_")) for url in URL.findall(content)):
        return True
    return BARE_REF.search(URL.sub(" ", content)) is not None


def declines_issue(block: Block) -> bool:
    """True for `No issue: <reason>` or `Issue: none, <reason>` with 2+ real words."""
    reason = joined(block.lines)
    if block.kind == "issue":
        none = NONE.match(reason)
        if not none:
            return False
        reason = reason[none.end() :]
    elif block.kind != "noissue":
        return False
    words = re.findall(r"[^\W\d_]{2,}", reason)
    return sum(word.lower() not in PLACEHOLDERS for word in words) >= 2


def find_pr_problems(title: str, body: str) -> list[str]:
    """Return every static problem message that applies; empty means the form is complete."""
    title = title.strip()
    conventional = TITLE.fullmatch(title)
    problems = [] if conventional else [TITLE_PROBLEM]
    blocks, watched = parse_blocks(body)

    described = "\n".join(
        line.text
        for block in blocks
        if block.kind == "description"
        for line in block.lines
        if not line.fenced and not TESTED_LINE.match(line.prose)
    )
    described = BARE_REF.sub(" ", URL.sub(" ", CHECKBOX.sub(" ", described)))
    if sum(re.search(r"[^\W\d_]", word) is not None for word in described.split()) < 8:
        problems.append(DESCRIPTION_PROBLEM)
    for name, message in (("problem", PROBLEM_PROBLEM), ("changes", CHANGES_PROBLEM)):
        if any(found == name and normalise(joined(lines)) in PLACEHOLDERS for found, lines in watched):
            problems.append(message)

    if conventional and conventional["type"] in NEEDS_ISSUE:
        referenced = has_issue(title) or any(
            has_issue("\n".join(line.prose for line in block.lines))
            for block in blocks
            if block.kind in ("description", "related", "issue", "noissue")
        )
        if not referenced and not any(declines_issue(block) for block in blocks):
            problems.append(ISSUE_PROBLEM)

        outside_code = "\n".join(line.prose for block in blocks for line in block.lines)
        prose = " ".join(line.prose for block in blocks if block.kind in ("description", "related") for line in block.lines)
        answered = (
            any(block.kind == "prs" and normalise(joined(block.lines)) not in UNANSWERED for block in blocks)
            or NO_PRS_PHRASE.search(" ".join(prose.split()))
            or any(PR_URL.fullmatch(url.rstrip(".,;:!*_")) for url in URL.findall(outside_code))
        )
        if not answered:
            problems.append(PRS_PROBLEM)

    evidence: list[str] = []
    for block in blocks:
        if block.kind == "testing":
            evidence.append(joined([line for line in block.lines if line.fenced or not UNFINISHED.match(line.text)]))
        else:
            evidence.extend(line.text for line in block.lines if TESTED_LINE.match(line.prose))
    words = sum(len(re.findall(r"[A-Za-z0-9_]+", CHECKBOX.sub(" ", part))) for part in evidence if normalise(part) not in PLACEHOLDERS)
    if words < 3:
        problems.append(TESTING_PROBLEM)
    return problems


def report(message: str) -> None:
    """Print one static message, as an annotation on GitHub Actions."""
    prefix = "::error title=PR description::" if os.environ.get("GITHUB_ACTIONS") == "true" else "check-pr: "
    print(prefix + message, file=sys.stderr)


def fail_usage(message: str) -> NoReturn:
    """Exit 2: the check could not run, which is never a pass."""
    report(message)
    raise SystemExit(2)


class Parser(argparse.ArgumentParser):
    """argparse echoes bad arguments, which may hold PR text; this one does not."""

    def error(self, message: str) -> NoReturn:
        fail_usage("Bad usage. Run with `--event PATH`, or with `--title TITLE --body-file PATH`.")


def read_event(path: str) -> tuple[str, str]:
    """Read title and body from a `pull_request` event; a null body is empty."""
    try:
        with open(path, encoding="utf-8") as file:
            pull_request = json.load(file)["pull_request"]
        title, body = pull_request["title"], pull_request["body"]
    except (OSError, ValueError, KeyError, TypeError, RecursionError):
        fail_usage("Cannot read the event file. It must be `pull_request` event JSON with a title and body.")
    if not isinstance(title, str) or not isinstance(body, (str, type(None))):
        fail_usage("Malformed event: the pull request title and body must be text.")
    return title, body or ""


def main() -> int:
    """Run exactly one mode: 0 pass, 1 problems found, 2 could not check."""
    parser = Parser(description="Check a pull request title and description.", allow_abbrev=False)
    parser.add_argument("--event", metavar="PATH", help="GitHub pull_request event JSON")
    parser.add_argument("--title", help="title to try before opening a PR")
    parser.add_argument("--body-file", metavar="PATH", help="description to try, used with --title")
    args = parser.parse_args()

    if args.event is not None and args.title is None and args.body_file is None:
        title, body = read_event(args.event)
    elif args.event is None and args.title is not None and args.body_file is not None:
        title = args.title
        try:
            with open(args.body_file, encoding="utf-8") as file:
                body = file.read()
        except (OSError, ValueError):
            fail_usage("Cannot read the body file. It must be a UTF-8 text file.")
    else:
        parser.error("exactly one mode")

    problems = find_pr_problems(title, body)
    for problem in problems:
        report(problem)
    if problems:
        return 1
    print(SUCCESS)
    return 0


if __name__ == "__main__":
    sys.exit(main())
