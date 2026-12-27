#!/usr/bin/env python3
"""Validate the 7.0.0 compatibility reset's Draft, Ready and published states.

Like 5.0.0 and 6.0.0, 7.0.0 is a compatibility reset: its release-status
marker changes in the same commit as the README, API stability, changelog,
security-support, symbol-baseline, migration-guide, status-line and
release-date claims, so a marker-only or mixed tree is rejected.

This is an offline consistency gate, not publication verification. Ready
approves the contents and never claims that the tag or GitHub Release exists.
The published state needs a 7.0.0 record in Scripts/published-releases.json,
added only after checking the actual public tag and Release. The 6.0 and 6.1
validators keep their own lifecycles; this one owns 7.0.
"""

import argparse
from datetime import date, datetime, timezone
import json
from pathlib import Path
import re
import subprocess


VERSION = "7.0.0"
RELEASE_URL = "https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/" + VERSION
STATES = ("draft", "ready", "published")
DOCUMENTS = {
    "notes": "docs/releases/7.0.0.md",
    "readme": "README.md",
    "changelog": "CHANGELOG.md",
    "api": "API_STABILITY.md",
    "security": "SECURITY.md",
    "symbols": "Scripts/symbols/README.md",
    "migration": "docs/Migration-7.0.0.md",
    "docc": "Sources/InnoNetwork/InnoNetwork.docc/MigrationTo7.md",
    "guides": "docs/MigrationGuides.md",
    "roadmap": "docs/ROADMAP.md",
    "encoded": "docs/Migration-EncodedRequests.md",
}
# The translations prescribe no Ready or published wording, but a translation
# that keeps the Draft banner after the English README moves on is a mixed tree.
TRANSLATED_DRAFT_BANNERS = {
    "README.ko.md": "**이 브랜치의 7.0 초안.**",
    "README.es.md": "**Borrador 7.0 en esta rama.**",
    "README.de.md": "**7.0-Entwurf auf diesem Branch.**",
    "README.zh-Hans.md": "**此分支上的 7.0 草案。**",
    "README.ja.md": "**このブランチの 7.0 ドラフト。**",
    "README.ru.md": "**Черновик 7.0 в этой ветке.**",
}
MARKERS = {state: "<!-- release-status: %s -->" % state for state in STATES}
STATUSES = {
    "draft": "Status: Draft (unreleased)",
    "ready": "Status: Ready for release",
    "published": "Status: Published",
}
HEADING = "# InnoNetwork 7.0.0 Release Notes"
# The live ledger keeps its 6.x title until 7.0.0 is published.
API_TITLES = {
    "draft": "# API Stability (6.x)",
    "ready": "# API Stability (6.x)",
    "published": "# API Stability (7.x)",
}
API_HEADINGS = {
    "draft": "### 7.0 compatibility reset (unreleased draft)",
    "ready": "### 7.0 compatibility reset (approved, not yet published)",
    "published": "### 7.0 compatibility reset",
}
# Each phrase belongs to one state: it is required in that state and rejected
# in the other two. Matching ignores line wrapping and blockquote markers.
BOUNDARIES = {
    "draft": {
        "notes": ("This draft describes work on the 7.0 line. It must not be used to create a tag "
                  "or a GitHub Release, and 6.1.1 remains the current published release.",),
        "readme": ("**7.0 draft on this branch.** This branch carries an unreleased 7.0 draft.",),
        "changelog": ("unreleased 7.0 line",),
        "api": ("The unreleased 7.0 draft is a compatibility reset",),
        "symbols": ("It also includes the unreleased 7.0 draft on this branch.",),
        "migration": ("7.0.0 is not published yet; 6.1.1 remains the current release",),
        "docc": ("7.0.0 is not published yet; 6.1.1 remains the current release",),
        "guides": ("## Toward the unreleased 7.0 line", "7.0.0 is a draft and is not published."),
        "roadmap": ("## 7.0.0 Draft Scope",
                    "7.0.0 is an unreleased draft; 6.1.1 remains the current published release."),
        "encoded": ("The unreleased 7.0 draft removes `OperationNetworkClient`",),
    },
    "ready": {
        "notes": ("The 7.0.0 release contents are approved; readiness is not publication.",
                  "Confirm the matching tag and GitHub Release before adopting 7.0.0."),
        "readme": ("`7.0.0` is approved for release; readiness is not publication.",),
        "security": ("`7.x` becomes the supported public release line when `7.0.0` is published.",),
        "symbols": ("It also includes the approved 7.0.0 compatibility reset; readiness is not publication.",),
        "migration": ("This guide describes the approved InnoNetwork 7.0 compatibility reset. "
                      "Readiness does not prove publication.",),
        "docc": ("The 7.0 release contents are approved, but readiness is not publication.",),
        "guides": ("7.0.0 is approved for release; readiness is not publication.",),
        "roadmap": ("7.0.0 is approved for release; readiness is not publication.",),
    },
    "published": {
        "notes": (RELEASE_URL,),
        "readme": (RELEASE_URL,),
        "security": ("The current supported release line is **7.x**",),
    },
}
# The approved inventory is part of the compatibility reset. Until 7.0.0 is
# published the tree must carry exactly that inventory; afterwards later
# releases change it under the symbol-budget gates, and the notes keep 7.0.0's.
NOTES_INVENTORY = "1,771 declarations: 370 Stable, 1,368 Provisionally Stable, and 33 SPI."
INVENTORY_LINES = (
    "| **Total** | **1,771** |",
    "| Stable consumer API | 370 |",
    "| Provisionally Stable consumer API | 1,368 |",
    "| `@_spi(GeneratedClientSupport)` | 33 |",
)
BUDGETS = {
    "Scripts/symbols/budgets.tsv": {"TOTAL": "1771"},
    "Scripts/symbols/tier-budgets.tsv": {"STABLE_CONSUMER": "370", "PROVISIONAL": "1368", "SPI": "33", "TOTAL": "1771"},
}
EVIDENCE = "Scripts/published-releases.json"

