#!/usr/bin/env python3
"""Tests of what is written in fork_sync.yml and fork_android.yml themselves.

The jobs that may change something run nothing of the checkout, so their logic can't move into a script. Here the texts of
the steps are taken out of the workflow files and run as the runner does it, in small repositories, with stand-ins for gh
and the tools of Android. Nothing here talks to GitHub. The conditions of the jobs are evaluated by the rules of GitHub
as far as these two files use them.
"""

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github" / "workflows"
REPOSITORY = "somebody/JHenTai"
GIT = shutil.which("git")


class Step:
    def __init__(self, text):
        self.text = text
        self.name = re.match(r"      - name: (.+)", text)[1]
        self.limit = int((re.search(r"^        timeout-minutes: (\d+)$", text, re.M) or [0, 0])[1])
        self.uses = (re.search(r"^        uses: (\S+)$", text, re.M) or [None, None])[1]
        self.condition = (re.search(r"^        if: (.+)$", text, re.M) or [None, None])[1]
        self.run = None
        block = re.search(r"^        run: (\||>-)\n((?:          .*\n|\n)+)", text, re.M)
        inline = re.search(r"^        run: ([^|>\n].*)$", text, re.M)
        if block:
            self.run = textwrap.dedent(block[2])
            if block[1] == ">-":
                self.run = " ".join(self.run.split("\n")).strip()
        elif inline:
            self.run = inline[1]


class Job:
    def __init__(self, name, text):
        self.name = name
        self.head, _, steps = text.partition("    steps:\n")
        self.limit = int(re.search(r"^    timeout-minutes: (\d+)$", self.head, re.M)[1])
        # Without the comments between the steps, which belong to the next one
        self.steps = [Step(re.sub(r"\n(?:      #.*\n)+$", "\n", part.rstrip("\n") + "\n"))
                      for part in re.split(r"^(?=      - name: )", steps, flags=re.M) if part.startswith("      - name: ")]
        needs = re.search(r"^    needs: \[?([^\]\n]+)\]?$", self.head, re.M)
        self.needs = [need.strip() for need in needs[1].split(",")] if needs else []
        condition = re.search(r"^    if: (?:>-\n((?:      .*\n)+)|(.+)\n)", self.head, re.M)
        self.condition = " ".join((condition[1] or condition[2]).split()) if condition else "true"

    def step(self, name):
        found = [step for step in self.steps if step.name == name]
        if len(found) != 1:
            raise AssertionError(f"the job {self.name} has {len(found)} steps named {name!r}")
        return found[0]


def read_workflow(name):
    """Only knows how these two files are written, and stops at anything else that would matter."""
    text = (WORKFLOWS / name).read_text(encoding="utf-8")
    parts = re.split(r"^  (\w+):\n", text.partition("\njobs:\n")[2], flags=re.M)
    jobs = {name: Job(name, text) for name, text in zip(parts[1::2], parts[2::2])}
    for job in jobs.values():
        if not job.steps or any((step.run is None) == (step.uses is None) for step in job.steps):
            raise AssertionError(f"{name}: the job {job.name} is written in a way that this test can't read")
    return jobs


SYNC = read_workflow("fork_sync.yml")
BUILD = read_workflow("fork_android.yml")


# --- The conditions of the jobs

class Value:
    """A value in an expression: GitHub ignores case in texts, and compares values of different types as numbers."""

    def __init__(self, value):
        self.value = value.value if isinstance(value, Value) else value

    def number(self):
        if self.value in (None, ""):
            return 0.0
        try:
            return float(self.value)
        except ValueError:
            return float("nan")

    def __bool__(self):
        return self.value not in (None, "", False, 0)

    def __eq__(self, other):
        other = Value(other)
        if isinstance(self.value, str) and isinstance(other.value, str):
            return self.value.lower() == other.value.lower()
        return self.number() == other.number()

    def __gt__(self, other):
        return self.number() > Value(other).number()


def evaluate(condition, context):
    """Whether the condition of a job holds. The names that it may use are the keys of the context."""
    condition = re.sub(r"^\$\{\{|\}\}$", "", condition).strip()

    def translate(match):
        token = match[0]
        if token[0] == "'":
            return f"Value({token[1:-1]!r})"
        words = {"&&": " and ", "||": " or ", "!": " not ", "true": "True", "always": "always", "cancelled": "cancelled",
                 "format": "format_text"}
        if token in words:
            return words[token]
        if token in ("==", ">") or token.isdigit():
            return token
        return f"context[{token!r}]"

    code = re.sub(r"'[^']*'|&&|\|\||==|!|>|[\w.]+", translate, condition)
    names = {"Value": Value, "context": context, "always": lambda: True, "cancelled": lambda: False,
             "format_text": lambda pattern, value: Value(pattern.value.replace("{0}", str(value.value)))}
    return bool(eval(code, {"__builtins__": {}}, names))


def run_graph(jobs, context, failing=(), outputs=None):
    """What becomes of each job, if those in "failing" fail once they run. Outputs are given as {"job.name": value}."""
    results = {}

    def all_before(name):
        return {name for need in jobs[name].needs for name in (need, *all_before(need))}

    for name, job in jobs.items():
        known = {key: Value(value) for key, value in context.items()}
        for need in job.needs:
            known[f"needs.{need}.result"] = Value(results[need])
            for key, value in (outputs or {}).items():
                if key.startswith(need + ".") and results[need] != "skipped":
                    known[f"needs.{need}.outputs.{key.partition('.')[2]}"] = Value(value)
            for output in re.findall(rf"needs\.{need}\.outputs\.(\w+)", job.condition):
                known.setdefault(f"needs.{need}.outputs.{output}", Value(""))
        # Without one of these functions, everything before must have succeeded
        waits = not re.search(r"\b(always|cancelled|failure|success)\(\)", job.condition)
        if evaluate(job.condition, known) and not (waits and any(results[need] != "success" for need in all_before(name))):
            results[name] = "failure" if name in failing else "success"
        else:
            results[name] = "skipped"
    return results


# --- Running steps

