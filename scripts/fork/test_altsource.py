#!/usr/bin/env python3
"""Tests of altsource.py."""

import copy
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

from altsource import Refused, build_feed, describe, validate

SCRIPT = Path(__file__).with_name("altsource.py")
REPOSITORY = "somebody/JHenTai"
TAG = "fork-8.0.19-12"
IPA = "JHenTai-fork-8.0.19-12-unsigned.ipa"
URL = f"https://github.com/{REPOSITORY}/releases/download/{TAG}/{IPA}"


def plist(**fields):
    return {
        "CFBundleIdentifier": "example.fork",
        "CFBundleShortVersionString": "8.0.19",
        "CFBundleVersion": "100012",
        "MinimumOSVersion": "15.1",
        "NSFaceIDUsageDescription": "Auth identity",
        "NSPhotoLibraryUsageDescription": "Pick up image to search",
        **fields,
    }


class AltSourceTests(unittest.TestCase):
    def setUp(self):
        self.ipa = {"name": IPA, "size": 12345, "browser_download_url": URL}
        self.release = {
            "tag_name": TAG,
            "draft": False,
            "prerelease": False,
            "published_at": "2026-12-30T05:09:08Z",
            "body": "First line\r\n中文说明 \"quoted\" $value `code`\n",
            "assets": [{"name": "JHenTai-fork-8.0.19-12-arm64-v8a.apk", "size": 1, "browser_download_url": "x"}, self.ipa],
        }
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.app = Path(self.directory.name) / "Runner.app"
        self.write_plist(self.app, plist())

    def write_plist(self, bundle, content):
        bundle.mkdir(parents=True, exist_ok=True)
        with open(bundle / "Info.plist", "wb") as file:
            # As in a built app
            plistlib.dump(content, file, fmt=plistlib.FMT_BINARY)

    def build(self):
        return build_feed(self.release, describe(self.app), REPOSITORY, "main")

    def refuses(self, message):
        with self.assertRaisesRegex(Refused, message):
            self.build()

    def test_feed(self):
        feed = self.build()
        icon = f"https://raw.githubusercontent.com/{REPOSITORY}/main/assets/icon/JHenTai.png"
        self.assertEqual(feed["name"], "JHenTai Fork")
        self.assertEqual(feed["iconURL"], icon)
        self.assertEqual(feed["website"], f"https://github.com/{REPOSITORY}")
        self.assertEqual(feed["tintColor"], "#E6E623")
        self.assertEqual(feed["featuredApps"], ["example.fork"])
        self.assertNotIn("identifier", feed)
        self.assertEqual(len(feed["apps"]), 1)
        app = feed["apps"][0]
        self.assertEqual(app["bundleIdentifier"], "example.fork")
        self.assertEqual(app["developerName"], "somebody")
        self.assertEqual(app["iconURL"], icon)
        self.assertEqual(app["tintColor"], "#E6E623")
        self.assertEqual(app["category"], "entertainment")
        self.assertNotIn("marketplaceID", app)
        self.assertEqual(app["appPermissions"], {
            "entitlements": [],
            "privacy": {
                "NSFaceIDUsageDescription": "Auth identity",
                "NSPhotoLibraryUsageDescription": "Pick up image to search",
            },
        })
        self.assertEqual(app["versions"], [{
            "version": "8.0.19",
            "buildVersion": "100012",
            "date": "2026-12-30T05:09:08Z",
            "downloadURL": URL,
            "size": 12345,
            "minOSVersion": "15.1",
            "localizedDescription": "First line\n中文说明 \"quoted\" $value `code`",
        }])

    def test_release_without_text(self):
        self.release["body"] = None
        self.assertNotIn("localizedDescription", self.build()["apps"][0]["versions"][0])

    def test_long_text_is_cut(self):
        self.release["body"] = "a" * 10000
        self.assertEqual(self.build()["apps"][0]["versions"][0]["localizedDescription"], "a" * 4000 + "…")
        self.release["body"] = "a" * 4000
        self.assertEqual(self.build()["apps"][0]["versions"][0]["localizedDescription"], "a" * 4000)
        self.release["body"] = "a" * 3998 + "  b"
        self.assertEqual(self.build()["apps"][0]["versions"][0]["localizedDescription"], "a" * 3998 + "…")

    def test_property_list_as_text(self):
        with open(self.app / "Info.plist", "wb") as file:
            plistlib.dump(plist(), file, fmt=plistlib.FMT_XML)
        self.assertEqual(self.build()["apps"][0]["versions"][0]["version"], "8.0.19")

    def test_permissions_of_extensions(self):
        self.write_plist(self.app / "PlugIns/Share.appex", {
            "NSFaceIDUsageDescription": "The extension's text", "NSCameraUsageDescription": "Scan",
            "NSSiriUsageDescription": "Talk"})
        self.write_plist(self.app / "Extensions/Widget.appex", {"NSLocationWhenInUseUsageDescription": "Nearby"})
        privacy = self.build()["apps"][0]["appPermissions"]["privacy"]
        self.assertEqual(privacy, {
            "NSCameraUsageDescription": "Scan",
            "NSFaceIDUsageDescription": "Auth identity",
            "NSLocationWhenInUseUsageDescription": "Nearby",
            "NSPhotoLibraryUsageDescription": "Pick up image to search",
            "NSSiriUsageDescription": "Talk",
        })
        self.assertEqual(list(privacy), sorted(privacy))

    def test_permissions_of_two_extensions_in_one_directory(self):
        self.write_plist(self.app / "PlugIns/A.appex", {"NSCameraUsageDescription": "Scan"})
        self.write_plist(self.app / "PlugIns/B.appex", {"NSMicrophoneUsageDescription": "Speak"})
        privacy = self.build()["apps"][0]["appPermissions"]["privacy"]
        self.assertEqual(privacy["NSCameraUsageDescription"], "Scan")
        self.assertEqual(privacy["NSMicrophoneUsageDescription"], "Speak")

    def test_only_usage_texts_are_permissions(self):
        self.write_plist(self.app, plist(
            NSAppTransportSecurity={"NSAllowsArbitraryLoads": True},
            NSLocationTemporaryUsageDescriptionDictionary={"Nearby": "To find it"},
            NFCReaderUsageDescription="Read a tag"))
        self.assertEqual(list(self.build()["apps"][0]["appPermissions"]["privacy"]), [
            "NFCReaderUsageDescription", "NSFaceIDUsageDescription", "NSPhotoLibraryUsageDescription"])

    def test_name_of_the_branch_is_quoted(self):
        feed = build_feed(self.release, describe(self.app), REPOSITORY, "release/1 #2")
        icon = f"https://raw.githubusercontent.com/{REPOSITORY}/release/1%20%232/assets/icon/JHenTai.png"
        self.assertEqual(feed["iconURL"], icon)
        self.assertEqual(feed["apps"][0]["iconURL"], icon)

    def test_refuses_empty_usage_text(self):
        for value in ("", "  ", 1):
            with self.subTest(value=value):
                self.write_plist(self.app, plist(NSCameraUsageDescription=value))
                self.refuses("NSCameraUsageDescription of Runner.app is missing or empty")

    def test_refuses_empty_usage_text_of_extension(self):
        self.write_plist(self.app / "PlugIns/Share.appex", {"NSFaceIDUsageDescription": ""})
        self.refuses("NSFaceIDUsageDescription of Share.appex is missing or empty")

    def test_refuses_missing_keys_of_the_app(self):
        for key in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "MinimumOSVersion"):
            with self.subTest(key=key):
                content = plist()
                del content[key]
                self.write_plist(self.app, content)
                self.refuses(f"{key} of the app is missing")

    def test_refuses_release_without_ipa(self):
        self.release["assets"].remove(self.ipa)
        self.refuses("0 IPA files")

    def test_refuses_two_ipas(self):
        self.release["assets"].append(dict(self.ipa, name="Other.IPA"))
        self.refuses("2 IPA files")

    def test_refuses_unexpected_name(self):
        self.ipa["name"] = "JHenTai_8.0.19+351.ipa"
        self.refuses("unexpected name")

    def test_refuses_other_version(self):
        self.write_plist(self.app, plist(CFBundleShortVersionString="8.0.18"))
        self.refuses("named for version 8.0.19, the app in it is 8.0.18")

    def test_refuses_other_build(self):
        self.write_plist(self.app, plist(CFBundleVersion="100011"))
        self.refuses("named for run 12, the app in it has the build number 100011")

    def test_refuses_other_release(self):
        self.release["tag_name"] = "fork-8.0.19-13"
        self.refuses("doesn't belong to the release")

    def test_refuses_draft_and_prerelease(self):
        for key in ("draft", "prerelease"):
            with self.subTest(key=key):
                self.release.update(draft=False, prerelease=False)
                self.release[key] = True
                self.refuses("draft or a prerelease")

    def test_refuses_bad_date(self):
        for value in (None, "", "2026-12-30", "2026-12-30T05:09:08.123Z", "2026-12-30T05:09:08", "2026-13-30T05:09:08Z",
                      "2026-12-30T05:09:08Z\n"):
            with self.subTest(value=value):
                self.release["published_at"] = value
                self.refuses("the date of the version is not a date")

    def test_refuses_bad_size(self):
        for value in (None, 0, -1, "12345", 1.5, True):
            with self.subTest(value=value):
                self.ipa["size"] = value
                self.refuses("the size of the version")

    def test_refuses_url_of_another_place(self):
        for value in (None, "", URL.replace("https:", "http:"), URL.replace("somebody", "other"),
                      URL.replace("/releases/download/", "/raw/main/")):
            with self.subTest(value=value):
                self.ipa["browser_download_url"] = value
                self.refuses("IPA file")

    def test_refuses_bad_minimum_ios(self):
        for value in ("latest", "15.1 or later", "15.1x", "x15.1", "15.", "15.1.2.3", "15.1\n"):
            with self.subTest(value=value):
                self.write_plist(self.app, plist(MinimumOSVersion=value))
                self.refuses("minOSVersion")

    def test_refuses_bad_repository(self):
        with self.assertRaisesRegex(Refused, "not the name of a repository"):
            build_feed(self.release, describe(self.app), "somebody/JHenTai/x", "main")

    def test_validate(self):
        good = self.build()
        app = good["apps"][0]
        version = app["versions"][0]
        validate(good)
        # Two versions are different ones if either number differs
        for other in ({"version": "8.0.18"}, {"buildVersion": "100011"}):
            validate({**good, "apps": [{**app, "versions": [version, {**version, **other}]}]})
        validate({**good, "apps": [app, {**app, "bundleIdentifier": "example.other"}]})
        # What is wrong, and the source with it
        cases = {
            "no app": {**good, "apps": []},
            "the source has no app": {**good, "apps": {"0": app}},
            "tintColor of the app": {**good, "apps": [app, {**app, "tintColor": None}]},
            "downloadURL of the version is not an https URL": {**good, "apps": [
                {**app, "versions": [{**version, "downloadURL": version["downloadURL"].replace("https:", "http:")}]}]},
            "appPermissions has no privacy": {**good, "apps": [
                {**app, "appPermissions": {"entitlements": [], "privacy": ["NSCameraUsageDescription"]}}]},
            "has an identifier": {**good, "identifier": "x"},
            "name of the source": {**good, "name": ""},
            "marketplaceID": {**good, "apps": [{**app, "marketplaceID": "1"}]},
            "iconURL of the source is not an https URL": {**good, "iconURL": "icon.png"},
            "iconURL of the app is not an https URL": {**good, "apps": [{**app, "iconURL": "icon.png"}]},
            "tintColor of the source is not a colour": {**good, "tintColor": "yellow"},
            "tintColor of the app is not a colour": {**good, "apps": [{**app, "tintColor": "yellow"}]},
            "no list of featuredApps": {**good, "featuredApps": []},
            "not in the source: 'other'": {**good, "featuredApps": ["example.fork", "other"]},
            "no version": {**good, "apps": [{**app, "versions": []}]},
            "listed twice": {**good, "apps": [{**app, "versions": app["versions"] * 2}]},
            "no list of entitlements": {**good, "apps": [{**app, "appPermissions": None}]},
            "no privacy": {**good, "apps": [{**app, "appPermissions": {"entitlements": []}}]},
            "NSCameraUsageDescription in appPermissions": {**good, "apps": [
                {**app, "appPermissions": {"entitlements": [], "privacy": {"NSCameraUsageDescription": None}}}]},
        }
        for message, feed in cases.items():
            with self.subTest(message=message):
                with self.assertRaisesRegex(Refused, message):
                    validate(copy.deepcopy(feed))

    def test_validate_required_keys(self):
        good = self.build()
        for key in ("name", "bundleIdentifier", "developerName", "localizedDescription"):
            for value in (None, "", " "):
                with self.subTest(key=key, value=value):
                    feed = copy.deepcopy(good)
                    feed["apps"][0][key] = value
                    with self.assertRaisesRegex(Refused, f"{key} of the app is missing or empty"):
                        validate(feed)

    def test_validate_colours(self):
        good = self.build()
        validate({**good, "tintColor": "#00aaFF"})
        for value in (None, "", "E6E623", "#E6E", "#E6E62", "#E6E6233", "#E6E62300", "#G6E623", "#E6E623\n", 0xE6E623):
            with self.subTest(value=value):
                with self.assertRaisesRegex(Refused, "tintColor of the source is not a colour"):
                    validate({**good, "tintColor": value})

    def test_validate_urls(self):
        good = self.build()
        for value in (None, "", "icon.png", "http://example.com/a", "https:///a", "https:a", "https://example.com/a b",
                      "https://example.com/a\n"):
            with self.subTest(value=value):
                with self.assertRaisesRegex(Refused, "iconURL of the source"):
                    validate({**good, "iconURL": value})


