"""Run with python3 -m unittest discover -s awakeTests -p 'ReleaseScriptsTests.py'."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


def appcast(version):
    """A signed appcast as scripts/package.sh produces it."""
    build = version.replace("-beta.", "b")
    return (f'<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
            f'<channel><item><sparkle:version>{build}</sparkle:version>'
            f'<enclosure url="https://github.com/PMGWork/awake/releases/download/v{version}/Awake-{version}.zip" '
            f'length="1" sparkle:edSignature="signature"/></item></channel></rss>')


class ReleaseScriptsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        shutil.copytree(ROOT / "scripts", self.root / "scripts")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "commands.jsonl"
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                        COMMAND_LOG=str(self.log), TEST_VERSION="0.6.0-beta.1",
                        TEST_RELEASE_EXISTS="1", TEST_EXPECTED_BRANCH="develop", TEST_BRANCH_MISMATCH="0", DEVELOPER_DIR="/test/Xcode",
                        TEST_APPCAST=appcast("0.6.0-beta.1"), TEST_GIT_LOG=str(self.root / "git.log"),
                        TEST_NOTES=str(self.root / "posted.md"))
        self.stub("gh", '''#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
with open(os.environ['COMMAND_LOG'], 'a') as f: f.write(json.dumps(a) + '\\n')
if a[:2] == ['repo', 'view']: print('PMGWork/awake')
elif '--notes-file' in a:
    with open(a[a.index('--notes-file') + 1]) as source, open(os.environ['TEST_NOTES'], 'w') as target:
        target.write(source.read())
elif a[:2] == ['release', 'download']:
    with open(os.path.join(a[a.index('--dir') + 1], 'appcast.xml'), 'w') as f: f.write(os.environ['TEST_APPCAST'])
elif a[0] == 'api':
    query = a[-1]
    if 'select(' in query:
        if os.environ['TEST_RELEASE_EXISTS'] == '1': print('123')
    elif query == '.draft': print('true')
    elif query.endswith('/123'):
        version = os.environ['TEST_VERSION']
        assets = [{'name': 'appcast.xml'}, {'name': 'Awake-' + version + '.zip', 'size': 1}]
        print(json.dumps(dict(tag_name='v' + version, draft=True,
                              body=os.environ.get('TEST_BODY', ''),
                              assets=json.loads(os.environ.get('TEST_ASSETS', json.dumps(assets))))))
''')
        self.stub("git", '''#!/bin/sh
echo "$*" >> "$TEST_GIT_LOG"
case "$1" in
  remote) echo https://github.com/PMGWork/awake.git ;;
  rev-parse)
    case "$*" in
      *refs/tags*) exit 1 ;;
      *origin/*)
        [ "$2" = "origin/$TEST_EXPECTED_BRANCH" ] || exit 1
        if [ "$TEST_BRANCH_MISMATCH" = 1 ]; then echo other456; else echo abc123; fi ;;
      *) echo abc123 ;;
    esac ;;
esac
''')

    def stub(self, name, content):
        path = self.bin / name
        path.write_text(content)
        path.chmod(0o755)

    def run_script(self, name, *args):
        return subprocess.run(["sh", str(self.root / "scripts" / name), *args],
                              env=self.env, capture_output=True, text=True)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_version_mapping(self):
        for version, expected in [
            ("0.6.0", "0.6.0|0.6.0|false"),
            ("0.6.0-beta.1", "0.6.0|0.6.0b1|true"),
            ("0.6.0-beta.255", "0.6.0|0.6.0b255|true"),
        ]:
            with self.subTest(version=version):
                result = subprocess.run(
                    ["sh", "-c", 'VERSION="$1"; . "$2"; printf "%s|%s|%s" '
                     '"$MARKETING_VERSION" "$BUILD_VERSION" "$IS_PRERELEASE"',
                     "sh", version, str(self.root / "scripts/release-version.sh")],
                    capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, expected)

    def test_invalid_versions_fail_before_external_commands(self):
        self.assertNotEqual(self.run_script("package.sh").returncode, 0)
        for version in ["0.6", "0.6.0-beta.0", "0.6.0-beta.01", "0.6.0-beta.256",
                        "0.6.0-beta.1000", "0.6.0-rc.1", "0.6.0-beta.1;id"]:
            for script in ["release.sh", "package.sh"]:
                with self.subTest(version=version, script=script):
                    self.assertNotEqual(self.run_script(script, version).returncode, 0)
        self.assertFalse(self.log.exists())

    def test_publish_beta_does_not_replace_latest(self):
        result = self.run_script("release.sh", "--publish", "0.6.0-beta.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["release", "edit", "v0.6.0-beta.1", "--draft=false",
                       "--prerelease=true", "--latest=false"], self.calls())
        self.assertIn(["workflow", "run", "update-feeds.yml", "--ref", "main",
                       "--repo", "PMGWork/awake"], self.calls())

    def test_publish_stable_marks_latest(self):
        self.env.update(TEST_VERSION="0.6.0", TEST_APPCAST=appcast("0.6.0"))
        result = self.run_script("release.sh", "--publish", "0.6.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["release", "edit", "v0.6.0", "--draft=false",
                       "--prerelease=false", "--latest"], self.calls())

    def test_beta_creation_requires_develop_head(self):
        self.prepare_artifacts()
        self.env["TEST_BRANCH_MISMATCH"] = "1"
        result = self.run_script("release.sh", "--skip-build", "0.6.0-beta.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HEAD is not origin/develop", result.stderr)
        self.assertFalse(any(c[:2] in [["release", "create"], ["release", "upload"]]
                             for c in self.calls()))

    def test_stable_creation_requires_main_head(self):
        self.env["TEST_EXPECTED_BRANCH"] = "main"
        self.env["TEST_BRANCH_MISMATCH"] = "1"
        result = self.run_script("release.sh", "--skip-build", "0.5.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HEAD is not origin/main", result.stderr)
        self.assertFalse(any(c[:2] in [["release", "create"], ["release", "upload"]]
                             for c in self.calls()))

    def test_stable_draft_from_main(self):
        self.prepare_artifacts()
        dist = self.root / "dist"
        (dist / "Awake-0.5.1.zip").write_bytes(b"a")
        (dist / "appcast.xml").write_text(appcast("0.5.1"))
        self.env.update(TEST_EXPECTED_BRANCH="main", TEST_RELEASE_EXISTS="0")
        result = self.run_script("release.sh", "--skip-build", "0.5.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        creation = next(c for c in self.calls() if c[:2] == ["release", "create"])
        self.assertNotIn("--prerelease", creation)
        self.assertIn("--draft", creation)

    def prepare_artifacts(self):
        dist = self.root / "dist"
        dist.mkdir()
        (dist / "Awake-0.6.0-beta.1.zip").write_bytes(b"a")
        (dist / "appcast.xml").write_text(appcast("0.6.0-beta.1"))

    def test_new_beta_draft_is_prerelease(self):
        self.prepare_artifacts()
        self.env["TEST_RELEASE_EXISTS"] = "0"
        result = self.run_script("release.sh", "--skip-build", "0.6.0-beta.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        creation = next(c for c in self.calls() if c[:2] == ["release", "create"])
        for flag in ["--prerelease", "--latest=false", "--draft", "--verify-tag"]:
            self.assertIn(flag, creation)

    def test_reusing_beta_draft_uploads_without_creation_flags(self):
        self.prepare_artifacts()
        result = self.run_script("release.sh", "--skip-build", "0.6.0-beta.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        upload = next(c for c in self.calls() if c[:2] == ["release", "upload"])
        self.assertIn("--clobber", upload)
        self.assertNotIn("--prerelease", upload)
        self.assertNotIn("--latest=false", upload)

    def test_package_passes_apple_beta_version_to_xcode(self):
        self.stub("xcodebuild", '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['COMMAND_LOG'], 'a') as f: f.write(json.dumps(sys.argv[1:]) + '\\n')
if '-version' in sys.argv: print('Xcode test')
else: sys.exit(42)
''')
        result = self.run_script("package.sh", "0.6.0-beta.1")
        self.assertEqual(result.returncode, 42)
        build = next(c for c in self.calls() if "build" in c)
        self.assertIn("MARKETING_VERSION=0.6.0", build)
        self.assertIn("CURRENT_PROJECT_VERSION=0.6.0b1", build)

    def test_appcast_for_another_version_is_refused_before_release_changes(self):
        stale = appcast("0.6.0-beta.2")
        self.env["TEST_APPCAST"] = stale
        result = self.run_script("release.sh", "--publish", "0.6.0-beta.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("has no signed 0.6.0-beta.1 update", result.stderr)
        self.assertFalse(any(c[:2] == ["release", "edit"] for c in self.calls()))

        self.prepare_artifacts()
        (self.root / "dist/appcast.xml").write_text(stale)
        result = self.run_script("release.sh", "--skip-build", "0.6.0-beta.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(c[:2] in [["release", "create"], ["release", "upload"]]
                             for c in self.calls()))

    def test_dry_run_without_artifacts_prints_the_whole_plan(self):
        self.env["TEST_RELEASE_EXISTS"] = "0"
        result = self.run_script("release.sh", "--dry-run", "0.6.0-beta.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("[dry-run] scripts/package.sh 0.6.0-beta.1", result.stdout)
        self.assertIn("[dry-run] gh release create", result.stdout)

    def test_dry_run_does_not_publish(self):
        result = self.run_script("release.sh", "--publish", "--dry-run", "0.6.0-beta.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--prerelease=true --latest=false", result.stdout)
        self.assertFalse(any(c[:2] == ["release", "edit"] for c in self.calls()))

    def test_wrong_archive_name_or_length_stops_publication_and_drafting(self):
        version = self.env["TEST_VERSION"]
        for archive in [
            {"name": "Awake-0x6x0-betaX1.zip", "size": 1},
            {"name": f"Awake-{version}.zip", "size": 2},
        ]:
            with self.subTest(archive=archive):
                self.env["TEST_ASSETS"] = json.dumps([{"name": "appcast.xml"}, archive])
                result = self.run_script("release.sh", "--publish", version)
                self.assertNotEqual(result.returncode, 0)
        self.prepare_artifacts()
        (self.root / "dist" / f"Awake-{version}.zip").write_bytes(b"longer")
        result = self.run_script("release.sh", "--skip-build", version)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(c[:2] in [["release", "edit"], ["release", "upload"], ["workflow", "run"]]
                             for c in self.calls()))

    def write_checksums(self, data):
        version = self.env["TEST_VERSION"]
        archive = self.root / "dist" / f"Awake-{version}.zip"
        archive.write_bytes(data)
        digest = hashlib.sha256(data).hexdigest()
        archive.with_suffix(".sha256").write_text(f"{digest}  {archive.name}\n")
        (self.root / "dist" / f"release-notes-v{version}.md").write_text("First version\n")
        return digest

    def test_draft_reupload_replaces_only_its_checksum_block(self):
        self.prepare_artifacts()
        version = self.env["TEST_VERSION"]
        self.env["TEST_RELEASE_EXISTS"] = "0"
        old = self.write_checksums(b"a")
        result = self.run_script("release.sh", "--skip-build", version)
        self.assertEqual(result.returncode, 0, result.stderr)
        posted = Path(self.env["TEST_NOTES"])
        original = posted.read_text()
        self.assertIn(old, original)
        edited = original.replace("First version", "Edited in GitHub") + "\n## Credits\nKeep this.\n"
        self.env.update(TEST_RELEASE_EXISTS="1", TEST_BODY=edited)
        new = self.write_checksums(b"b")
        result = self.run_script("release.sh", "--skip-build", version)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(posted.read_text(), edited.replace(old, new))
        self.assertTrue(any(c[:2] == ["release", "edit"] and "--notes-file" in c for c in self.calls()))

    def test_inconsistent_checksums_stop_before_overwriting_draft_assets(self):
        self.prepare_artifacts()
        version = self.env["TEST_VERSION"]
        old = self.write_checksums(b"a")
        archive = self.root / "dist" / f"Awake-{version}.zip"
        self.env["TEST_BODY"] = f"## SHA256\n\n```\n{old}  {archive.name}\n```\n"
        archive.write_bytes(b"b")  # same size but no longer matches the sidecar
        result = self.run_script("release.sh", "--skip-build", version)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match", result.stderr)

        self.write_checksums(b"b")
        self.env["TEST_BODY"] = "## SHA256\n\n```\nManual verification instructions\n```\n"
        result = self.run_script("release.sh", "--skip-build", version)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("customized", result.stderr)
        self.assertFalse(any(c[:2] in [["release", "edit"], ["release", "upload"]] for c in self.calls()))
        self.assertFalse(any(c.startswith(("tag ", "push ")) for c in
                             Path(self.env["TEST_GIT_LOG"]).read_text().splitlines()))

    def test_dry_run_never_fetches_or_changes_dist(self):
        self.prepare_artifacts()
        version = self.env["TEST_VERSION"]
        self.env["TEST_RELEASE_EXISTS"] = "0"
        self.write_checksums(b"a")
        dist = self.root / "dist"
        (dist / f".release-notes-with-checksums-v{version}.md").write_text("keep")
        before = {p.name: p.read_bytes() for p in dist.iterdir()}
        result = self.run_script("release.sh", "--dry-run", version)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(before, {p.name: p.read_bytes() for p in dist.iterdir()})
        calls = Path(self.env["TEST_GIT_LOG"]).read_text().splitlines()
        self.assertFalse(any(c.startswith(("fetch ", "push ", "tag ")) for c in calls))


if __name__ == "__main__":
    unittest.main()