# Answers from a file: a list of [text that the arguments contain, [answers]]. The last answer of a list is given again
# and again. An answer is [status, output, changes], and the changes replace the answers of other entries.
GH = r"""
import json, os, subprocess, sys
arguments = sys.argv[1:]
with open(os.environ["FAKE"] + "/calls", "a") as file:
    file.write(json.dumps(arguments) + "\n")
with open(os.environ["FAKE"] + "/answers.json") as file:
    entries = json.load(file)
for entry in entries:
    if entry[0] in " ".join(arguments):
        status, output, *changes = entry[1].pop(0) if len(entry[1]) > 1 else entry[1][0]
        for key, answers in (changes[0] if changes else {}).items():
            next(other for other in entries if other[0] == key)[1] = answers
        with open(os.environ["FAKE"] + "/answers.json", "w") as file:
            json.dump(entries, file)
        if status == 0 and "--jq" in arguments:
            output = subprocess.run(["jq", "-r", arguments[arguments.index("--jq") + 1]], input=output,
                                    capture_output=True, text=True, check=True).stdout
        sys.stdout.write(output)
        sys.exit(status)
sys.exit("gh: no answer for " + " ".join(arguments))
"""


class StepTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.work = self.root / "work"
        self.temp = self.root / "temp"
        self.bin = self.root / "bin"
        for path in (self.work, self.temp, self.bin):
            path.mkdir()
        (self.root / "gitconfig").write_text(
            "[user]\n\tname = Somebody\n\temail = somebody@example.invalid\n[init]\n\tdefaultBranch = fork\n")
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}", "HOME": str(self.root), "FAKE": str(self.root), "LC_ALL": "C.UTF-8",
            "GIT_CONFIG_GLOBAL": str(self.root / "gitconfig"), "GIT_CONFIG_NOSYSTEM": "1",
            "RUNNER_TEMP": str(self.temp), "GITHUB_REPOSITORY": REPOSITORY, "GH_REPO": REPOSITORY,
            "GITHUB_SERVER_URL": "https://github.com", "GITHUB_RUN_NUMBER": "14", "GITHUB_SHA": "c0ffee",
            "UPSTREAM_REPOSITORY": "upstream/JHenTai", "UPSTREAM_FOLLOW": "releases", "UPSTREAM_BRANCH": "master",
            "WATCHED_WORKFLOWS": "build_publish.yml", "BRANCH": "fork",
        }
        self.tool("sleep", "exit 0")
        self.tool("gh", f"exec {sys.executable} -I {self.root}/gh.py \"$@\"")
        (self.root / "gh.py").write_text(GH)
        self.gh()

    def tool(self, name, script, directory=None):
        path = (directory or self.bin) / name
        path.write_text(f"#!/usr/bin/env bash\n{script}\n")
        path.chmod(0o755)

    def gh(self, *entries):
        (self.root / "answers.json").write_text(json.dumps(entries))
        (self.root / "calls").write_text("")

    def calls(self, text):
        calls = [json.loads(line) for line in (self.root / "calls").read_text().splitlines()]
        return [call for call in calls if text in " ".join(call)]

    def run_step(self, job, name, **env):
        """Sets status, log, outputs and summary."""
        for file in ("output", "summary", "env"):
            (self.root / file).write_text("")
        script = self.root / "step.sh"
        script.write_text(job.step(name).run)
        result = subprocess.run(
            ["bash", "--noprofile", "--norc", "-eo", "pipefail", script], cwd=self.work, encoding="utf-8",
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            env={**self.env, "GITHUB_OUTPUT": str(self.root / "output"), "GITHUB_STEP_SUMMARY": str(self.root / "summary"),
                 "GITHUB_ENV": str(self.root / "env"), **env})
        self.status, self.log = result.returncode, result.stdout
        self.outputs = dict(line.split("=", 1) for line in (self.root / "output").read_text().splitlines())
        self.summary = (self.root / "summary").read_text()
        return self.status

    def succeeds(self, *arguments, **env):
        self.assertEqual(self.run_step(*arguments, **env), 0, self.log)

    def fails(self, message, *arguments, **env):
        self.assertNotEqual(self.run_step(*arguments, **env), 0, self.log)
        self.assertRegex(self.log, r"(?m)^::error.*::.*" + message)

    def git(self, *arguments, cwd=None):
        return subprocess.run([GIT, *arguments], cwd=cwd or self.work, env=self.env, check=True, capture_output=True,
                              encoding="utf-8").stdout.strip()

    def commit(self, file, text, cwd=None):
        path = (cwd or self.work) / file
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        self.git("add", "-A", cwd=cwd)
        self.git("commit", "--quiet", "-m", text, cwd=cwd)
        return self.git("rev-parse", "HEAD", cwd=cwd)


# --- fork_sync.yml

