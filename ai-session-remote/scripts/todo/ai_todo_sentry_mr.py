"""Publish a tested Sentry fix from the host runner to one configured GitLab project."""

import base64
import json
import os
import re
import shlex
import stat
import subprocess
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import NamedTuple

BASE = "main"
CONFIG_FILE = "sentry-gitlab-publish.json"
SSH_KEY = "id_ed25519"
DESCRIPTION_START = "<!-- Sentry fix summary -->"
DESCRIPTION_END = "<!-- End Sentry fix summary -->"
SHA = re.compile(r"[0-9a-f]{40}")


class PublishError(Exception):
    pass


class PublishingConfig(NamedTuple):
    project: str
    token: str
    transport: str


def load_config(path):
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)) as file:
            info = os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                return None
            settings = json.loads(file.read(4096))
            project, token = settings["project"], settings["token"]
            transport = settings.get("transport", "https")
            if (not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_][A-Za-z0-9_.-]*)+", project)
                    or not re.fullmatch(r"[A-Za-z0-9_.-]{16,512}", token)
                    or transport not in ("https", "ssh")):
                return None
            return PublishingConfig(project, token, transport)
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None


def git(folder, *args, env=None, timeout=15):
    try:
        return subprocess.run(
            ["git", "-C", folder, *args], env=env, text=True, capture_output=True,
            stdin=subprocess.DEVNULL, timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise PublishError("Git was unavailable or timed out") from None


def matches_project(folder, project):
    origins = {"https://gitlab.com/" + project, "git@gitlab.com:" + project, "ssh://git@gitlab.com/" + project}
    result = git(folder, "remote", "get-url", "origin")
    return result.returncode == 0 and result.stdout.strip().removesuffix(".git") in origins


class NoRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class GitLab:
    def __init__(self, project, credential):
        self.api = "https://gitlab.com/api/v4/projects/" + urllib.parse.quote(project, safe="")
        self.credential = credential
        self.opener = urllib.request.build_opener(NoRedirects())

    def request(self, method, suffix="", *, query=None, body=None):
        url = self.api + suffix
        if query:
            url += "?" + urllib.parse.urlencode(query)
        req = urllib.request.Request(
            url, method=method, data=json.dumps(body).encode() if body is not None else None,
            headers={"PRIVATE-TOKEN": self.credential, "Content-Type": "application/json"},
        )
        try:
            with self.opener.open(req, timeout=15) as result:
                return json.load(result)
        except urllib.error.HTTPError as error:
            raise PublishError(f"GitLab returned HTTP {error.code} while checking or publishing the merge request") from None
        except (OSError, ValueError):
            raise PublishError("GitLab could not be reached or returned an invalid response") from None


def ssh_command(key):
    try:
        info = key.lstat()
    except OSError:
        raise PublishError("The host needs the dedicated GitLab SSH key") from None
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PublishError("The dedicated GitLab SSH key must be a private file owned by the runner")
    return shlex.join([
        "/usr/bin/ssh", "-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
        "-o", "IdentityAgent=none", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
        "-i", str(key),
    ])


def push(top, sha, branch, config, env, scratch):
    # An empty repository borrows only the objects. No worktree Git config, hooks, remote
    # rewrites or credential helpers are involved in the authenticated push.
    objects = git(top, "rev-parse", "--path-format=absolute", "--git-path", "objects", env=env)
    if objects.returncode != 0:
        raise PublishError("Could not locate the Git objects")
    os.makedirs(scratch, mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch) as directory:
        if git(directory, "init", "--bare", "--template=", env=env).returncode:
            raise PublishError("Could not initialize a temporary Git repository")
        push_env = dict(env, GIT_ALTERNATE_OBJECT_DIRECTORIES=objects.stdout.strip())
        if config.transport == "ssh":
            push_env["GIT_SSH_COMMAND"] = ssh_command(Path(scratch) / SSH_KEY)
            remote = "git@gitlab.com:" + config.project + ".git"
        else:
            basic = base64.b64encode(("oauth2:" + config.token).encode()).decode()
            with open(os.path.join(directory, "config"), "a") as git_config:
                git_config.write("\n[http]\n\textraHeader = Authorization: Basic " + basic + "\n")
            remote = "https://gitlab.com/" + config.project + ".git"
        result = git(directory, "-c", "http.followRedirects=false", "push", "--no-verify",
                     remote, f"{sha}:refs/heads/{branch}", env=push_env, timeout=45)
        if result.returncode:
            raise PublishError("GitLab rejected the branch push or it timed out. Check Git transport and branch permissions")


def publish(entry, request, config, scratch):
    project_path = config.project
    web = "https://gitlab.com/" + project_path
    branch, sha, base = request["branch"], request["sha"], entry.get("base", "")
    top = entry.get("top", "")
    if (not re.fullmatch(r"scheduled/[a-z0-9-]+", branch) or branch != entry.get("branch")
            or not SHA.fullmatch(sha) or not SHA.fullmatch(base) or sha == base):
        raise PublishError("The submitted commit does not match the scheduled fix branch")
    if not top or not matches_project(top, project_path):
        raise PublishError("The scheduled worktree does not match the configured GitLab project")
    if not request["issues"]:
        raise PublishError("No fixed Sentry issues remain on this run")

    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_NO_REPLACE_OBJECTS="1",
               GIT_TERMINAL_PROMPT="0")
    head = git(top, "rev-parse", "--verify", f"refs/heads/{branch}^{{commit}}", env=env)
    if head.returncode or head.stdout.strip() != sha:
        raise PublishError("The fix branch has moved. Test and submit its current full commit SHA")
    if git(top, "merge-base", "--is-ancestor", base, sha, env=env).returncode:
        raise PublishError("The commit does not descend from this run's recorded base")
    if git(top, "diff", "--quiet", "--no-ext-diff", "--no-textconv", base, sha, "--",
           ".gitlab-ci.yml", ".gitlab/ci", env=env).returncode:
        raise PublishError("This fix changes GitLab configuration and needs manual publication")

    api = GitLab(project_path, config.token)
    project = api.request("GET")
    if project.get("path_with_namespace") != project_path or project.get("default_branch") != BASE:
        raise PublishError("The GitLab project or default branch does not match the configured target")
    rows = api.request("GET", "/merge_requests", query={"source_branch": branch, "scope": "all"})
    matches = [
        row for row in rows
        if row.get("source_project_id") == project["id"] and row.get("source_branch") == branch
    ]
    existing = matches[0] if len(matches) == 1 else None
    if matches and (not existing or existing.get("target_project_id") != project["id"]
                    or existing.get("target_branch") != BASE or existing.get("state") != "opened"
                    or not existing.get("draft")):
        raise PublishError("This branch already has a merge request that the runner cannot update")
    push(top, sha, branch, config, env, scratch)

    issues = []
    for key, url in request["issues"]:
        if re.fullmatch(r"sentry:[0-9]+", key):
            if re.fullmatch(r"https://(?:[A-Za-z0-9-]+\.)*sentry\.io/(?:[A-Za-z0-9_/-]+/)?issues/[0-9]+/?", url):
                issues.append(f"- [{key}]({url})")
            else:
                issues.append(f"- {key}")
    tests = " ".join(request["tests"].split())
    description = f"{DESCRIPTION_START}\nFixes reported by the Sentry watcher.\n\n" + "\n".join(issues)
    description += f"\n\nTested commit `{sha}`\n\n    {tests}\n\n{DESCRIPTION_END}"
    if existing:
        previous = existing.get("description") or ""
        before, start, tail = previous.partition(DESCRIPTION_START + "\n")
        _, end, after = tail.partition("\n" + DESCRIPTION_END)
        if start and end:
            description = before + description + after
        elif previous:
            description = previous.rstrip() + "\n\n" + description
        result = existing if description == previous else api.request(
            "PUT", f"/merge_requests/{int(existing['iid'])}", body={"description": description},
        )
    else:
        result = api.request("POST", "/merge_requests", body={
            "title": f"Draft: Fix Sentry issues ({branch.rsplit('-', 1)[-1]})",
            "source_branch": branch, "target_branch": BASE,
            "description": description, "remove_source_branch": True,
        })
    url = result.get("web_url", "")
    if not re.fullmatch(re.escape(web) + r"/-/merge_requests/[0-9]+", url):
        raise PublishError("GitLab did not return a merge request URL for the configured project")
    return url
