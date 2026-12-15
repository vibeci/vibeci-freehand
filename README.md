# vibeci-freehand

Keeps forks up to date with their upstreams on a loop, with no human review
after setup. The whole maintenance job is one sentence given to an agent:

```
freehand -p 'update this to latest and push to prod'
```

The rest of this repository gives that sentence a fixed meaning, runs the
agent in a container with no credentials, and checks what it produced
before anything reaches prod.

It replaces VibeCI v1, which is archived. v1 built the pipeline in code: an
LLM review stage, a sandboxed merge agent, a verifier and a state ref. Here
one agent session does the job, and only the parts that must not depend on
the agent stay in code: fast-forward-only promotion, the checks gate, and the
audit.

## How it works

```
 build host (podman, systemd)
 ┌───────────────────────────────────────────────────────────────────┐
 │ vibeci.service  (host; holds the GitHub App key)                  │
 │   ├─ mint 1h GitHub token ─► fetch prod ─► staging/<fork>.git     │
 │   ├─ fetch upstream into a persistent mirror (read-only to agent) │
 │   ├─ podman run vibeci-agent        /work, /staging.git           │
 │   │     freehand -p "update this to latest and push to prod"      │
 │   │     pre-push hook: fast-forward only, runs CHECK              │
 │   ├─ podman run vibeci-agent bash -c CHECK   (clean re-check)     │
 │   └─ promote: fast-forward push, or a PR the runner merges        │
 └───────────────────────────────────────────────────────────────────┘
```

| File | Role |
| --- | --- |
| `AGENTS.md` | Standing orders sent with every task. Defines *latest*, *prod* and *checks*, the review for malicious upstream commits, how to resume, and the final `VIBECI:` status line. |
| `vibeci` | Host runner: `build`, `once`, `loop`. |
| `agent/Containerfile` | Agent image: Freehand, git, build-essential, Node 24, cmake, shellcheck. |
| `agent/pre-push` | Hook baked into the image: fast-forward only, runs `CHECK` on a shallow single-commit clone. |
| `bin/github-app-token` | Mints a one-hour GitHub App installation token (contents, pull requests, workflows; checks read). |
| `deploy/` | systemd unit, `install.sh`, `vibeci.env.example`. |
| `examples/*.env` | Fork configs. |
| `test.sh` | Self-test with local repos, a stand-in container and a mock GitHub API. |

## One pass

1. Read prod from GitHub, reset the staging repo to it, and make a fresh
   checkout. If a previous pass left unfinished work, it is offered as
   `origin/vibeci/wip`.
2. Skip the agent when there is nothing to do: prod already contains
   `UPSTREAM_REF`, or `SKIP_IF` passes. An idle fork costs no model calls,
   except for a goal audit every `GOAL_INTERVAL` days, which runs a full pass
   even when upstream is unchanged so drift from `GOAL` is caught.
   `vibeci once --force` runs one now.
3. Fetch upstream incrementally into a persistent mirror. The checkout
   borrows the mirror's objects, and the agent's `upstream` remote points at
   it.
4. Pipe the task and `AGENTS.md` to `freehand -p -` in a fresh agent
   container. The agent sees only `/work` and `/staging.git`; it has network
   access but no GitHub credentials.
5. Audit staging without trusting the agent's report. Nothing is promoted if:
   - the staged commit does not descend from prod;
   - `CHECK` fails on it in a clean container and a shallow clone, which
     catches `--no-verify`;
   - the agent said `PUSHED` but staged nothing;
   - for merge forks, upstream is still missing and the agent did not report
     `BLOCKED`.
6. Promote:
   - `PROMOTE=push` (the default): a plain fast-forward push to prod.
   - `PROMOTE=pr`, for branches whose rules require a pull request: force-push
     `vibeci/update` and open a PR. Later passes check its CI:
     - pending: wait;
     - green: merge it;
     - failed: resume the agent from the PR branch, with the failing checks
       named in `$VIBECI_NOTES`.

A failed pass never touches prod, and its work is kept for the next one.
Each fork has a lock, and a lock left behind by a dead run is cleared.

## Setup

On a Linux host with podman and systemd (tested on Fedora, inside an
unprivileged LXC):