class SyncMergeTest(StepTest):
    job = SYNC["merge"]

    def test_last_word(self):
        name = "Stop if upstream is not merged"
        step = self.job.step(name)
        self.assertIs(step, self.job.steps[-1])
        # Skipped, it would say nothing
        self.assertIsNone(step.condition)
        self.assertIn("STATE: ${{ steps.merge.outputs.state }}\n", step.text)
        for state in ("up-to-date", "merged"):
            self.succeeds(self.job, name, STATE=state)
            self.assertEqual(self.summary, "")
        self.fails("merged by hand", self.job, name, STATE="conflict")
        for state in ("regenerate", "failed", "", "merged up-to-date"):
            with self.subTest(state=state):
                self.fails("came to no end", self.job, name, STATE=state)
                self.assertIn("### The merge came to no end", self.summary)

    def test_script_is_run_from_the_copy(self):
        # Says where it is and what it got, then changes itself in the working tree, as a merge can
        script = ('echo "$0 $*" > "$FAKE/ran"; echo "$UPSTREAM_URL $UPSTREAM_TAG" >> "$FAKE/ran"\n'
                  'echo "state=merged" >> "$SYNC_OUTPUT"\n')
        self.git("init", "--quiet")
        self.commit("scripts/fork/sync_upstream.sh", "#!/usr/bin/env bash\n" + script)
        (self.work / "scripts/fork/sync_upstream.sh").chmod(0o755)
        self.commit("scripts/fork/retry.sh", "retry")
        self.succeeds(self.job, "Copy the fork's scripts")
        (self.work / "scripts/fork/sync_upstream.sh").write_text("#!/usr/bin/env bash\necho upstream > \"$FAKE/ran\"\n")
        (self.temp / "upstream-tag").write_text("v8.0.19\n")
        self.succeeds(self.job, "Merge")
        place, given = (self.root / "ran").read_text().splitlines()
        self.assertEqual(place, f"{self.temp}/fork-scripts/sync_upstream.sh merge")
        self.assertEqual(given, "https://github.com/upstream/JHenTai.git v8.0.19")
        self.assertEqual(self.outputs, {"state": "merged"})
        # It looks for this one next to itself
        self.assertTrue((self.temp / "fork-scripts/retry.sh").exists())

    def test_nothing_but_git_works_with_the_merge(self):
        names = [step.name for step in self.job.steps]
        after = self.job.steps[names.index("Merge"):]
        self.assertEqual([step.uses for step in after if step.uses], ["actions/upload-artifact@v4"])
        for step in after:
            for word in ("flutter", "dart", "python", "npm", "scripts/fork/"):
                self.assertNotIn(word, step.run or "", step.name)

    def test_latest_release(self):
        name = "Find upstream's latest release"
        self.gh(["releases/latest", [[1, ""], [0, '{"tag_name": "v8.0.19+351"}']]])
        self.succeeds(self.job, name)
        self.assertEqual((self.temp / "upstream-tag").read_text(), "v8.0.19+351\n")
        for answers, message in (([[1, ""]], "could not be read"), ([[0, "{}"]], "names no release")):
            with self.subTest(message=message):
                self.gh(["releases/latest", answers])
                self.fails(message, self.job, name)
                self.assertIn("not known", self.summary)
                self.succeeds(self.job, name, UPSTREAM_FOLLOW="branch")
                self.assertIn("::warning::", self.log)
                self.assertEqual((self.temp / "upstream-tag").read_text().strip(), "")


class SyncPushTest(StepTest):
    job = SYNC["push"]

    def setUp(self):
        super().setUp()
        self.origin = self.root / "origin.git"
        self.git("init", "--quiet", "--bare", self.origin)
        self.git("init", "--quiet")
        base = self.commit("app.txt", "one")
        self.head = self.commit("fork.txt", "fork")
        self.git("checkout", "--quiet", "--detach", base)
        self.target = self.commit("app.txt", "two")
        self.git("checkout", "--quiet", "fork")
        self.git("remote", "add", "origin", self.origin)
        self.git("push", "--quiet", "origin", "fork")
        self.tool("git", f"""
case "$1:$MODE" in
  push:lost | push:lost-dark) "{GIT}" "$@"; touch "$FAKE/lost"; exit 1 ;;
  push:refused) exit 1 ;;
  push:moved) "{GIT}" push --quiet --force origin "$TARGET:refs/heads/fork"; exit 1 ;;
  push:race) "{GIT}" push --quiet --force origin "$OTHER:refs/heads/fork" ;;
  ls-remote:lost-dark) [ ! -e "$FAKE/lost" ] || exit 128 ;;
esac
exec "{GIT}" "$@" """)
        self.merge()

    def merge(self, change=None):
        """A merge with the two parents, and the bundle with it."""
        self.git("checkout", "--quiet", "--detach", self.head)
        self.git("merge", "--quiet", "--no-ff", "--no-commit", self.target)
        if change:
            change()
        self.git("commit", "--quiet", "-m", "Merge")
        self.merged = self.git("rev-parse", "HEAD")
        self.git("update-ref", "refs/sync/merge", self.merged)
        (self.temp / "merge").mkdir(exist_ok=True)
        bundle = self.temp / "merge/merge.bundle"
        self.git("bundle", "create", "--quiet", bundle, "refs/sync/merge", f"^{self.head}")
        self.git("update-ref", "-d", "refs/sync/merge")
        self.git("checkout", "--quiet", "fork")
        self.sha256 = hashlib.sha256(bundle.read_bytes()).hexdigest()

    def push(self, mode="", **env):
        return {"HEAD_BEFORE": self.head, "TARGET": self.target, "MERGE": self.merged, "BUNDLE_SHA256": self.sha256,
                "MODE": mode, **env}

    def tip(self):
        return self.git("rev-parse", "fork", cwd=self.origin)

    def test_push(self):
        self.succeeds(self.job, "Verify and push", **self.push())
        self.assertEqual(self.tip(), self.merged)
        self.assertIn("### Pushed\n", self.summary)

    def test_arrived_although_there_was_an_error(self):
        self.succeeds(self.job, "Verify and push", **self.push("lost"))
        self.assertEqual(self.tip(), self.merged)
        self.assertIn("### Pushed\n", self.summary)

    def test_refused(self):
        self.fails("GitHub refused", self.job, "Verify and push", **self.push("refused"))
        self.assertEqual(self.tip(), self.head)
        self.assertIn("### Not pushed\n", self.summary)

    def test_moved_meanwhile(self):
        self.fails("Somebody pushed", self.job, "Verify and push", **self.push("moved"))
        self.assertIn("### Not pushed\n", self.summary)

    def test_moved_at_the_last_moment(self):
        """Between the look at the branch and the push. Then it is the server that refuses."""
        other = self.commit("fork.txt", "somebody's")
        self.fails("Somebody pushed", self.job, "Verify and push", **self.push("race", OTHER=other))
        self.assertEqual(self.tip(), other)

    def test_moved_before(self):
        self.git("push", "--quiet", "origin", f"{self.target}:refs/heads/fork", "--force")
        self.fails("Somebody pushed", self.job, "Verify and push", **self.push())
        self.assertEqual(self.tip(), self.target)

    def test_nobody_knows(self):
        self.fails("doesn't say whether", self.job, "Verify and push", **self.push("lost-dark"))
        self.assertIn("### Pushed or not\n", self.summary)

    def test_something_else_than_was_tested(self):
        for message, env in {
            "not the one that was made": {"BUNDLE_SHA256": "0" * 64},
            "another commit": {"MERGE": self.head},
            "other parents": {"TARGET": self.head},
        }.items():
            with self.subTest(message=message):
                self.git("update-ref", "-d", "refs/sync/merge")
                self.fails(message, self.job, "Verify and push", **self.push(**env))
                self.assertEqual(self.tip(), self.head)

    def test_changed_workflows(self):
        def add_workflow():
            (self.work / ".github/workflows").mkdir(parents=True)
            (self.work / ".github/workflows/new.yml").write_text("on: push")
            self.git("add", "-A")

        def add_hidden_submodule():
            self.git("update-index", "--add", "--cacheinfo", f"160000,{self.head},.github/workflows/new")
            # Read from the working tree, which has the merge in it if upstream's files are checked out
            (self.work / ".gitmodules").write_text(
                '[submodule "x"]\n\tpath = .github/workflows/new\n\turl = x\n\tignore = all\n')

        for change in (add_workflow, add_hidden_submodule):
            with self.subTest(change=change.__name__):
                self.merge(change)
                self.fails("changes workflow files", self.job, "Verify and push", **self.push())
                self.assertEqual(self.tip(), self.head)


