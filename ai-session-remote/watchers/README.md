# Watchers

Each folder is one watcher plugin:

- `watcher`: the executable. `watcher check` prints `{"problems": [{"key", "title", "details", "url", "folder"}], "partial": false}`; `watcher resolve <key>` resolves one problem at the source (optional).
- `watcher.json`: its manifest: `name`, `title`, `description`, `settings` (`key`, `label`, `secret`), `resolve`, `resolve_label`.

`scripts/todo/install.sh` installs them to `~/.ai-remote/watchers/<name>` and `<name>.json`. Settings go in `~/.ai-remote/watchers/env` on that computer (mode 600); the installer never writes it. The runner reports installed watchers to the hub (which settings are set, never their values), and a Watch job in the app picks one.

## Draft merge requests for Sentry fixes

On the computer running the Sentry watcher, create `~/.ai-remote/sentry-gitlab-publish.json` with mode `600`. Set `project` to the GitLab.com project path and `token` to its project access token. Use the Developer role and the `api` and `write_repository` scopes. The host runner reads the config outside the guarded conversation. A dedicated bot account with Developer access limited to that project can supply a token if the subscription lacks project access tokens.

For an SSH-only project, set `"transport": "ssh"`. Register a dedicated SSH key with the bot account and keep the private key at `~/.ai-remote/sentry-mr/id_ed25519` with mode `600`. The runner verifies GitLab's SSH host key against the host's known hosts. It uses the token for GitLab API requests.

Sentry fix conversations for the configured project start at the root of their isolated checkout so they can fix issues across components. The runner omits host-local files listed in `.worktreeinclude` and `.worktreelink` from these checkouts.

After reporting the fixed issues and testing the committed change, a conversation can run `ai-todo-watch merge-request <full HEAD SHA> "<test results>"`. The next runner tick publishes the exact commit from the scheduled branch and opens or updates the draft targeting `main`. Run `ai-todo-watch merge-request` to see the URL or publication error, or view the issue in Watchers. Fixes that change GitLab pipeline configuration require manual publication.
