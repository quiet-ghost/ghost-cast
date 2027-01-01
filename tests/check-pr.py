"""Tests for scripts/check-pr.py. Run: python3 -I -B tests/check-pr.py"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "check-pr.py"
TEMPLATE = ROOT / ".github" / "pull_request_template.md"

spec = importlib.util.spec_from_file_location("check_pr", SCRIPT)
assert spec and spec.loader
check_pr = importlib.util.module_from_spec(spec)
sys.modules["check_pr"] = check_pr
spec.loader.exec_module(check_pr)

find = check_pr.find_pr_problems

FEAT = "feat(cli): add an update status line"
DESC = "Stop the updater from leaving partial downloads behind after a dropped connection."
PRS = "Related PRs: none"
TESTED = "Testing: blood test passes"
GOOD = """## Problem

The updater leaves a partial download behind when the network drops.

## Changes

Download to a temporary file and rename it only after verification.

## Related work

Issue: DEV-12
Related PRs: none

## Testing

`blood test` passes on Linux.

## Evidence
"""
ALL_FEAT_PROBLEMS = [
    check_pr.DESCRIPTION_PROBLEM,
    check_pr.PROBLEM_PROBLEM,
    check_pr.CHANGES_PROBLEM,
    check_pr.ISSUE_PROBLEM,
    check_pr.PRS_PROBLEM,
    check_pr.TESTING_PROBLEM,
]


def body_of(*parts: str) -> str:
    return "\n\n".join(parts)


class PassingBodies(unittest.TestCase):
    def test_full_body(self) -> None:
        self.assertEqual(find(FEAT, GOOD), [])

    def test_crlf(self) -> None:
        self.assertEqual(find(FEAT, GOOD.replace("\n", "\r\n")), [])

    def test_short_cli_bodies(self) -> None:
        refs = ["Refs DEV-12", "Refs #12", "https://github.com/quiet-ghost/ghost-cast/issues/12"]
        for ref in refs:
            with self.subTest(ref=ref):
                self.assertEqual(find(FEAT, f"{DESC}\n\n{ref}\n{PRS}\n{TESTED}"), [])

    def test_docs_needs_no_issue_or_related_prs(self) -> None:
        body = body_of("Clarify how to install the pinned toolchain before running checks.", "Testing: not run, docs only")
        self.assertEqual(find("docs: explain the toolchain", body), [])

    def test_comment_marker_in_code_is_not_a_comment(self) -> None:
        for code in ["Keep `<!--` visible in the parsed description.", "```html\n<!--\n```"]:
            with self.subTest(code=code):
                self.assertEqual(find(FEAT, body_of(code, GOOD)), [])


class Titles(unittest.TestCase):
    def test_every_type(self) -> None:
        types = "feat fix perf refactor docs test build ci chore style revert".split()
        for kind in types:
            for title in (f"{kind}: do it", f"{kind}(cli): do it", f"{kind}!: do it", f"{kind}(cli)!: do it"):
                with self.subTest(title=title):
                    self.assertEqual(find(title, GOOD), [])

    def test_bad_titles(self) -> None:
        titles = ["", "Add capture", "feat:no space", "Feat: caps", "feat(): x", "feature: x", "feat (cli): x", "feat: "]
        for title in titles:
            with self.subTest(title=title):
                self.assertEqual(find(title, GOOD), [check_pr.TITLE_PROBLEM])


class Template(unittest.TestCase):
    headings = ["## Problem", "## Changes", "## Related work", "## Testing", "## Evidence"]
    labels = ["Issue:", "Related PRs:"]

    def read(self) -> str:
        template = TEMPLATE.read_text(encoding="utf-8")
        visible = re.sub(r"<!--.*?-->", "", template, flags=re.DOTALL)
        for line in self.headings + self.labels:
            with self.subTest(line=line):
                self.assertRegex(visible, rf"(?m)^{re.escape(line)}")
        return template

    def test_blank_template_fails(self) -> None:
        self.assertEqual(find(FEAT, self.read()), ALL_FEAT_PROBLEMS)

    def test_filled_template_passes(self) -> None:
        filled = re.sub(r"<!--.*?-->", "", self.read(), flags=re.DOTALL)
        answers = {
            "## Problem": "## Problem\n\nThe updater leaves a partial download behind when the network drops.",
            "## Changes": "## Changes\n\nDownload to a temporary file and rename it after verification.",
            "Issue:": "Issue: DEV-12",
            "Related PRs:": "Related PRs: none",
            "## Testing": "## Testing\n\n`blood test` passes on Linux.",
        }
        for line, answer in answers.items():
            filled = re.sub(rf"(?m)^{re.escape(line)}[^\n]*$", lambda _: answer, filled, count=1)
        self.assertEqual(find(FEAT, filled), [])


class Sections(unittest.TestCase):
    def test_empty_and_placeholder_sections(self) -> None:
        contents = ["", "<!-- a long explanation hidden in a comment -->", "TBD", "TODO.", "N/A", "- [ ]", "- [x]", "_none_", "coming soon"]
        for content in contents:
            for heading, problem in (("Problem", check_pr.PROBLEM_PROBLEM), ("Changes", check_pr.CHANGES_PROBLEM)):
                with self.subTest(heading=heading, content=content):
                    body = body_of(f"## {heading}", content, "## Notes", DESC, "Refs #1", PRS, TESTED)
                    self.assertEqual(find(FEAT, body), [problem])

    def test_sub_headings_belong_to_changes(self) -> None:
        body = GOOD.replace("## Changes\n\n", "## Changes\n\n### Linux\n\n")
        self.assertEqual(find(FEAT, body), [])

    def test_unclosed_comment_hides_the_rest(self) -> None:
        self.assertIn(check_pr.TESTING_PROBLEM, find(FEAT, "<!-- " + GOOD))

    def test_short_description(self) -> None:
        body = body_of("Fix it https://example.com/a/b/c/d/e #12 DEV-3", "```\none two three four five six seven eight\n```", PRS, TESTED)
        self.assertEqual(find(FEAT, body), [check_pr.DESCRIPTION_PROBLEM])

    def test_prose_after_a_label_is_description(self) -> None:
        self.assertEqual(find(FEAT, body_of("Refs #1", PRS, DESC, TESTED)), [])


class Issues(unittest.TestCase):
    def check(self, variant: str) -> list[str]:
        return find(FEAT, body_of(DESC, variant, PRS, TESTED))

    def test_accepted(self) -> None:
        variants = [
            "Refs #12",
            "Part of DEV-12",
            "Closes #12.",
            "Fixes dev-12",
            "GH-12",
            "quiet-ghost/ghost-cast#12",
            "https://github.com/quiet-ghost/ghost-cast/issues/12.",
            "https://linear.app/quietghost-dev/issue/DEV-12/some-slug",
            "Issue: #12",
            "**Ticket:** DEV-12",
            "Issue: none, typo spotted while reading",
            "No issue: small typo",
            "**No issue:** small typo",
            "## Issue\n\nnone, found while reading the code",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [])

    def test_title_reference(self) -> None:
        self.assertEqual(find("fix: handle DEV-12", body_of(DESC, PRS, TESTED)), [])

    def test_rejected(self) -> None:
        variants = [
            "",
            "`DEV-12`",
            "```\nRefs #12\n```",
            "~~~\nRefs #12\n~~~",
            "<!-- Closes #12 -->",
            "Related PRs: #12",
            "## Testing\n\nran blood test for DEV-12 today",
            "## Evidence\n\nBefore and after for #12",
            "other/repo#12",
            "https://github.com/other/repo/issues/12",
            "https://github.com/quiet-ghost/ghost-cast/pull/12",
            "Refs DEV-N or #N",
            "DEV-0 and #0",
            "Entity &#123; and channel/#12",
            "Issue:",
            "Issue: none",
            "Issue: none.",
            "Issue: none, TBD",
            "No issue:",
            "No issue: typo",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [check_pr.ISSUE_PROBLEM])


class RelatedPrs(unittest.TestCase):
    def check(self, variant: str) -> list[str]:
        return find(FEAT, body_of(DESC, "Refs #1", variant, TESTED))

    def test_accepted(self) -> None:
        variants = [
            "Related PRs: none",
            "Related PRs: N/A",
            "Related PRs: no",
            "Related PRs: None found",
            "Related PRs:\n\n- #12",
            "**Related PRs:** none",
            "**Related PRs**: none",
            "- Competing PRs: none",
            "## Related PRs\n\nnone",
            "## Related work\n\n### Overlapping pull requests\n\n- none",
            "I searched and found no related PRs.",
            "No competing or related pull requests.",
            "See https://github.com/quiet-ghost/ghost-cast/pull/3",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [])

    def test_rejected(self) -> None:
        variants = [
            "",
            "Related PRs:",
            "Related PRs: TBD",
            "Related PRs: TODO",
            "Related PRs: <!-- none -->",
            "Related PRs:\n\n## Notes",
            "`https://github.com/quiet-ghost/ghost-cast/pull/3`",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [check_pr.PRS_PROBLEM])


class Testing(unittest.TestCase):
    def check(self, variant: str) -> list[str]:
        return find(FEAT, body_of(DESC, "Refs #1", PRS, variant))

    def test_accepted(self) -> None:
        variants = [
            "Testing: not run, docs only",
            "**Testing:** blood test passes",
            "**Testing**: blood test passes",
            "Testing:\n\n- blood test passes",
            "## Testing\n\n`blood test` passed on Linux",
            "## Testing\n```sh\nscripts/check.sh\n```",
            "## Testing\n\n### Linux\n\nblood test passes",
            "**Testing**\n\nblood test passes",
            "## Verification\n\n- [x] ran blood test",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [])

    def test_rejected(self) -> None:
        variants = [
            "",
            "Testing:",
            "Testing: N/A",
            "Testing: TBD",
            "Testing: same as above",
            "## Testing",
            "## Testing\n\n<!-- blood test passes -->",
            "## Testing\n\n- [ ]\n- [x]",
            "```\nTesting: blood test passes\n```",
            "## Testing\n\n## Evidence\n\nscreenshot of the run attached",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [check_pr.TESTING_PROBLEM])


class CompactBodies(unittest.TestCase):
    def test_reference_line_ends_a_filled_label(self) -> None:
        phrases = "Close Closes Closed Fix Fixes Fixed Resolve Resolves Resolved Ref Refs References".split()
        phrases += ["Part of", "Relates to", "Related to", "Contributes to"]
        for phrase in phrases:
            for line in (f"{phrase} #12", f"- {phrase}: DEV-12"):
                for first, last in ((PRS, TESTED), (TESTED, PRS)):
                    with self.subTest(line=line, label=last):
                        self.assertEqual(find(FEAT, f"{DESC}\n\n{first}\n\n{last}\n{line}"), [])

    def test_reference_line_between_labels(self) -> None:
        url = "https://github.com/quiet-ghost/ghost-cast/issues/12"
        for line in ("Closes #12", f"Closes {url}"):
            with self.subTest(line=line):
                self.assertEqual(find(FEAT, f"{DESC}\n{PRS}\n{line}\n{TESTED}"), [])

    def test_reference_line_stays_in_a_testing_section(self) -> None:
        body = body_of(DESC, PRS, "## Testing\n\nTested: blood test passes\nCloses #12")
        self.assertEqual(find(FEAT, body), [check_pr.ISSUE_PROBLEM])


class LabelsUnderHeadings(unittest.TestCase):
    def test_bulleted_testing_label_is_content(self) -> None:
        item = "- Tests: cover the dropped connection case"
        for changes in (item, f"- Rename the file after verification.\n{item}"):
            for testing, problems in (("", [check_pr.TESTING_PROBLEM]), ("blood test passes", [])):
                with self.subTest(changes=changes, testing=testing):
                    body = body_of(
                        "## Problem",
                        "The updater leaves a partial download behind.",
                        "## Changes",
                        changes,
                        "## Related work",
                        "Issue: DEV-12\nRelated PRs: none",
                        "## Testing",
                        testing,
                    )
                    self.assertEqual(find(FEAT, body), problems)

    def test_bulleted_testing_label_counts_as_description(self) -> None:
        body = body_of("## Changes", "- Tests: cover the case where the connection drops halfway", TESTED)
        self.assertEqual(find("test: cover dropped connections", body), [])

    def test_unbulleted_testing_label_still_works(self) -> None:
        body = f"## Changes\n\n{DESC}\n\n{TESTED}"
        self.assertEqual(find("build: rename after verification", body), [])

    def test_bulleted_testing_label_outside_headings(self) -> None:
        body = body_of(DESC, "Refs #12", PRS, "- Tests: blood test passes")
        self.assertEqual(find(FEAT, body), [])

    def test_issue_prose_is_content(self) -> None:
        body = body_of(
            "## Problem",
            "Issue: the updater leaves a partial file behind when the network drops.",
            "## Related work",
            "Refs #12\nRelated PRs: none",
            "## Testing",
            "blood test passes",
        )
        self.assertEqual(find(FEAT, body), [])

    def test_issue_label_still_works(self) -> None:
        for label in ("Issue: DEV-12", "Issue: none, found while reading", "Issue:\nDEV-12"):
            with self.subTest(label=label):
                self.assertEqual(find(FEAT, body_of("## Changes", DESC, label, PRS, TESTED)), [])


class UnfinishedEvidence(unittest.TestCase):
    def check(self, variant: str) -> list[str]:
        return find(FEAT, body_of(DESC, "Refs #12", PRS, variant))

    def test_rejected(self) -> None:
        variants = [
            "## Testing\n\n- [ ] Run scripts/check.sh\n- [ ] run blood test",
            "- [ ] Testing: run blood test",
            "Testing: TODO run blood test",
            "## Testing\n\n**TBD** after the Windows run",
            "## Testing\n\n- [x] WIP blood test run",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [check_pr.TESTING_PROBLEM])

    def test_accepted(self) -> None:
        variants = [
            "## Testing\n\n- [x] ran blood test\n- [ ] run on Windows",
            "## Testing\n\n- [ ] run on Windows\n\nnot run, no Windows machine",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [])


class ListFences(unittest.TestCase):
    def test_fence_on_or_under_a_list_item(self) -> None:
        fences = [
            "- ```sh\n  blood test\n  ```",
            "* ~~~\n  blood test\n  ~~~",
            "1. ```\n   blood test\n   ```",
            "- outer\n  - ```sh\n    blood test\n    ```",
            "- outer\n  - inner\n      - ```sh\n        blood test\n        ```",
            "  - item\n\n    ```\n    blood test\n    ```",
            "  - item\n            ```\n            blood test\n            ```",
        ]
        for fence in fences:
            with self.subTest(fence=fence):
                body = GOOD.replace("## Related work", f"{fence}\n\n## Related work")
                self.assertEqual(find(FEAT, body), [])

    def test_list_fence_hides_its_content(self) -> None:
        body = body_of(DESC, "- ```\n  Refs #12\n  ```", PRS, TESTED)
        self.assertEqual(find(FEAT, body), [check_pr.ISSUE_PROBLEM])

    def test_unclosed_list_fence_ends_with_its_item(self) -> None:
        self.assertEqual(find(FEAT, body_of("- ```sh\n  blood test", GOOD)), [])


class TestedLines(unittest.TestCase):
    def check(self, variant: str) -> list[str]:
        return find(FEAT, body_of(DESC, "Refs #12", PRS, variant))

    def test_accepted(self) -> None:
        variants = [
            "Not tested: docs only",
            "**Not tested:** docs only",
            "Untested: docs only",
            "Tested with blood test",
            "Tested on Linux",
            "Tested by hand",
            "Tested using blood test",
            "Tested in CI",
            "Tested locally, all pass",
            "Verified with blood test",
            "Verified on Linux",
            "Verified by hand",
            "Verified using blood test",
            "Verified in CI",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [])

    def test_rejected(self) -> None:
        variants = [
            "Not tested:",
            "Not tested: TBD",
            "Untested:",
            "Tested locally",
            "- Tested on Linux today",
            "`Tested on Linux today`",
            "```\nTested on Linux today\n```",
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertEqual(self.check(variant), [check_pr.TESTING_PROBLEM])

    def test_tested_line_is_not_description(self) -> None:
        body = "Tested on Linux with blood test and every check passed."
        self.assertEqual(find("docs: explain the toolchain", body), [check_pr.DESCRIPTION_PROBLEM])


class TestingHeadings(unittest.TestCase):
    def test_about_this_pr(self) -> None:
        names = [
            "Test",
            "Tests",
            "Testing",
            "Tested",
            "Verification",
            "Validation",
            "Manual testing",
            "Automated tests",
            "How I tested this",
            "How to verify",
            "How this was tested",
            "What I tested",
            "Test plan",
            "Tests run",
            "Testing and results",
            "Testing & screenshots",
            "Verification steps",
            "Validation notes",
            "✅ Testing",
            "Testing (Linux)",
        ]
        for name in names:
            with self.subTest(name=name):
                self.assertEqual(find(FEAT, body_of(DESC, "Refs #12", PRS, f"## {name}", "blood test passes")), [])
                self.assertEqual(check_pr.heading_kind(name.lower()), "testing")

    def test_about_the_change(self) -> None:
        names = [
            "Add verification of archives",
            "Fix flaky tests in the updater",
            "Verification of signed manifests",
            "Test the rollback path",
        ]
        for name in names:
            with self.subTest(name=name):
                body = body_of(f"## {name}", DESC, "Refs #12", PRS)
                self.assertEqual(find(FEAT, body), [check_pr.TESTING_PROBLEM])
                self.assertEqual(find(FEAT, body_of(body, TESTED)), [])


class AllProblems(unittest.TestCase):
    def test_reported_together(self) -> None:
        self.assertEqual(find(FEAT, "## Problem\n\n## Changes\n"), ALL_FEAT_PROBLEMS)
        self.assertEqual(
            find("bad", ""),
            [check_pr.TITLE_PROBLEM, check_pr.DESCRIPTION_PROBLEM, check_pr.TESTING_PROBLEM],
        )


class CommandLine(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)

    def run_script(self, *args: str, actions: bool = True) -> subprocess.CompletedProcess[str]:
        env = {**os.environ, "GITHUB_ACTIONS": "true" if actions else "false"}
        return subprocess.run(
            [sys.executable, "-I", "-B", str(SCRIPT), *args],
            cwd=self.directory,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def write(self, name: str, content: str) -> str:
        (self.directory / name).write_text(content, encoding="utf-8")
        return name

    def event(self, title: object, body: object) -> str:
        return self.write("event.json", json.dumps({"pull_request": {"title": title, "body": body}}))

    def test_success(self) -> None:
        event = self.run_script("--event", self.event(FEAT, GOOD))
        local = self.run_script("--title", FEAT, "--body-file", self.write("body.md", GOOD))
        for result in (event, local):
            self.assertEqual((result.returncode, result.stdout, result.stderr), (0, check_pr.SUCCESS + "\n", ""))

    def test_null_body(self) -> None:
        result = self.run_script("--event", self.event(FEAT, None), actions=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("check-pr: " + check_pr.TESTING_PROBLEM, result.stderr.splitlines())

    def test_hostile_text_is_never_printed_or_run(self) -> None:
        hostile = "$(touch pwned) `touch pwned` ::error::owned ::set-output name=x::y \"q' ;touch pwned"
        event = self.event(f"{hostile}\n::error::title", f"{hostile}\n::set-output name=a::b\n## {hostile}")
        allowed = {
            "::error title=PR description::" + message
            for message in (check_pr.TITLE_PROBLEM, check_pr.DESCRIPTION_PROBLEM, check_pr.TESTING_PROBLEM)
        }
        result = self.run_script("--event", event)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertLessEqual(set(result.stderr.splitlines()), allowed)
        self.assertEqual(os.listdir(self.directory), ["event.json"])

    def test_unreadable_or_malformed_event(self) -> None:
        contents = [
            "not json $(touch pwned)",
            "[]",
            "{}",
            '{"pull_request": null}',
            '{"pull_request": {"body": "x"}}',
            '{"pull_request": {"title": 1, "body": "x"}}',
            '{"pull_request": {"title": "fix: x", "body": 1}}',
            "[" * 100_000,
        ]
        paths = ["missing.json"] + [self.write(f"{index}.json", content) for index, content in enumerate(contents)]
        for path in paths:
            with self.subTest(path=path):
                result = self.run_script("--event", path)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")
                self.assertNotIn("Traceback", result.stderr)
                self.assertNotIn("pwned", result.stderr)
                self.assertTrue(result.stderr.startswith("::error title=PR description::"))

    def test_bad_usage(self) -> None:
        event = self.event(FEAT, GOOD)
        usages: list[list[str]] = [
            [],
            ["--title", FEAT],
            ["--body-file", event],
            ["--event", event, "--title", FEAT],
            ["--title", FEAT, "--body-file", "missing.md"],
            ["::error::owned"],
        ]
        for args in usages:
            with self.subTest(args=args):
                result = self.run_script(*args)
                self.assertEqual(result.returncode, 2)
                self.assertNotIn("owned", result.stderr)
                self.assertNotIn("Traceback", result.stderr)


class HostileSize(unittest.TestCase):
    def test_large_bodies_finish_quickly(self) -> None:
        units = ["<!--", "`", "` `` ", "```\n", "#", "# a  ", "**", "- ", " ", "\n", "Testing:", "Testing:\n", "http://", "DEV-1"]
        for unit in units:
            body = (unit * (65_536 // len(unit) + 1))[:65_536]
            for candidate in (body, f"## {body}x", f"Testing: {body}x"):
                with self.subTest(unit=unit, start=candidate[:10]):
                    started = time.monotonic()
                    find(FEAT, candidate)
                    self.assertLess(time.monotonic() - started, 2)


if __name__ == "__main__":
    unittest.main()