1. Create a GitHub App with *Contents*, *Pull requests* and *Workflows*
   write and *Checks* read. Install it on the forks.
2. Fill in `/etc/vibeci/`:

   | Path | Content |
   | --- | --- |
   | `vibeci.env` | From `deploy/vibeci.env.example`: model endpoint, GitHub App ids, interval. |
   | `github-app.pem` | The App's private key (0600). |
   | `llm.key` | API key for the model endpoint (0600), unless a gateway adds it (see below). |
   | `forks/*.env` | One file per fork. |

3. Copy the repository to the host and run `deploy/install.sh`. It installs
   to `/opt/vibeci`, creates the `vibeci` podman network, builds the agent
   image and enables `vibeci.service`.

The loop re-execs itself every cycle, so code updates only need a copy to
`/opt/vibeci`. Run `/opt/vibeci/vibeci build` after changing the image.
Freehand is installed from PyPI (`FREEHAND_SPEC`, default `freehand-ai`).
If `build/freehand` holds a Freehand source tree, that is used instead.

Logs:
- `journalctl -u vibeci -f`
- `/var/lib/vibeci/vibeci.log`: one line per fork per pass
- `/var/lib/vibeci/logs/`: each run's agent summary, activity and check output

### Model access

Any provider Freehand supports works, through `VIBECI_PROVIDER`,
`VIBECI_API_BASE` and `VIBECI_MODEL`. With `VIBECI_API_KEY_FILE`, the key is
passed into the agent container as an environment variable, so the agent can
read it. To keep it out of the agent, run a gateway container on the `vibeci`
network that adds the key itself. Point `VIBECI_API_BASE` at the gateway,
leave the key file unset, and use a systemd drop-in to make
`vibeci.service` require the gateway's unit. `VIBECI_WATCH_TOKENS` lists
JWT token files to warn about 14 days before they expire.

## Fork config

```sh
FORK_URL=https://github.com/you/project.git      # required: prod
UPSTREAM_URL=https://github.com/orig/project.git # required
BRANCH=main                     # prod branch (default main)
UPSTREAM_REF=upstream/main      # what "latest" is (default upstream/$BRANCH)
PROMOTE=push                    # or pr, for branches that require a PR
SKIP_IF='...'                   # optional; exits 0 when there is nothing to do (runs in the agent image)
CHECK='make test'               # the gate; strongly recommended
NOTES='...'                     # optional fork-specific instructions ($VIBECI_NOTES)
GOAL='...'                      # optional fork purpose, checked on every pass ($VIBECI_GOAL)
GOAL_INTERVAL=7                 # with GOAL: run a full audit pass at least every N days
MODEL=...                       # optional per-fork model
TIMEOUT=7200                    # seconds per container run
```

Patch-series forks, which pin upstream releases and keep a `patches/`
directory, use `SKIP_IF` to run their own upstream checker and `NOTES` to
say what "latest" means. See `examples/maintainedmost.env`.

## Safety model

No human reviews the work, so the guarantees come from mechanisms, not the
prompt:

- **Fast-forward only.** The hook and staging refuse history rewrites, and
  promotion is a plain push or a merge. Every past prod state stays reachable.
- **Checks gate prod.** `CHECK` runs before the agent's push and again on the
  host before promotion. With `PROMOTE=pr`, the fork's own CI must also pass.
  The fork is only as safe as its checks are strong.
- **Review of upstream commits.** `AGENTS.md` has the agent screen incoming
  commits for obvious malice and stop before suspicious ones (`BLOCKED`).
  This is a best-effort LLM review, not a guarantee.
- **No credentials in the agent.** The agent is root only inside a throwaway
  container. The host keeps the GitHub App key, and a gateway can keep the
  model key.

## Testing

```sh
./test.sh
```

It covers:
- skipping the agent when there is nothing to do;
- a merge and promotion;
- the hook blocking failing checks;
- the host re-check refusing a `--no-verify` push;
- a force-push failing to rewrite prod;
- concurrent and stale locks;
- keeping unfinished work and resuming it;
- PR mode: propose, wait, resume after a CI failure, and merge.

## License

MIT