# The patterns below read normalized text without backticks. SEVEN is 7.0 or
# 7.0.0, never a later version such as 7.0.1.
SEVEN = r"7\.0(?:\.0)?(?!\.\d)"
DRAFT_WORDING = (
    r"\bunreleased " + SEVEN + r"\b",
    r"\b" + SEVEN + r" draft\b",
    r"\b" + SEVEN + r" is (?:a|an unreleased) draft\b",
)
# A conditional such as "when InnoNetwork 7.0.0 is published" or "when the
# latest stable release is 7.0.0" describes the future. Python lookbehinds
# have a fixed width, so each form is listed.
CONDITIONAL = "".join(
    "(?<!%s%s)" % (word, filler)
    for word in ("until", "when", "once", "after", "before", "if", "unless")
    for filler in (" ", " InnoNetwork ", " the ", " the InnoNetwork ")
)
PUBLICATION_CLAIMS = (
    CONDITIONAL + r"\b" + SEVEN + r"(?: release)? (?:is|was|has been) (?:now )?"
    r"(?:published|released|the latest (?:tagged )?stable release)\b",
    CONDITIONAL + r"\b(?:latest (?:tagged )?stable release is|published|released|shipped in) (?:InnoNetwork )?"
    + SEVEN + r"\b",
    r"\bcurrent supported release line is (?:\*\*)?7\.x\b",
    r"\b7\.x is the (?:actively |current )?supported\b",
)
PENDING_PUBLICATION = (
    r"\b" + SEVEN + r"(?: release)? (?:is|was|remains) (?:not(?: yet)? published|unpublished|pending publication)\b",
    r"\b(?:unpublished|not[- ]yet[- ]published) (?:core )?(?:InnoNetwork )?" + SEVEN + r"\b",
    r"\buntil (?:the )?(?:InnoNetwork )?" + SEVEN + r" is (?:tagged|published|released)\b",
    r"\buntil the (?:InnoNetwork )?" + SEVEN + r" tag and GitHub Release are published\b",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def normalize(text):
    """Joins wrapped lines, including blockquote continuations, with one space."""
    return " ".join(re.sub(r"(?m)^[ \t]*(?:>[ \t]?)+", "", text).split())


class Tree:
    """Reads repository files from the working tree or from one commit."""

    def __init__(self, root, ref=None):
        self.root = Path(root)
        self.ref = ref
        self.commit = None
        if ref is not None:
            result = self.git("rev-parse", "--verify", "--quiet", ref + "^{commit}")
            require(result.returncode == 0, "ref '%s' does not resolve to a commit" % ref)
            self.commit = result.stdout.decode("utf-8").strip()

    def git(self, *arguments):
        return subprocess.run(["git", "-C", str(self.root)] + list(arguments), capture_output=True, check=False)

    def read(self, path):
        if self.commit is None:
            require((self.root / path).is_file(), "missing " + path)
            return (self.root / path).read_text(encoding="utf-8")
        kind = self.git("cat-file", "-t", "%s:%s" % (self.commit, path))
        require(kind.returncode == 0 and kind.stdout.strip() == b"blob", "missing %s in %s" % (path, self.ref))
        blob = self.git("cat-file", "blob", "%s:%s" % (self.commit, path))
        require(blob.returncode == 0, "cannot read %s in %s" % (path, self.ref))
        return blob.stdout.decode("utf-8")


def recorded_publication(evidence):
    """Returns the 7.0.0 record after checking every recorded publication."""
    releases = json.loads(evidence)["releases"]
    require(isinstance(releases, list) and releases, "publication evidence must contain releases")
    versions = set()
    publication = None
    for release in releases:
        version = release["version"]
        require(isinstance(version, str)
                and re.fullmatch(r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)", version), "invalid published version")
        require(version not in versions, "duplicate publication evidence")
        versions.add(version)
        require(release["url"] == "https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/" + version,
                "invalid release evidence URL")
        timestamp = release["publishedAt"]
        require(isinstance(timestamp, str)
                and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:\d{2})", timestamp),
                "invalid publication timestamp")
        try:
            published_at = datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
        except ValueError as error:
            # Keep the diagnostic stable across CPython calendar-error wording.
            raise ValueError("invalid publication timestamp") from error
        require(published_at <= datetime.now(timezone.utc), "publication timestamp is in the future")
        if version == VERSION:
            publication = (timestamp, published_at)
    return publication


def require_budgets(path, text, expected):
    for key, value in expected.items():
        entries = [line.split("\t") for line in text.splitlines() if line.split("\t")[0] == key]
        require(entries == [[key, value]], "expected exactly one %s budget of %s in %s" % (key, value, path))


def validate(root, ref=None):
    tree = Tree(root, ref)
    documents = {key: tree.read(path) for key, path in DOCUMENTS.items()}
    notes = documents["notes"]
    lines = notes.splitlines()

    markers = re.findall(r"<!--\s*release-status\s*:[^\n]*", notes)
    require(len(markers) == 1 and lines[0] == markers[0],
            "7.0 notes require exactly one release-status marker, on the first line")
    statuses = [line for line in lines if line.startswith("Status:")]
    require(len(statuses) == 1 and statuses[0] in STATUSES.values(), "7.0 notes require exactly one known Status line")
    state = next(state for state in STATES if STATUSES[state] == statuses[0])
    require(lines[0] == MARKERS[state], "7.0 release-status marker and Status line disagree")
    require(lines.count(HEADING) == 1, "7.0 notes require the heading '%s'" % HEADING)

    dates = [line[len("Release date:"):].strip() for line in lines if line.startswith("Release date:")]
    require(len(dates) == 1, "7.0 notes require exactly one Release date line")
    release_date = dates[0]
    if state == "draft":
        require(release_date == "TBD", "Draft 7.0 notes cannot have a release date")
    else:
        require(re.fullmatch(r"\d{4}-\d{2}-\d{2}", release_date) is not None, "invalid 7.0 release date")
        try:
            date.fromisoformat(release_date)
        except ValueError as error:
            raise ValueError("invalid 7.0 release date") from error

    # Publication is never inferred from a Ready marker or an intended date.
    publication = recorded_publication(tree.read(EVIDENCE))
    require((publication is not None) == (state == "published"), "7.0 publication evidence and Status line disagree")
    published_lines = [line for line in lines if line.startswith("Published at:")]
    if state == "published":
        timestamp, published_at = publication
        require(published_lines == ["Published at: " + timestamp], "7.0 notes must match the recorded publication timestamp")
        require(release_date == published_at.astimezone(timezone.utc).date().isoformat(),
                "7.0 release date must match the recorded UTC publication date")
    else:
        require(not published_lines, "unpublished 7.0 notes cannot record a publication time")

    headings = re.findall(r"^## \[[^\n]*", documents["changelog"], re.MULTILINE)
    require(headings and headings[0] == "## [Unreleased]" and headings.count("## [Unreleased]") == 1,
            "CHANGELOG.md requires exactly one leading Unreleased heading")
    seven_headings = [heading for heading in headings if heading.startswith("## [7.0.0]")]
    if state == "draft":
        require(not seven_headings, "Draft 7.0 cannot have a 7.0.0 changelog entry")
    else:
        require(seven_headings == ["## [7.0.0] - " + release_date],
                "the 7.0.0 changelog entry must match the release date")
        # Nothing is released after 7.0.0 before it is published; later
        # releases add their entries between Unreleased and 7.0.0.
        require(state == "published" or headings[1] == seven_headings[0],
                "the Ready 7.0.0 changelog entry must follow Unreleased")

    api_titles = [line for line in documents["api"].splitlines() if line.startswith("# API Stability")]
    require(api_titles == [API_TITLES[state]], "API_STABILITY.md requires the title '%s'" % API_TITLES[state])
    api_headings = [line for line in documents["api"].splitlines() if line.startswith("### 7.0 compatibility reset")]
    require(api_headings == [API_HEADINGS[state]], "API_STABILITY.md requires the heading '%s'" % API_HEADINGS[state])

    require(NOTES_INVENTORY in normalize(notes), "7.0 notes must state the approved inventory")
    if state != "published":
        # The product table and the tier table both end in the same total.
        symbol_lines = documents["symbols"].splitlines()
        for line in INVENTORY_LINES:
            require(line in symbol_lines, "missing 7.0 inventory line '%s' in %s" % (line, DOCUMENTS["symbols"]))
        for path, expected in BUDGETS.items():
            require_budgets(path, tree.read(path), expected)

    normalized = {key: normalize(text) for key, text in documents.items()}
    for owner, boundaries in BOUNDARIES.items():
        for key, phrases in boundaries.items():
            for phrase in phrases:
                if owner == state:
                    require(phrase in normalized[key], "missing %s boundary '%s' in %s" % (state, phrase, DOCUMENTS[key]))
                else:
                    require(phrase not in normalized[key],
                            "%s boundary '%s' remains in %s while 7.0 is %s" % (owner, phrase, DOCUMENTS[key], state))
    if state == "published":
        # Publication moves the security support line; no other current line
        # may stay beside it, however it is emphasized.
        security = re.sub(r"[*_`]", "", normalized["security"])
        support_lines = [line.rstrip(".,;:") for line in re.findall(
            r"current supported release lines? (?:is|are) (\S+)", security, re.IGNORECASE)]
        require(support_lines == ["7.x"],
                "SECURITY.md must name 7.x as its only current supported release line once 7.0.0 is published")
    for path, banner in TRANSLATED_DRAFT_BANNERS.items():
        require((banner in tree.read(path)) == (state == "draft"),
                "%s must carry its 7.0 Draft banner exactly while 7.0 is a draft" % path)

    plain = {key: text.replace("`", "") for key, text in normalized.items()}
    checks = []
    if state != "draft":
        checks.append((DRAFT_WORDING, "stale 7.0 draft wording"))
    if state == "published":
        checks.append((PENDING_PUBLICATION, "published 7.0 retains pending-publication guidance"))
    else:
        checks.append((PUBLICATION_CLAIMS, "unverified 7.0 publication claim"))
    for patterns, message in checks:
        for key, text in plain.items():
            require(not any(re.search(pattern, text, re.IGNORECASE) for pattern in patterns),
                    "%s in %s" % (message, DOCUMENTS[key]))
    return state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", nargs="?", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--expect", choices=STATES, help="fail unless the tree is in this state")
    parser.add_argument("--ref", help="validate this commit's tree instead of the working tree")
    parser.add_argument("--print-state", action="store_true", help="print only the state")
    args = parser.parse_args()
    try:
        state = validate(args.root, args.ref)
        require(args.expect is None or state == args.expect, "expected %s, found %s" % (args.expect, state))
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.exit(1, "7.0-release-state: %s\n" % error)
    if args.print_state:
        print(state)
    else:
        print("7.0-release-state: OK (%s%s)" % (state, " at " + args.ref if args.ref else ""))


if __name__ == "__main__":
    main()
