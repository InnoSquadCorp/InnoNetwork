#!/usr/bin/env python3
"""Offline 7.0 lifecycle fixtures; all publication records here are synthetic."""

import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
VALIDATOR = ROOT / "Scripts/validate_7_release_state.py"
SPEC = importlib.util.spec_from_file_location("major_release_state", VALIDATOR)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

RELEASE_DATE = "2020-01-02"
PUBLISHED_AT = "2020-01-02T03:04:05Z"
GIT = ["git", "-c", "user.name=InnoNetwork Tests", "-c", "user.email=tests@example.invalid",
       "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null"]


class SevenReleaseStateTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="innonetwork-7.0-state-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.fixture("ready")

    def write(self, path, text, root=None):
        target = (root or self.root) / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def read(self, path):
        return (self.root / path).read_text(encoding="utf-8")

    def replace(self, path, old, new):
        original = self.read(path)
        self.assertIn(old, original)
        self.write(path, original.replace(old, new))

    def append(self, path, text):
        self.write(path, self.read(path) + "\n" + text + "\n")

    def fixture(self, state, root=None):
        """Writes the smallest tree that is coherent in one state."""
        root = root or self.root
        phrases = {key: "\n".join(values) for key, values in MODULE.BOUNDARIES[state].items()}
        dated = state != "draft"
        notes = [MODULE.MARKERS[state], MODULE.HEADING, "", MODULE.STATUSES[state],
                 "Release date: " + (RELEASE_DATE if dated else "TBD")]
        if state == "published":
            notes.append("Published at: " + PUBLISHED_AT)
        notes += ["", phrases.get("notes", ""), "", MODULE.NOTES_INVENTORY]
        self.write(MODULE.DOCUMENTS["notes"], "\n".join(notes) + "\n", root)
        changelog = "# Changelog\n\n## [Unreleased]\n\n"
        if dated:
            changelog += "## [7.0.0] - %s\n\n- One client, one configuration type, one error type.\n" % RELEASE_DATE
        else:
            changelog += "- Breaking changes for the %s.\n" % phrases["changelog"]
        self.write(MODULE.DOCUMENTS["changelog"], changelog + "\n## [6.1.1] - 2019-12-01\n", root)
        self.write(MODULE.DOCUMENTS["api"], "%s\n\n%s\n\n%s\n"
                   % (MODULE.API_TITLES[state], MODULE.API_HEADINGS[state], phrases.get("api", "")), root)
        self.write(MODULE.DOCUMENTS["symbols"], "\n".join(MODULE.INVENTORY_LINES) + "\n\n"
                   + phrases.get("symbols", "") + "\n", root)
        for key in ("readme", "security", "migration", "docc", "guides", "roadmap", "encoded"):
            self.write(MODULE.DOCUMENTS[key], "# Fixture\n\n" + phrases.get(key, "") + "\n", root)
        for path, banner in MODULE.TRANSLATED_DRAFT_BANNERS.items():
            self.write(path, "> " + (banner if state == "draft" else "**7.0.0**") + "\n", root)
        for path, budgets in MODULE.BUDGETS.items():
            self.write(path, "# key\tvalue\n" + "".join("%s\t%s\n" % item for item in budgets.items()), root)
        releases = [{"version": "6.1.1", "publishedAt": "2019-12-01T00:00:00Z",
                     "url": "https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/6.1.1"}]
        if state == "published":
            releases.append({"version": "7.0.0", "publishedAt": PUBLISHED_AT, "url": MODULE.RELEASE_URL})
        self.write(MODULE.EVIDENCE, json.dumps({"releases": releases}, indent=2) + "\n", root)

    def rejected(self, message):
        with self.assertRaisesRegex(ValueError, re.escape(message)):
            MODULE.validate(self.root)

    def run_cli(self, *arguments, root=None):
        return subprocess.run(["python3", str(VALIDATOR), str(root or self.root)] + list(arguments),
                              capture_output=True, text=True)

    def git(self, repo, *arguments):
        return subprocess.run(GIT + ["-C", str(repo)] + list(arguments), capture_output=True, text=True, check=True)

    def committed_repository(self, name, state):
        """Commits one fixture state on main, with the validators beside it."""
        repo = self.root / name
        repo.mkdir()
        self.git(repo, "init", "-q")
        self.git(repo, "symbolic-ref", "HEAD", "refs/heads/main")
        self.fixture(state, repo)
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", "fixture")
        for script in ("validate_release_ref.sh", "validate_7_release_state.py"):
            shutil.copyfile(ROOT / "Scripts" / script, repo / "Scripts" / script)
        return repo

    def test_all_coherent_states(self):
        for state in MODULE.STATES:
            with self.subTest(state=state):
                self.fixture(state)
                self.assertEqual(MODULE.validate(self.root), state)
                result = self.run_cli("--print-state")
                self.assertEqual((result.returncode, result.stdout.strip()), (0, state), result.stderr)
                for other in MODULE.STATES:
                    result = self.run_cli("--expect", other)
                    self.assertEqual(result.returncode, 0 if other == state else 1, result.stdout + result.stderr)
                    if other != state:
                        self.assertIn("expected %s, found %s" % (other, state), result.stderr)

    def test_current_repository_is_coherent(self):
        state = MODULE.validate(ROOT)
        self.assertIn(state, MODULE.STATES)
        result = self.run_cli("--print-state", root=ROOT)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, state), result.stderr)

    def test_marker_only_transitions_rejected(self):
        for state in MODULE.STATES:
            for other in MODULE.STATES:
                if other == state:
                    continue
                with self.subTest(state=state, marker=other):
                    self.fixture(state)
                    self.replace(MODULE.DOCUMENTS["notes"], MODULE.MARKERS[state], MODULE.MARKERS[other])
                    self.rejected("marker and Status line disagree")

    def test_marker_and_heading_shape(self):
        notes = MODULE.DOCUMENTS["notes"]
        cases = (
            (MODULE.MARKERS["ready"] + "\n", "", "exactly one release-status marker"),
            (MODULE.MARKERS["ready"] + "\n", "\n" + MODULE.MARKERS["ready"] + "\n", "exactly one release-status marker"),
            (MODULE.MARKERS["ready"] + "\n", MODULE.MARKERS["ready"] + "\n<!-- release-status: draft -->\n",
             "exactly one release-status marker"),
            (MODULE.STATUSES["ready"], "Status: Approved", "exactly one known Status line"),
            (MODULE.STATUSES["ready"], MODULE.STATUSES["ready"] + "\n" + MODULE.STATUSES["ready"],
             "exactly one known Status line"),
            (MODULE.HEADING, "# InnoNetwork 7.0 Release Notes", "require the heading"),
        )
        for old, new, message in cases:
            with self.subTest(new=new):
                self.fixture("ready")
                self.replace(notes, old, new)
                self.rejected(message)

    def test_every_document_moves_with_the_notes(self):
        for state in MODULE.STATES:
            for owner in MODULE.STATES:
                for key, phrases in MODULE.BOUNDARIES[owner].items():
                    for phrase in phrases:
                        with self.subTest(state=state, owner=owner, document=key, phrase=phrase):
                            self.fixture(state)
                            path = MODULE.DOCUMENTS[key]
                            if owner == state:
                                self.replace(path, phrase, "")
                                self.rejected("missing %s boundary" % state)
                            else:
                                self.append(path, phrase)
                                self.rejected("%s boundary" % owner)

    def test_wrapped_and_quoted_boundaries_match(self):
        phrase = MODULE.BOUNDARIES["ready"]["readme"][0]
        words = phrase.split(" ")
        wrapped = "> " + " ".join(words[:3]) + "\n> " + " ".join(words[3:])
        self.replace(MODULE.DOCUMENTS["readme"], phrase, wrapped)
        self.assertEqual(MODULE.validate(self.root), "ready")

    def test_translated_draft_banners_follow_the_state(self):
        for path, banner in MODULE.TRANSLATED_DRAFT_BANNERS.items():
            for state in MODULE.STATES:
                with self.subTest(path=path, state=state):
                    self.fixture(state)
                    if state == "draft":
                        self.replace(path, banner, "**7.0**")
                    else:
                        self.append(path, "> " + banner)
                    self.rejected("%s must carry its 7.0 Draft banner" % path)

    def test_generic_draft_wording_rejected_after_draft(self):
        for state in ("ready", "published"):
            for wording in ("The 7.0 draft removes a facade.", "It targets the unreleased 7.0.0 line.",
                            "`7.0.0` is a draft.", "## 7.0.0 Draft Scope"):
                with self.subTest(state=state, wording=wording):
                    self.fixture(state)
                    self.append(MODULE.DOCUMENTS["api"], wording)
                    self.rejected("stale 7.0 draft wording in API_STABILITY.md")

    def test_later_versions_are_not_seven_zero_zero(self):
        # After 7.0.0 a patch line has its own draft and publication wording.
        for wording in ("Changes for the unreleased 7.0.1 line.", "The 7.0.1 draft fixes a leak.",
                        "7.0.10 is not published yet.", "The not-yet-published 7.0.1 line.",
                        "Keep 7.0.0 until 7.0.1 is tagged."):
            with self.subTest(wording=wording):
                self.fixture("published")
                self.append(MODULE.DOCUMENTS["changelog"], wording)
                self.assertEqual(MODULE.validate(self.root), "published")
        # Before 7.0.0 is published nothing can claim a later 7.0 release either.
        for claim in ("7.0.1 is published.", "Shipped in 7.0.1."):
            with self.subTest(claim=claim):
                self.fixture("ready")
                self.append(MODULE.DOCUMENTS["readme"], claim)
                self.assertEqual(MODULE.validate(self.root), "ready")
        # A sentence that ends with the version is still 7.0.0.
        self.fixture("ready")
        self.append(MODULE.DOCUMENTS["api"], "It targets the unreleased 7.0.0.")
        self.rejected("stale 7.0 draft wording in API_STABILITY.md")

    def test_unverified_publication_claims_rejected(self):
        claims = ("7.0.0 is published.", "`7.0.0` was released on 2020-01-02.", "7.0 has been published.",
                  "InnoNetwork 7.0.0 is published.", "The 7.0.0 release is published.",
                  "The latest stable release is 7.0.0.", "Shipped in 7.0.0.", "The published InnoNetwork 7.0 contract.",
                  "The current supported release line is **7.x**.", "`7.x` is the actively supported line.")
        for state in ("draft", "ready"):
            for claim in claims:
                with self.subTest(state=state, claim=claim):
                    self.fixture(state)
                    self.append(MODULE.DOCUMENTS["readme"], claim)
                    self.rejected("unverified 7.0 publication claim in README.md")

    def test_conditional_publication_wording_accepted_before_publication(self):
        for state in ("draft", "ready"):
            with self.subTest(state=state):
                self.fixture(state)
                self.append(MODULE.DOCUMENTS["readme"], "Keep 6.1.1 until `7.0.0` is published, and switch when "
                            "7.0.0 is released, once 7.0 is published, or after 7.0.0 has been published. "
                            "Adopt this version when InnoNetwork 7.0.0 is published, once the 7.0.0 release is "
                            "published, or after the InnoNetwork 7.0.0 release is published. "
                            "Upgrade when the latest stable release is 7.0.0.")
                self.assertEqual(MODULE.validate(self.root), state)

    def test_published_security_policy_names_the_seven_line(self):
        security = MODULE.DOCUMENTS["security"]
        seven = "The current supported release line is **7.x**"
        six = "The current supported release line is **6.x**, with stable **6.1.1** published."
        # Dropping only the Ready sentence must not leave 6.x as the supported line.
        self.fixture("published")
        self.replace(security, seven, six)
        self.rejected("missing published boundary '%s' in SECURITY.md" % seven)
        # Another current line is rejected however it is emphasized.
        for other in (six, "The current supported release line is `6.x`.",
                      "The current supported release line is 6.x.", "The current supported release lines are 6.x and 7.x."):
            with self.subTest(other=other):
                self.fixture("published")
                self.append(security, other)
                self.rejected("SECURITY.md must name 7.x as its only current supported release line")
        self.fixture("published")
        self.replace(security, seven, seven + ", with stable **7.0.0** published.")
        self.assertEqual(MODULE.validate(self.root), "published")
        # Before publication the 7.x line is a claim, not a policy.
        for state in ("draft", "ready"):
            with self.subTest(state=state):
                self.fixture(state)
                self.append(security, seven + ".")
                self.rejected("published boundary '%s' remains in SECURITY.md while 7.0 is %s" % (seven, state))

    def test_pending_publication_rejected_when_published(self):
        for wording in ("7.0.0 is not published yet.", "7.0 remains unpublished.", "The not-yet-published 7.0.0 line.",
                        "Keep 6.1.1 until 7.0.0 is tagged.", "Keep 6.1.1 until InnoNetwork 7.0.0 is published.",
                        "The not-yet-published InnoNetwork 7.0.0 contract.",
                        "Keep 6.1.1 until the 7.0.0 tag and GitHub Release are published.",
                        "Keep 6.1.1 until the InnoNetwork 7.0.0 tag and GitHub Release are published."):
            with self.subTest(wording=wording):
                self.fixture("published")
                self.append(MODULE.DOCUMENTS["migration"], wording)
                self.rejected("published 7.0 retains pending-publication guidance in docs/Migration-7.0.0.md")

    def test_release_date_rules(self):
        notes = MODULE.DOCUMENTS["notes"]
        cases = (
            ("draft", "Release date: TBD", "Release date: 2020-01-02", "Draft 7.0 notes cannot have a release date"),
            ("ready", "Release date: " + RELEASE_DATE, "Release date: TBD", "invalid 7.0 release date"),
            ("ready", "Release date: " + RELEASE_DATE, "Release date: 2020-02-30", "invalid 7.0 release date"),
            ("ready", "Release date: " + RELEASE_DATE, "Release date: 2020-1-2", "invalid 7.0 release date"),
            ("ready", "Release date: " + RELEASE_DATE, "", "exactly one Release date line"),
            ("ready", "Release date: " + RELEASE_DATE, "Release date: %s\nRelease date: %s" % (RELEASE_DATE, RELEASE_DATE),
             "exactly one Release date line"),
        )
        for state, old, new, message in cases:
            with self.subTest(state=state, new=new):
                self.fixture(state)
                self.replace(notes, old, new)
                self.rejected(message)

    def test_changelog_rules(self):
        changelog = MODULE.DOCUMENTS["changelog"]
        entry = "## [7.0.0] - " + RELEASE_DATE
        cases = [("draft", "## [6.1.1]", "## [7.0.0] - 2020-01-02\n\n## [6.1.1]",
                  "Draft 7.0 cannot have a 7.0.0 changelog entry")]
        for state in ("ready", "published"):
            cases += [
                (state, entry, "## [7.0.0] - 2020-01-03", "must match the release date"),
                (state, entry, "## [7.0.0]", "must match the release date"),
                (state, entry, "## [7.0.0-rc.1] - " + RELEASE_DATE, "must match the release date"),
                (state, entry, entry + "\n\n" + entry, "must match the release date"),
                (state, "## [Unreleased]", "## [Unreleased]\n\n## [Unreleased]", "exactly one leading Unreleased heading"),
                (state, "## [Unreleased]\n\n", "", "exactly one leading Unreleased heading"),
            ]
        for state, old, new, message in cases:
            with self.subTest(state=state, new=new):
                self.fixture(state)
                self.replace(changelog, old, new)
                self.rejected(message)
        # Nothing can be released after an unpublished 7.0.0, but patch
        # releases after its publication add their entries above it.
        for state in ("ready", "published"):
            with self.subTest(state=state, entry="below the newest release"):
                self.fixture(state)
                self.replace(changelog, "## [Unreleased]\n\n", "## [Unreleased]\n\n## [7.0.1] - 2020-02-01\n\n")
                if state == "published":
                    self.assertEqual(MODULE.validate(self.root), state)
                else:
                    self.rejected("the Ready 7.0.0 changelog entry must follow Unreleased")

    def test_api_title_follows_the_state(self):
        api = MODULE.DOCUMENTS["api"]
        for state in MODULE.STATES:
            title = MODULE.API_TITLES[state]
            for other in sorted(set(MODULE.API_TITLES.values()) - {title}) + ["# API Stability"]:
                with self.subTest(state=state, title=other):
                    self.fixture(state)
                    self.replace(api, title + "\n", other + "\n")
                    self.rejected("API_STABILITY.md requires the title '%s'" % title)

    def test_api_heading_follows_the_state(self):
        api = MODULE.DOCUMENTS["api"]
        for state in MODULE.STATES:
            for other in MODULE.STATES:
                with self.subTest(state=state, heading=other):
                    self.fixture(state)
                    if other == state:
                        self.append(api, MODULE.API_HEADINGS[other])
                    else:
                        self.replace(api, MODULE.API_HEADINGS[state] + "\n", MODULE.API_HEADINGS[other] + "\n")
                    self.rejected("API_STABILITY.md requires the heading '%s'" % MODULE.API_HEADINGS[state])

    def test_inventory_is_fixed_until_publication(self):
        # Raise each table count by one, for example 1,771 to 1,772. The total
        # appears in both tables, so both copies change.
        cases = [(MODULE.DOCUMENTS["symbols"], line,
                  re.sub(r"\d(?=\D*$)", lambda digit: str(int(digit.group()) + 1), line), "missing 7.0 inventory line")
                 for line in MODULE.INVENTORY_LINES]
        for path, budgets in MODULE.BUDGETS.items():
            for key, value in budgets.items():
                line = "%s\t%s\n" % (key, value)
                for new in ("%s\t%s\n" % (key, int(value) + 1), "", line + line, "%s\t%s\textra\n" % (key, value)):
                    cases.append((path, line, new, "%s budget" % key))
        for state in MODULE.STATES:
            for path, old, new, message in cases:
                with self.subTest(state=state, path=path, new=new):
                    self.fixture(state)
                    self.replace(path, old, new)
                    if state == "published":
                        # Later releases change the tree's inventory under the symbol-budget gates.
                        self.assertEqual(MODULE.validate(self.root), state)
                    else:
                        self.rejected(message)
            with self.subTest(state=state, path=MODULE.DOCUMENTS["notes"]):
                self.fixture(state)
                self.replace(MODULE.DOCUMENTS["notes"], "1,771 declarations", "1,772 declarations")
                self.rejected("approved inventory")

    def test_publication_evidence_rules(self):
        evidence = MODULE.EVIDENCE
        self.fixture("ready")
        releases = json.loads(self.read(evidence))["releases"]
        releases.append({"version": "7.0.0", "publishedAt": PUBLISHED_AT, "url": MODULE.RELEASE_URL})
        self.write(evidence, json.dumps({"releases": releases}))
        self.rejected("7.0 publication evidence and Status line disagree")

        self.fixture("published")
        releases = json.loads(self.read(evidence))["releases"]
        self.write(evidence, json.dumps({"releases": releases[:1]}))
        self.rejected("7.0 publication evidence and Status line disagree")

        invalid = (
            ({"publishedAt": "2999-01-01T00:00:00Z"}, "publication timestamp is in the future"),
            ({"publishedAt": "2020-01-02 03:04:05Z"}, "invalid publication timestamp"),
            ({"publishedAt": "2020-02-30T03:04:05Z"}, "invalid publication timestamp"),
            ({"url": MODULE.RELEASE_URL + "/"}, "invalid release evidence URL"),
            ({"version": "7.0"}, "invalid published version"),
        )
        for change, message in invalid:
            with self.subTest(change=change):
                self.fixture("published")
                releases = json.loads(self.read(evidence))["releases"]
                releases[-1].update(change)
                self.write(evidence, json.dumps({"releases": releases}))
                self.rejected(message)
        self.fixture("published")
        releases = json.loads(self.read(evidence))["releases"]
        self.write(evidence, json.dumps({"releases": releases + releases[-1:]}))
        self.rejected("duplicate publication evidence")
        self.write(evidence, json.dumps({"releases": []}))
        self.rejected("publication evidence must contain releases")

    def test_publication_time_rules(self):
        notes = MODULE.DOCUMENTS["notes"]
        for state in ("draft", "ready"):
            with self.subTest(state=state):
                self.fixture(state)
                self.append(notes, "Published at: " + PUBLISHED_AT)
                self.rejected("unpublished 7.0 notes cannot record a publication time")
        for old, new, message in (
            ("Published at: " + PUBLISHED_AT, "Published at: 2020-01-02T03:04:06Z", "recorded publication timestamp"),
            ("Published at: " + PUBLISHED_AT, "", "recorded publication timestamp"),
            ("Release date: " + RELEASE_DATE, "Release date: 2020-01-03", "recorded UTC publication date"),
        ):
            with self.subTest(new=new):
                self.fixture("published")
                self.replace(notes, old, new)
                self.rejected(message)

    def test_publication_date_uses_utc(self):
        # 01:00 at UTC+05:00 is the previous UTC day.
        timestamp = "2020-01-02T01:00:00+05:00"
        self.fixture("published")
        releases = json.loads(self.read(MODULE.EVIDENCE))["releases"]
        releases[-1]["publishedAt"] = timestamp
        self.write(MODULE.EVIDENCE, json.dumps({"releases": releases}))
        self.replace(MODULE.DOCUMENTS["notes"], "Published at: " + PUBLISHED_AT, "Published at: " + timestamp)
        self.rejected("recorded UTC publication date")
        self.replace(MODULE.DOCUMENTS["notes"], "Release date: " + RELEASE_DATE, "Release date: 2020-01-01")
        self.replace(MODULE.DOCUMENTS["changelog"], "## [7.0.0] - " + RELEASE_DATE, "## [7.0.0] - 2020-01-01")
        self.assertEqual(MODULE.validate(self.root), "published")

    def test_missing_documents_rejected(self):
        paths = list(MODULE.DOCUMENTS.values()) + list(MODULE.TRANSLATED_DRAFT_BANNERS) + list(MODULE.BUDGETS)
        for path in paths + [MODULE.EVIDENCE]:
            with self.subTest(path=path):
                self.fixture("ready")
                (self.root / path).unlink()
                self.rejected("missing " + path)

    def test_ref_validates_the_committed_tree(self):
        repo = self.committed_repository("repository", "ready")
        self.write("README.md", "# Dirty working tree\n", repo)
        with self.assertRaisesRegex(ValueError, "missing ready boundary"):
            MODULE.validate(repo)
        self.assertEqual(MODULE.validate(repo, "HEAD"), "ready")
        result = self.run_cli("--expect", "ready", "--ref", "HEAD", root=repo)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("OK (ready at HEAD)", result.stdout)
        (repo / MODULE.DOCUMENTS["migration"]).unlink()
        self.git(repo, "commit", "-q", "-am", "drop the migration guide")
        with self.assertRaisesRegex(ValueError, re.escape("missing docs/Migration-7.0.0.md in HEAD")):
            MODULE.validate(repo, "HEAD")
        self.assertEqual(MODULE.validate(repo, "HEAD~1"), "ready")
        with self.assertRaisesRegex(ValueError, "does not resolve to a commit"):
            MODULE.validate(repo, "no-such-ref")

    def test_release_tag_requires_a_coherent_ready_tree(self):
        environment = dict(os.environ, RELEASE_TAG="7.0.0", RELEASE_TAG_REF="refs/tags/7.0.0",
                           RELEASE_MAIN_REF="refs/heads/main", RELEASE_FETCH_MAIN="0")

        def tag_and_validate(repo):
            self.git(repo, "tag", "-a", "7.0.0", "-m", "Release 7.0.0")
            return subprocess.run(["bash", str(repo / "Scripts/validate_release_ref.sh")],
                                  capture_output=True, text=True, env=environment)

        result = tag_and_validate(self.committed_repository("coherent", "ready"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        # Only the release-status marker and Status line moved; every other document is still a draft.
        repo = self.committed_repository("marker-only", "draft")
        notes = repo / MODULE.DOCUMENTS["notes"]
        text = notes.read_text(encoding="utf-8").replace(MODULE.MARKERS["draft"], MODULE.MARKERS["ready"])
        notes.write_text(text.replace(MODULE.STATUSES["draft"], MODULE.STATUSES["ready"]), encoding="utf-8")
        self.git(repo, "commit", "-q", "-am", "mark the notes ready")
        result = tag_and_validate(repo)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("tagged 7.0.0 documentation does not form one coherent ready release state", result.stderr)


if __name__ == "__main__":
    unittest.main()