class SyncReleaseTest(StepTest):
    job = SYNC["release"]
    RUNS = "workflows/fork_android.yml/runs"

    def setUp(self):
        super().setUp()
        self.git("init", "--quiet")
        self.old = self.commit("app.txt", "one")
        self.git("tag", "fork-8.0.18-9")
        self.upstream = self.commit("app.txt", "two")
        for tag in ("fork-8.0.19-10", "fork-8.0.19-11"):
            self.git("tag", tag)

    def decide(self, expected, *releases, runs=(), **env):
        """Each release is its tag and the ends of its files."""
        releases = [{"tag_name": tag, "draft": "draft" in files, "prerelease": "prerelease" in files,
                     "assets": [{"name": f"JHenTai-fork-x.{end}"} for end in files if end in ("apk", "ipa", "txt")]}
                    for tag, *files in releases]
        self.gh([f"repos/{REPOSITORY}/releases", [[0, json.dumps(releases)]]],
                [self.RUNS, [[0, json.dumps({"workflow_runs": [{"id": 1, "status": status} for status in runs]})]]])
        self.succeeds(self.job, "Decide", **{
            "RELEASE": "auto", "UPSTREAM_TAG": "v8.0.19", "UPSTREAM_COMMIT": self.upstream, **env})
        self.assertEqual(self.outputs, {"start": expected}, self.log)

    def test_released_already(self):
        self.decide("false", ("fork-8.0.18-9", "apk", "ipa"), ("fork-8.0.19-10", "apk", "ipa"))
        self.assertIn("with an APK and an IPA, fork-8.0.19-10, contains", self.summary)

    def test_not_released_yet(self):
        self.decide("true", ("fork-8.0.18-9", "apk", "ipa"), ("fork-assets-1", "apk", "ipa"))
        self.assertIn("(the newest of these: fork-8.0.18-9)", self.summary)
        self.decide("true")
        self.assertIn("(the newest of these: none)", self.summary)

    def test_partial_releases_do_not_count(self):
        for files in (("apk",), ("ipa",), (), ("apk", "txt"), ("apk", "ipa", "draft"), ("apk", "ipa", "prerelease")):
            with self.subTest(files=files):
                self.decide("true", ("fork-8.0.18-9", "apk", "ipa"), ("fork-8.0.19-10", *files))
                self.assertIn("(the newest of these: fork-8.0.18-9)", self.summary)
        self.decide("false", ("fork-8.0.19-11", "apk"), ("fork-8.0.19-10", "apk", "ipa"))

    def test_the_run_counts_and_not_the_order(self):
        self.decide("false", ("fork-8.0.19-10", "apk", "ipa"), ("fork-8.0.18-9", "apk", "ipa"))

    def test_a_build_is_running(self):
        for status in ("queued", "in_progress", "waiting"):
            self.decide("false", ("fork-8.0.18-9", "apk", "ipa"), runs=("completed", status))
        self.decide("true", ("fork-8.0.18-9", "apk", "ipa"), runs=("completed",))

    def test_choice_of_a_person(self):
        self.decide("false", ("fork-8.0.18-9", "apk", "ipa"), RELEASE="never")
        self.decide("true", ("fork-8.0.19-10", "apk", "ipa"), RELEASE="always")

    def test_upstream_is_not_in_the_branch(self):
        self.git("reset", "--quiet", "--hard", self.old)
        self.decide("false", ("fork-8.0.18-9", "apk", "ipa"))
        self.decide("false", UPSTREAM_COMMIT="", UPSTREAM_TAG="")

    def test_errors_are_no_decision(self):
        self.gh([f"repos/{REPOSITORY}/releases", [[1, ""]]])
        env = {"RELEASE": "auto", "UPSTREAM_TAG": "v8.0.19", "UPSTREAM_COMMIT": self.upstream}
        self.assertNotEqual(self.run_step(self.job, "Decide", **env), 0)
        self.assertEqual(self.outputs, {})
        self.fails("can't be compared", self.job, "Decide", **{**env, "UPSTREAM_COMMIT": "1" * 40})
        self.assertEqual(self.outputs, {})

    def start(self, *answers):
        """Each answer is a status line, what comes after the headers, and whether there is a build afterwards."""
        def runs(*ids):
            return [[0, json.dumps({"workflow_runs": [{"id": number, "status": "queued"} for number in ids]})]]

        self.gh(["/dispatches", [
            [0 if line.startswith("HTTP/2.0 2") else 1, f"{line}\nA: b\r\n\r\n{body}" if line else "",
             {self.RUNS: runs(5, 7)} if started else {}] for line, body, started in answers]],
            [self.RUNS, runs(5)])
        self.run_step(self.job, "Start build", UPSTREAM_TAG="v8.0.19")
        return len(self.calls("/dispatches"))

    def test_start(self):
        self.assertEqual(self.start(("HTTP/2.0 200 OK", '{"workflow_run_id": 42}', True)), 1)
        self.assertEqual(self.outputs, {"run_id": "42"})
        self.assertEqual(json.loads((self.temp / "dispatch.json").read_text()), {"ref": "fork", "inputs": {
            "android": "true", "ios": "true", "release": "true", "upstream_tag": "v8.0.19"}})
        self.assertEqual(self.start(("HTTP/2.0 204 No Content", "", True)), 1)
        self.assertEqual(self.outputs, {"run_id": "7"})

    def test_start_without_the_version_of_the_api(self):
        self.assertEqual(self.start(("HTTP/2.0 400 Bad Request", "{}", False), ("HTTP/2.0 204 No Content", "", True)), 2)
        self.assertEqual(self.outputs, {"run_id": "7"})
        self.assertEqual(["-H" in call for call in self.calls("/dispatches")], [True, False])

    def test_start_never_happens_twice(self):
        for line in ("HTTP/2.0 502 Bad Gateway", ""):
            with self.subTest(line=line):
                self.assertEqual(self.start((line, "<html>", True), ("HTTP/2.0 204 No Content", "", True)), 1)
                self.assertEqual(self.outputs, {"run_id": "7"})
                self.assertEqual(self.start((line, "<html>", False), ("HTTP/2.0 204 No Content", "", True)), 1)
                self.assertNotEqual(self.status, 0)

    def test_wait(self):
        def runs(*states):
            self.gh(["actions/runs/42", [
                [0, json.dumps({"status": status, "conclusion": conclusion})] for status, conclusion in states]])

        runs(("queued", None), ("in_progress", None), ("completed", "success"))
        self.succeeds(self.job, "Wait for build", RUN_ID="42")
        self.assertIn("the release is out", self.summary)
        for conclusion in ("failure", "cancelled", "timed_out"):
            runs(("in_progress", None), ("completed", conclusion))
            self.fails(f'ended with "{conclusion}"', self.job, "Wait for build", RUN_ID="42")
            self.assertIn('"Re-run failed jobs"', self.summary)
        self.gh(["actions/runs/42", [[1, ""]]])
        self.fails("doesn't say how", self.job, "Wait for build", RUN_ID="42")