class CommandLineTests(AltSourceTests):
    """The way that CI calls it."""

    def run_script(self, *arguments):
        return subprocess.run([sys.executable, "-I", SCRIPT, *map(str, arguments)], capture_output=True, encoding="utf-8")

    def build(self):
        directory = Path(self.directory.name)
        described = self.run_script("describe", self.app)
        self.assertEqual(described.returncode, 0, described.stderr)
        (directory / "app.json").write_text(described.stdout, encoding="utf-8")
        (directory / "release.json").write_text(json.dumps(self.release), encoding="utf-8")
        built = self.run_script("build", "--release", directory / "release.json", "--app", directory / "app.json",
                                "--repository", REPOSITORY, "--branch", "main")
        if built.returncode != 0:
            self.assertEqual(built.stdout, "")
            self.assertTrue(built.stderr.startswith("::error::"), built.stderr)
            raise Refused(built.stderr)
        (directory / "feed.json").write_text(built.stdout, encoding="utf-8")
        validated = self.run_script("validate", directory / "feed.json")
        self.assertEqual(validated.returncode, 0, validated.stderr)
        return json.loads(built.stdout)

    def test_validate_fails(self):
        feed = Path(self.directory.name) / "feed.json"
        for content in ("{}", "[]", "not JSON"):
            feed.write_text(content, encoding="utf-8")
            result = self.run_script("validate", feed)
            self.assertEqual(result.returncode, 1)
            self.assertIn("AltStore would refuse this source", result.stderr)

    def test_output_is_utf_8_whatever_the_terminal_has(self):
        self.write_plist(self.app, plist(NSCameraUsageDescription="扫描"))
        # Without -I, which would ignore the variable
        result = subprocess.run([sys.executable, SCRIPT, "describe", self.app], capture_output=True, encoding="utf-8",
                                env={**os.environ, "PYTHONIOENCODING": "ascii"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["app"]["usageDescriptions"]["NSCameraUsageDescription"], "扫描")


if __name__ == "__main__":
    unittest.main()
