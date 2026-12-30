#!/usr/bin/env python3
"""Builds the AltStore source of the fork, see the job "altsource_build" in .github/workflows/fork_android.yml.

  altsource.py describe APP                  what the source has to say about a built Runner.app, as JSON
  altsource.py build --release R --app A ... the source itself
  altsource.py validate FEED                 whether AltStore would take it

AltStore compares the source with the app it downloaded and refuses to install at the slightest difference, and one bad
value makes it refuse the whole source. Nobody would notice in CI, so everything of that kind is an error here.
"""

import argparse
from datetime import datetime
import json
from pathlib import Path
import plistlib
import re
import sys
from urllib.parse import quote, urlsplit

APP_NAME = "JHenTai Fork"
SUBTITLE = "JHenTai with filters for the popular and ranklist pages and a recommender on the device."
DESCRIPTION = (
    "A fork of JHenTai with filters for the popular and ranklist pages and a recommender that runs on the device. "
    "It has its own bundle identifier and installs next to the original."
)
TINT_COLOR = "#E6E623"
# AltStore shows the text of a version in a small box
MAX_NOTES = 4000

# The build number is the number of the run plus this, see the build steps in fork_android.yml
BUILD_NUMBER_OFFSET = 100000
IPA_NAME = re.compile(r"JHenTai-fork-(?P<version>[0-9]+(?:\.[0-9]+)*)-(?P<run>[0-9]+)-unsigned\.ipa")

PLIST_KEYS = ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "MinimumOSVersion")
USAGE_SUFFIX = "UsageDescription"


class Refused(Exception):
    """AltStore would reject the source, or the app that it points to."""


def describe_bundle(bundle):
    with open(bundle / "Info.plist", "rb") as file:
        plist = plistlib.load(file)
    return {
        "path": bundle.name,
        **{key: plist.get(key) for key in PLIST_KEYS},
        "usageDescriptions": {key: value for key, value in plist.items() if key.endswith(USAGE_SUFFIX)},
    }


def describe(app):
    """AltStore checks the permissions of the extensions as well as those of the app."""
    return {
        "app": describe_bundle(app),
        "extensions": [
            describe_bundle(extension)
            for directory in ("PlugIns", "Extensions")
            for extension in sorted((app / directory).glob("*.appex"))
        ],
    }


def text(value, what):
    if not isinstance(value, str) or not value.strip():
        raise Refused(f"{what} is missing or empty")
    return value


def find_ipa(release):
    if release.get("draft") or release.get("prerelease"):
        raise Refused("the release is a draft or a prerelease")
    assets = [asset for asset in release.get("assets") or [] if str(asset.get("name", "")).lower().endswith(".ipa")]
    if len(assets) != 1:
        raise Refused(f"the release has {len(assets)} IPA files instead of one")
    return assets[0]


def check_names(asset, tag, version, build):
    """The file and the JSON of the app come from different places, so make sure that they are of the same build."""
    match = IPA_NAME.fullmatch(asset["name"])
    if not match:
        raise Refused(f"unexpected name of the IPA file: {asset['name']!r}")
    if match["version"] != version:
        raise Refused(f"the IPA file is named for version {match['version']}, the app in it is {version}")
    if str(BUILD_NUMBER_OFFSET + int(match["run"])) != build:
        raise Refused(f"the IPA file is named for run {match['run']}, the app in it has the build number {build}")
    if tag != f"fork-{match['version']}-{match['run']}":
        raise Refused(f"the IPA file {asset['name']!r} doesn't belong to the release {tag!r}")


def collect_privacy(info):
    privacy = {}
    # The app comes last: if an extension asks for the same thing, the app's text is the one to show
    for bundle in [*info["extensions"], info["app"]]:
        for key, value in bundle["usageDescriptions"].items():
            privacy[key] = text(value, f"{key} of {bundle['path']}")
    return dict(sorted(privacy.items()))


def build_feed(release, info, repository, branch):
    """The whole source, anew each time: one app with one version."""
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise Refused(f"not the name of a repository: {repository!r}")
    app = info["app"]
    identifier, version, build, minimum_ios = (text(app[key], f"{key} of the app") for key in PLIST_KEYS)
    asset = find_ipa(release)
    check_names(asset, release.get("tag_name"), version, build)

    url = text(asset.get("browser_download_url"), "the URL of the IPA file")
    if not url.startswith(f"https://github.com/{repository}/releases/download/"):
        raise Refused(f"the IPA file is not in a release of {repository}: {url!r}")

    icon = f"https://raw.githubusercontent.com/{repository}/{quote(text(branch, 'the default branch'))}/assets/icon/JHenTai.png"
    website = f"https://github.com/{repository}"
    entry = {
        "version": version,
        "buildVersion": build,
        "date": release.get("published_at"),
        "downloadURL": url,
        "size": asset.get("size"),
        "minOSVersion": minimum_ios,
    }
    notes = (release.get("body") or "").replace("\r\n", "\n").strip()
    if notes:
        entry["localizedDescription"] = notes if len(notes) <= MAX_NOTES else notes[:MAX_NOTES].rstrip() + "…"
    feed = {
        "name": APP_NAME,
        "subtitle": SUBTITLE,
        "description": DESCRIPTION,
        "iconURL": icon,
        "website": website,
        "tintColor": TINT_COLOR,
        "featuredApps": [identifier],
        "apps": [{
            "name": APP_NAME,
            "bundleIdentifier": identifier,
            "developerName": repository.split("/")[0],
            "subtitle": SUBTITLE,
            "localizedDescription": DESCRIPTION,
            "iconURL": icon,
            "tintColor": TINT_COLOR,
            "category": "entertainment",
            "appPermissions": {
                # Unsigned, so there are none. AltStore signs the app with what the user's own profile allows.
                "entitlements": [],
                "privacy": collect_privacy(info),
            },
            "versions": [entry],
        }],
    }
    validate(feed)
    return feed