class SyncNoticeTest(StepTest):
    def test_notice(self):
        self.fails("changed build_publish.yml", SYNC["notice"], "Tell about changes to upstream's build",
                   UPSTREAM_NAME="v8.0.19", HEAD_BEFORE="aaa", TARGET="bbb", MERGE="ccc")
        self.assertIn("### Nothing is broken", self.summary)
        self.assertIn(f"git fetch --no-tags https://github.com/{REPOSITORY}.git ccc\n", self.summary)
        self.assertIn("git diff aaa...bbb -- .github/workflows/build_publish.yml\n", self.summary)


# --- fork_android.yml

class BuildVersionTest(StepTest):
    def version(self, line):
        (self.work / "pubspec.yaml").write_text(f"name: jhentai\n{line}\nenvironment:\n  sdk: x\n")
        return {}

    def test_accepted(self):
        for version in ("8.0.19", "8.1", "8.0.19.1", "10.20.30"):
            for suffix in ("", "+351"):
                self.succeeds(BUILD["test"], "Version", **self.version(f"version: {version}{suffix}"))
                self.assertEqual(self.outputs, {"version": version})

    def test_refused(self):
        for line in ("version: 8.1.0-beta.1+350", "version: 8", "version: 8.0.0.0.1", "version: '8.0.19'", "version: 8.0.x",
                     "version: 8..1", "version: 8.0.19$(id)", "versions: 8.0.19", "version:"):
            with self.subTest(line=line):
                self.fails("version", BUILD["test"], "Version", **self.version(line))
                self.assertEqual(self.outputs, {})

    def test_before_anything_of_the_checkout_runs(self):
        self.assertEqual([step.name for step in BUILD["test"].steps[:3]], ["Check inputs", "Checkout", "Version"])

    def test_upstream_tag(self):
        for tag in ("", "v8.0.19", "v8.0.19+351"):
            self.succeeds(BUILD["test"], "Check inputs", UPSTREAM_TAG=tag)
            self.assertEqual(self.outputs, {"upstream_tag": tag})
        for tag in ("8.0.19", "v8;id", "v8\nx=y", "v8/../x", "v" + "1" * 70):
            self.fails("upstream_tag", BUILD["test"], "Check inputs", UPSTREAM_TAG=tag)
            self.assertEqual(self.outputs, {})


class BuildSignTest(StepTest):
    job = BUILD["sign"]
    APK = "JHenTai-fork-8.0.19-14-arm64-v8a.apk"
    CERTIFICATE = "ab" * 32

    def setUp(self):
        super().setUp()
        self.tools = self.root / "sdk/build-tools/37.0.0"
        self.tools.mkdir(parents=True)
        (self.root / "sdk/build-tools/9.0.0").mkdir()
        self.env.update(ANDROID_HOME=str(self.root / "sdk"), BUILD_TOOLS=str(self.tools), APK=self.APK,
                        EXPECTED_CERT_SHA256=self.CERTIFICATE)
        self.tool("zipalign", 'exit "${ALIGNED:-0}"', self.tools)
        (self.work / "unsigned").mkdir()
        (self.work / "unsigned/app.apk").write_text("unsigned")

    def verify(self, text, status=0):
        (self.root / "certificates").write_text(text)
        self.tool("apksigner", f'cat "$FAKE/certificates"; exit {status}', self.tools)
        (self.work / self.APK).write_text("the signed APK")
        return self.job, "Verify signature"

    def test_right_certificate(self):
        # As version 36 of the build tools writes it, and version 37
        for signer in ("Signer #1", "V2 Signer:"):
            self.succeeds(*self.verify(f"Verifies\n{signer} certificate DN: CN=x\n"
                                       f"{signer} certificate SHA-256 digest: {self.CERTIFICATE}\n"
                                       f"{signer} certificate SHA-1 digest: {'0' * 40}\n"))
            self.assertEqual(self.outputs, {"sha256": hashlib.sha256(b"the signed APK").hexdigest()})

    def test_wrong_certificate(self):
        line = "Signer #1 certificate SHA-256 digest: "
        for text in (f"{line}{'cd' * 32}\n", f"{line}{self.CERTIFICATE}\n{line}{'cd' * 32}\n", "Verifies\n", "",
                     f"{line}{self.CERTIFICATE[:-2]}\n"):
            with self.subTest(text=text):
                self.fails("not signed with the certificate of the fork", *self.verify(text))
                self.assertEqual(self.outputs, {})

    def test_bad_signature(self):
        self.assertNotEqual(self.run_step(*self.verify(f"certificate SHA-256 digest: {self.CERTIFICATE}\n", 1)), 0)
        self.assertEqual(self.outputs, {})

    def test_not_aligned(self):
        self.assertNotEqual(self.run_step(*self.verify(f"certificate SHA-256 digest: {self.CERTIFICATE}\n"), ALIGNED="1"), 0)
        self.assertEqual(self.outputs, {})

    def test_sign(self):
        self.tool("apksigner", 'printf "%s\\n" "$@" > "$FAKE/arguments"; cat "$RUNNER_TEMP/upload-keystore.jks" > "$FAKE/key"',
                  self.tools)
        self.succeeds(self.job, "Sign", KEYSTORE_BASE64=base64.b64encode(b"the key").decode(), KEYSTORE_PASSWORD="secret")
        self.assertEqual((self.root / "key").read_text(), "the key")
        arguments = (self.root / "arguments").read_text().split("\n")
        self.assertNotIn("secret", " ".join(arguments))
        for option, value in {"--v1-signing-enabled": "false", "--v2-signing-enabled": "true", "--v3-signing-enabled": "false",
                              "--v4-signing-enabled": "false", "--in": "unsigned/app.apk", "--out": self.APK}.items():
            self.assertEqual(arguments[arguments.index(option) + 1], value, option)

        # It is gone before anything else runs, whatever became of it
        names = [step.name for step in self.job.steps]
        self.assertEqual(names[names.index("Sign") + 1], "Remove signing material")
        self.assertEqual(self.job.step("Remove signing material").condition, "always()")
        self.assertTrue((self.temp / "upload-keystore.jks").exists())
        self.succeeds(self.job, "Remove signing material")
        self.assertEqual(list(self.temp.iterdir()), [])

    def test_no_key(self):
        for env in ({"KEYSTORE_BASE64": "", "KEYSTORE_PASSWORD": "x"}, {"KEYSTORE_BASE64": "eA==", "KEYSTORE_PASSWORD": ""}):
            self.fails("is not set", self.job, "Sign", **env)

    def test_newest_tools(self):
        self.succeeds(self.job, "Align")
        self.assertEqual((self.root / "env").read_text(), f"BUILD_TOOLS={self.tools}\n")


class BuildReleaseTest(StepTest):
    job = BUILD["release"]
    APK = "artifacts/android/JHenTai-fork-8.0.19-14-arm64-v8a.apk"
    IPA = "artifacts/ios/JHenTai-fork-8.0.19-14-unsigned.ipa"

    def setUp(self):
        super().setUp()
        self.env.update(VERSION="8.0.19", TAG="fork-8.0.19-14", WITH_ANDROID="true", WITH_IOS="true", UPSTREAM_TAG="",
                        EXPECTED_IOS_MINIMUM="15.1", APK_SHA256=hashlib.sha256(b"apk").hexdigest())
        for file, text in ((self.APK, "apk"), (self.IPA, "ipa")):
            (self.work / file).parent.mkdir(parents=True)
            (self.work / file).write_text(text)
        self.releases()

    def releases(self, *tags, failures=0, more=()):
        answer = json.dumps([{"tag_name": tag, "draft": False, "prerelease": False} for tag in tags])
        self.gh(["release create", [[0, ""]]], *more,
                [f"repos/{REPOSITORY}/releases", [[1, ""]] * failures + [[0, answer]]])

    def released(self):
        """The files and the options of the release that was made."""
        calls = self.calls("release create")
        self.assertEqual(len(calls), 1, self.log)
        self.assertEqual(calls[0][:3], ["release", "create", "fork-8.0.19-14"])
        end = calls[0].index("--target")
        return calls[0][3:end], calls[0][end:]

    def refused(self, message, **env):
        self.fails(message, self.job, "Release", **env)
        self.assertEqual(self.calls("release create"), [])

    def test_both(self):
        self.succeeds(self.job, "Release")
        files, options = self.released()
        self.assertEqual(files, [self.APK, self.IPA])
        self.assertEqual(options, ["--target", "c0ffee", "--title", "fork-8.0.19-14", "--notes-file", "notes.md", "--latest=true"])
        notes = (self.work / "notes.md").read_text()
        self.assertIn("`.apk`", notes)
        self.assertIn("`.ipa`", notes)

    def test_one_platform(self):
        for left_out, without, expected in (("WITH_IOS", self.IPA, self.APK), ("WITH_ANDROID", self.APK, self.IPA)):
            with self.subTest(left_out=left_out):
                self.releases()
                # Even if it is there
                self.succeeds(self.job, "Release", **{left_out: "false"})
                self.assertEqual(self.released()[0], [expected])
                self.assertNotIn(f"`{Path(without).suffix}`", (self.work / "notes.md").read_text())
        self.releases()
        shutil.rmtree(self.work / "artifacts/android")
        self.succeeds(self.job, "Release", WITH_ANDROID="false", APK_SHA256="")
        self.assertEqual(self.released()[0], [self.IPA])

    def test_other_files_are_left_out(self):
        for file in ("artifacts/evil.apk", "artifacts/android/evil.apk", "artifacts/ios/evil.apk", "artifacts/ios/evil.ipa"):
            (self.work / file).write_text("evil")
        self.succeeds(self.job, "Release")
        self.assertEqual(self.released()[0], [self.APK, self.IPA])

    def test_another_apk(self):
        (self.work / self.APK).write_text("evil")
        self.refused('not the one that the job "sign" made')

    def test_no_checksum(self):
        self.refused('not the one that the job "sign" made', APK_SHA256="")

    def test_missing_files(self):
        for file, message in ((self.APK, "the APK is missing"), (self.IPA, "the IPA is missing")):
            with self.subTest(file=file):
                path = self.work / file
                other = path.rename(path.with_name("other" + path.suffix))
                self.refused(message)
                other.rename(path)

    def test_latest(self):
        for tags, latest in (((), "true"), (("fork-8.0.18-9", "fork-8.0.19-13"), "true"), (("fork-8.0.19-14",), "true"),
                             (("fork-8.0.18-9", "fork-8.0.19-15", "fork-8.0.18-10"), "false"),
                             (("fork-assets-99", "v8.0.20-99", "fork-8.1.0-beta-99"), "true")):
            with self.subTest(tags=tags):
                self.releases(*tags)
                self.succeeds(self.job, "Release")
                self.assertEqual(self.released()[1][-1], f"--latest={latest}")

    def test_releases_can_not_be_read(self):
        self.releases("fork-8.0.19-15", failures=2)
        self.succeeds(self.job, "Release")
        self.assertEqual(self.released()[1][-1], "--latest=false")
        self.releases(failures=9)
        self.refused("can't be read")

    def test_notes_of_upstream(self):
        body = "- by @someone\r\n$(id) `x`\n" + "字" * 30000
        self.releases(more=[["repos/upstream/JHenTai/releases/tags/v8.0.19%2B351", [[0, json.dumps({"body": body})]]]])
        self.succeeds(self.job, "Release", UPSTREAM_TAG="v8.0.19+351")
        notes = (self.work / "notes.md").read_text(encoding="utf-8")
        self.assertIn("[`v8.0.19+351`](https://github.com/upstream/JHenTai/releases/tag/v8.0.19%2B351)", notes)
        self.assertIn("- by @\u200bsomeone\n$(id) `x`\n", notes)
        self.assertLess(len(notes), 21000)
        # They are not worth a release
        self.releases(more=[["repos/upstream/", [[1, ""]]]])
        self.succeeds(self.job, "Release", UPSTREAM_TAG="v8.0.19+351")
        self.released()

    def test_artifacts(self):
        """Each by its name, and only if it was asked for."""
        downloads = [step for step in self.job.steps if step.uses]
        self.assertEqual([step.condition for step in downloads], ["inputs.android", "inputs.ios"])
        for step, name, path in zip(downloads, ("fork-android-arm64", "fork-ios"), ("artifacts/android", "artifacts/ios")):
            self.assertTrue(step.text.endswith(f"        with:\n          name: {name}\n          path: {path}\n"), step.text)

        def uploads(job):
            return [re.search(r"^          name: (.+)$", step.text, re.M)[1]
                    for step in BUILD[job].steps if (step.uses or "").startswith("actions/upload-artifact@")]

        self.assertEqual(uploads("android"), ["unsigned-android-arm64"])
        self.assertEqual(uploads("sign"), ["fork-android-arm64"])
        self.assertEqual(uploads("ios"), ["fork-ios", "ios-app-description"])
        self.assertIn("name: unsigned-android-arm64\n", BUILD["sign"].step("Download Artifact").text)

    def test_checksum_comes_from_sign(self):
        self.assertIn("    outputs:\n      apk_sha256: ${{ steps.verify.outputs.sha256 }}\n", BUILD["sign"].head)
        self.assertIn("        id: verify\n", BUILD["sign"].step("Verify signature").text)
        self.assertIn("          APK_SHA256: ${{ needs.sign.outputs.apk_sha256 }}\n", self.job.step("Release").text)