def check_url(value, what):
    url = urlsplit(text(value, what))
    if url.scheme != "https" or not url.netloc or re.search(r"\s", value):
        raise Refused(f"{what} is not an https URL: {value!r}")


def check_colour(value, what):
    if not isinstance(value, str) or not re.fullmatch(r"#[0-9A-Fa-f]{6}", value):
        raise Refused(f"{what} is not a colour: {value!r}")


def check_date(value, what):
    # Only this form: AltStore doesn't take fractions of a second
    if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", value, re.ASCII):
        raise Refused(f"{what} is not a date like 2026-01-31T12:00:00Z: {value!r}")
    try:
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError as error:
        raise Refused(f"{what} is not a date: {error}") from error


def validate(feed):
    """What AltStore requires of a source."""
    if not isinstance(feed, dict):
        raise Refused("the source is not an object")
    text(feed.get("name"), "the name of the source")
    if "identifier" in feed:
        raise Refused("the source has an identifier: AltStore takes the URL for that, the key is deprecated")
    check_url(feed.get("iconURL"), "iconURL of the source")
    check_colour(feed.get("tintColor"), "tintColor of the source")
    apps = feed.get("apps")
    if not isinstance(apps, list) or not apps:
        raise Refused("the source has no app")
    for app in apps:
        for key in ("name", "bundleIdentifier", "developerName", "localizedDescription"):
            text(app.get(key), f"{key} of the app")
        check_url(app.get("iconURL"), "iconURL of the app")
        if "marketplaceID" in app:
            raise Refused("the app has a marketplaceID, which is only for notarized apps")
        check_colour(app.get("tintColor"), "tintColor of the app")
        validate_permissions(app.get("appPermissions"))
        validate_versions(app.get("versions"))
    featured = feed.get("featuredApps")
    if not isinstance(featured, list) or not featured:
        raise Refused("the source has no list of featuredApps")
    for identifier in featured:
        if identifier not in [app["bundleIdentifier"] for app in apps]:
            raise Refused(f"featuredApps names an app that is not in the source: {identifier!r}")


def validate_permissions(permissions):
    if not isinstance(permissions, dict) or not isinstance(permissions.get("entitlements"), list):
        raise Refused("appPermissions has no list of entitlements")
    if not isinstance(permissions.get("privacy"), dict):
        raise Refused("appPermissions has no privacy")
    for key, value in permissions["privacy"].items():
        text(value, f"{key} in appPermissions")


def validate_versions(versions):
    if not isinstance(versions, list) or not versions:
        raise Refused("the app has no version")
    seen = set()
    for entry in versions:
        pair = tuple(text(entry.get(key), f"{key} of the version") for key in ("version", "buildVersion"))
        if pair in seen:
            raise Refused(f"version {pair[0]} ({pair[1]}) is listed twice")
        seen.add(pair)
        check_date(entry.get("date"), "the date of the version")
        check_url(entry.get("downloadURL"), "downloadURL of the version")
        # bool is an int for Python
        if type(entry.get("size")) is not int or entry["size"] <= 0:
            raise Refused(f"the size of the version is not a number of bytes: {entry.get('size')!r}")
        if not re.fullmatch(r"[0-9]+(\.[0-9]+){0,2}", str(entry.get("minOSVersion"))):
            raise Refused(f"minOSVersion of the version is not an iOS version: {entry.get('minOSVersion')!r}")


def read_json(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("describe")
    command.add_argument("app", type=Path)
    command = commands.add_parser("build")
    command.add_argument("--release", required=True, help="the release as the API of GitHub returns it")
    command.add_argument("--app", required=True, help='what "describe" printed')
    command.add_argument("--repository", required=True, help="owner/name")
    command.add_argument("--branch", required=True, help="the default branch, for the icon")
    command = commands.add_parser("validate")
    command.add_argument("feed")
    args = parser.parse_args()

    if args.command == "validate":
        try:
            validate(read_json(args.feed))
        except (Refused, ValueError) as error:
            sys.exit(f"::error::AltStore would refuse this source: {error}")
        return
    if args.command == "describe":
        result = describe(args.app)
    else:
        try:
            result = build_feed(read_json(args.release), read_json(args.app), args.repository, args.branch)
        except Refused as error:
            sys.exit(f"::error::No source for AltStore: {error}")
    sys.stdout.reconfigure(encoding="utf-8")
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