class BuildSourceTest(StepTest):
    job = BUILD["altsource"]
    URL = f"https://github.com/{REPOSITORY}/releases/download/fork-8.0.19-14/JHenTai-fork-8.0.19-14-unsigned.ipa"

    def setUp(self):
        super().setUp()
        self.env.update(VERSION="8.0.19", TAG="fork-8.0.19-14", EXPECTED_APP_ID="example.fork", FEED_BRANCH="fork-altsource")
        (self.temp / "source").mkdir()

    def source(self, build="100014", **changes):
        version = {"version": "8.0.19", "buildVersion": build, "downloadURL": self.URL, **changes}
        return {"name": "x", "apps": [{"bundleIdentifier": "example.fork", "versions": [version]}]}

    def write(self, source):
        (self.temp / "source/AltSource.json").write_text(source if isinstance(source, str) else json.dumps(source))

    def test_right_source(self):
        self.write(self.source())
        self.succeeds(self.job, "Check source")

    def test_wrong_source(self):
        good = self.source()
        app = good["apps"][0]
        for message, source in (
            ("not a JSON object", "[]"),
            ("not a JSON object", json.dumps(good) * 2),
            ("not a JSON object", ""),
            ("not a JSON object", "no JSON"),
            ("exactly one app", {**good, "apps": []}),
            ("exactly one app", {**good, "apps": [app, app]}),
            ("exactly one app", {**good, "apps": [{**app, "versions": app["versions"] * 2}]}),
            ("exactly one app", {**good, "apps": {"0": app}}),
            ("bundle identifier", {**good, "apps": [{**app, "bundleIdentifier": "example.other"}]}),
            ("the download is not", self.source(downloadURL=self.URL.replace("somebody", "other"))),
            ("the download is not", self.source(downloadURL=None)),
            ("build number", self.source("100013")),
            ("build number", self.source(100014)),
        ):
            with self.subTest(message=message, source=source):
                self.write(source)
                self.fails(message, self.job, "Check source")

    def test_publish(self):
        origin = self.root / "origin.git"
        self.git("init", "--quiet", "--bare", origin)
        self.git("init", "--quiet")
        self.commit("app.txt", "one")
        self.git("remote", "add", "origin", origin)

        def published():
            return (int(self.git("rev-list", "--count", "fork-altsource", cwd=origin)),
                    json.loads(self.git("show", "fork-altsource:AltSource.json", cwd=origin))["apps"][0]["versions"][0]["buildVersion"])

        # The first one, the same again, a newer one, and an old run that is run again
        for build, expected in (("100014", (1, "100014")), ("100014", (1, "100014")), ("100015", (2, "100015")),
                                ("100014", (2, "100015"))):
            self.write(self.source(build))
            self.succeeds(self.job, "Publish source")
            self.assertEqual(published(), expected)
        self.assertEqual(self.git("ls-tree", "-r", "--name-only", "fork-altsource", cwd=origin), "AltSource.json")


# --- Both files

class GraphTest(unittest.TestCase):
    """What runs in which case, see the comments at the conditions."""

    def sync(self, state, failing=(), watched="0", event="schedule", ref="fork"):
        # A schedule has no name of the default branch in every event
        context = {"github.event_name": event, "github.ref_name": ref,
                   "github.event.repository.default_branch": "" if event == "schedule" else "fork"}
        return run_graph(SYNC, context, failing, {"merge.state": state, "merge.watched_changes": watched})

    def test_sync(self):
        done, no, bad = "success", "skipped", "failure"
        for name, arguments, expected in (
            ("nothing new", {"state": "up-to-date"}, (done, no, no, done, no)),
            ("a new release", {"state": "merged"}, (done, done, done, done, no)),
            ("a case for a person", {"state": "conflict", "failing": ["merge"]}, (bad, no, no, no, no)),
            ("no state", {"state": "", "failing": ["merge"]}, (bad, no, no, no, no)),
            ("the tests fail", {"state": "merged", "failing": ["test"], "watched": "1"}, (done, bad, no, no, no)),
            ("the push fails", {"state": "merged", "failing": ["push"], "watched": "1"}, (done, done, bad, no, no)),
            ("upstream's build changed", {"state": "merged", "failing": ["notice"], "watched": "12"}, (done, done, done, done, bad)),
            ("another branch", {"state": "merged", "event": "workflow_dispatch", "ref": "other"}, (done, done, done, no, no)),
            ("by hand", {"state": "up-to-date", "event": "workflow_dispatch"}, (done, no, no, done, no)),
        ):
            with self.subTest(name=name):
                self.assertEqual(self.sync(**arguments), dict(zip(("merge", "test", "push", "release", "notice"), expected)))

    def build(self, android=True, ios=True, release=True, failing=(), ref="refs/heads/fork"):
        context = {"inputs.android": android, "inputs.ios": ios, "inputs.release": release, "github.ref": ref,
                   "github.event.repository.default_branch": "fork"}
        return [name for name, result in run_graph(BUILD, context, failing).items() if result == "success"]

    def test_build(self):
        source = ["altsource_build", "altsource"]
        for name, arguments, expected in (
            ("everything", {}, ["test", "android", "sign", "ios", "release", *source]),
            ("android only", {"ios": False}, ["test", "android", "sign", "release"]),
            ("ios only", {"android": False}, ["test", "ios", "release", *source]),
            ("nothing", {"android": False, "ios": False}, ["test"]),
            ("no release", {"release": False}, ["test", "android", "sign", "ios"]),
            ("another branch", {"ref": "refs/heads/other"}, ["test", "android", "sign", "ios", "release"]),
            ("the tests fail", {"failing": ["test"]}, []),
            ("android fails", {"failing": ["android"]}, ["test", "ios"]),
            ("sign fails", {"failing": ["sign"]}, ["test", "android", "ios"]),
            ("ios fails", {"failing": ["ios"]}, ["test", "android", "sign"]),
            ("the release fails", {"failing": ["release"]}, ["test", "android", "sign", "ios"]),
            ("the source fails", {"failing": ["altsource_build"]}, ["test", "android", "sign", "ios", "release"]),
        ):
            with self.subTest(name=name):
                self.assertEqual(self.build(**arguments), expected)


class RulesTest(unittest.TestCase):
    ALL = [(file, job) for file, jobs in (("fork_sync.yml", SYNC), ("fork_android.yml", BUILD)) for job in jobs.values()]

    def test_jobs_with_rights_run_nothing_of_the_checkout(self):
        def has_rights(job):
            return "write" in re.sub(r"#.*", "", job.head) or "secrets." in "".join(step.text for step in job.steps)

        self.assertEqual([(file, job.name) for file, job in self.ALL if has_rights(job)], [
            ("fork_sync.yml", "push"), ("fork_sync.yml", "release"),
            ("fork_android.yml", "sign"), ("fork_android.yml", "release"), ("fork_android.yml", "altsource")])
        for file, job in self.ALL:
            if not has_rights(job):
                continue
            for step in job.steps:
                with self.subTest(file=file, job=job.name, step=step.name):
                    if step.uses:
                        self.assertRegex(step.uses, r"^actions/(checkout|upload-artifact|download-artifact)@v\d+$")
                    else:
                        self.assertNotRegex(step.run, r"(?m)scripts/|\bflutter\b|\bpython|\s\./|(^|[;&|(])\s*(source|\.|sh|bash|eval)\s")

    def test_secrets(self):
        for file, job in self.ALL:
            for step in job.steps:
                if "secrets." in step.text or "secrets." in job.head:
                    self.assertEqual((file, job.name, step.name), ("fork_android.yml", "sign", "Sign"))

    def test_no_values_from_outside_in_the_text_of_a_script(self):
        for file, job in self.ALL:
            for step in job.steps:
                self.assertNotIn("${{", step.run or "", (file, job.name, step.name))

    def test_time_limits(self):
        """Every action, and every command that is known to download or to wait."""
        for file, job in self.ALL:
            for step in job.steps:
                if step.uses or re.search(r"retry\.sh|fetch_|\bgh |git push|flutter (test|build)|sync_upstream|test_all|curl ", step.run):
                    with self.subTest(file=file, job=job.name, step=step.name):
                        self.assertTrue(0 < step.limit < job.limit, f"{step.limit} of {job.limit}")
        for job in SYNC.values():
            self.assertLess(sum(step.limit for step in job.steps), job.limit, job.name)

    def test_the_build_ends_before_nobody_waits_for_it_any_more(self):
        self.assertIn("$((140 * 60))", SYNC["release"].step("Wait for build").run)
        together = max(BUILD["android"].limit + BUILD["sign"].limit, BUILD["ios"].limit)
        self.assertLess(sum(BUILD[job].limit for job in ("test", "release", "altsource_build", "altsource")) + together, 140)

    def test_no_cache_that_upstream_could_leave_something_in(self):
        for job in SYNC.values():
            for step in job.steps:
                self.assertNotRegex(step.text, r"cache: (?!false)|actions/cache")


if __name__ == "__main__":
    unittest.main()
