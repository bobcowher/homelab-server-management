# The marty VLA server as a managed service

## Why

`vla_server` from marty-v1 serves the station's RUN tab: it holds the policy
on the RTX 3060, answers the command inbox on :5570, remembers the model the
RUN tab last picked, and copies each finished Beekeeper run's checkpoint into
its folder for picking. Since 2026-12-14 it has run on lab out of
`~/marty-vla`, started and restarted by hand. Nothing brings it back after a
crash or reboot, and the idle check has counted its CUDA context as activity
every night since.

marty-v1's audio branch carries `marty-vla.service` and `deploy_lab.sh`, but
for a layout lab never had (a user unit under `~/pythonprojects`, a conda env
under `~/anaconda3`). That script's header says it is "the reference for what
[the Ansible project] needs": this is that handover, and it follows the
station's split — marty-v1 owns the code and its deploys, this repo owns the
tree, the user, the unit, the power plumbing, and the docs.

## Goals

- `marty-vla.service`: a system unit, enabled at boot, `Restart=always`,
  that comes back with the model the RUN tab last picked.
- The station's pattern: own tree at `/opt/marty-vla`, own service user, own
  unit. Ansible bootstraps once and never updates the checkout, so a deploy
  from marty-v1 is never undone by an apply.
- The overnight shutdown keeps working: the idle check stops counting this
  service's CUDA context, by identity, the same arrangement bobgpt has.
- The RUN tab, the checkpoint feed, and the model pick survive the move
  unchanged.

## Non-goals and anti-goals

- No marty-v1 code changes. The move rides flags the server already has:
  `--vla-repo`, `--checkpoint-dir`, `--state-file`.
- No deploy script in this repo. A `deploy_vla.sh` belongs to marty-v1, next
  to `deploy_station.sh`; until it exists the runbook documents the three
  by-hand steps.
- No firewall change: :5570 stays off the LAN. Its only client is the station
  on the same box, and the server log shows check-ins arriving from
  127.0.0.1.
- Anti-goal: a box that can never sleep. The power exclusion exists so this
  service does not become a permanent CUDA veto.
- Anti-goal: coupling the station to the server. One shared marty-v1 checkout
  was considered and rejected: station redeploys would change code under the
  live server without restarting it, and the station env has no torch, so a
  second environment would be needed in that tree anyway.
- Not moving the checkpoints to /data: the masters of every run live in
  Beekeeper's project space, which the nightly backup already covers; the
  serving copies are re-fetchable.

## Approaches

1. **Wrap what exists** — a unit around `~/marty-vla`, running as
   robertcowher. Zero migration, but a service living in a login user's
   home, no isolation, and the pick and checkpoints stay behind a `750`.
2. **The station's pattern, sibling tree** — `/opt/marty-vla`, own service
   user, everything the server touches leaves home. A real migration: tree,
   600 MB of checkpoints, ~2 GB of model backbone, and the pick file all
   move, one cutover restart.
3. **Share the station's tree** — one marty-v1 checkout
   (`/opt/marty-station/src`, already on `audio`) serving both. One clone
   fewer, but see the anti-goal above.

Robert chose 2 (2026-12-16). The flags `--state-file` and `--checkpoint-dir`
are what make it clean: the RUN tab asks the server for its models — verified
in the station's code, `vla('checkpoints')` in `hud.js` relayed by `app.py` —
so nothing but the server itself ever reads those paths.

## Decided

- Location and shape: `/opt/marty-vla`, sibling to the station, own user and
  unit (Robert, 2026-12-16).
- Scope: this repo only. Deleting the stale `marty-vla.service` and
  `deploy_lab.sh` from the audio branch is marty-v1's housekeeping, whenever
  its owner gets to it; nothing here depends on it.
- The box keeps its overnight shutdown.
- `audio` is not a long-lived branch (Robert, 2026-12-17), so the bootstrap
  does not name it; see the tree below.

## My calls (Robert to check)

- **User**: `vla`, UID 2005 (next free in `user_uids`), nologin, group `ml`
  to read the tree. No `input`, no docker.

- **Tree**: `/opt/marty-vla`, owned `robertcowher:ml` 2775 — owned by
  robertcowher, not the service user, so the deploy (git pull, pip install)
  needs no sudo; setgid keeps everything in `ml`; the unit's
  `ProtectSystem=strict` is what keeps the server out of its own code, and
  verify asserts that. Station's reasoning, verbatim.
  - `src/` — marty-v1, cloned only if missing and then left alone: branch,
    commits and uncommitted work (Robert, 2026-12-17: an apply must be safe
    under other agents' work). The branch setting therefore matters once. It
    defaults to `v2`, like the station's, because `v2` outlives `audio`. But
    as of 2026-12-17 the hand-run server runs `audio`, 14 commits ahead of
    `v2`, including `fetch.py`, STEPS PER PLAN and HOME ending a run. So the
    cutover's first apply passes `-e vla_branch=audio`. After `audio` merges,
    whoever next deploys marty-v1 switches the checkout to `v2`. Until then, a
    rebuilt lab needs the same flag.
  - `policy/` — marty-v1-vla, read-only to the server, used through
    `--vla-repo` (a `sys.path` insert in `__main__.py`).
  - `env/` — a venv on the shared conda `py312`, built with the policy
    repo's `requirements.txt`, then `-e src` (how the live env was built by
    hand on the 14th). Installed once, recorded by a marker file, and not
    retried when an import fails: unfinished work in `src/` can cause that.
  - `checkpoints/` — owned `vla:ml` 2775. The server writes here — `fetch.py`
    pulls finished runs from Beekeeper's local API every minute — and lists
    it for the RUN tab; robertcowher reads via `ml` for by-hand probes.

- **State**: `--state-file /var/lib/marty-vla/server.json` with
  `StateDirectory=marty-vla`. Out of home, out of the code tree, survives
  redeploys, and the unit gets it read-write automatically under
  `ProtectSystem=strict`.

- **Unit**: `User=vla`, `Group=ml`, `WorkingDirectory=/opt/marty-vla/src`,
  the command line it runs today, with the new paths and the state file:
  `-m vla_server --vla-repo /opt/marty-vla/policy
  --checkpoint-dir /opt/marty-vla/checkpoints
  --state-file /var/lib/marty-vla/server.json --gpu 3060 --port 5570`.
  `--state-file` is not optional: its default is under `~/.config`, which
  `ProtectHome` blocks, and a failed state write leaves the server reporting
  "loading" until it is restarted.
  Every path flag is absolute, so no `~` default ever expands against the
  vla user's (invisible) home. One non-flag default still points there:
  every start rebuilds the policy's frozen backbone from the hub — pinned
  in the policy repo's config — through the HuggingFace cache, whose
  default home is the hidden one, so the unit sets
  `Environment=HF_HOME=/var/lib/marty-vla/huggingface`, inside the writable
  StateDirectory; restarts then fall back to that warm cache offline, as
  they do today. `PYTHONUNBUFFERED=1`,
  `After=`/`Wants=network-online.target`, `Restart=always`, `RestartSec=10`
  — station's reasoning: the person at the RUN tab is driving a robot, not
  watching systemctl; the audio branch's own draft unit chose 10 too.
  `ProtectSystem=strict`, `ReadWritePaths=/opt/marty-vla/checkpoints`,
  `ProtectHome=true` — this is what the migration buys — `PrivateTmp=true`,
  `NoNewPrivileges=true`, NOT `PrivateDevices` (bobgpt's note: that hides
  `/dev/nvidia*`), `WantedBy=multi-user.target`.

- **Home page**: no tile — nothing on :5570 answers HTTP, so a tile would
  sit permanently red. The pageless-services table (`home_services`) gets a
  row instead: that is how the README's "a new service gets an entry"
  invariant is met without a probe-able address.

- **Power**: `power_gpu_exclude_unit` becomes a list,
  `power_gpu_exclude_units: [bobgpt.service, marty-vla.service]`; the idle
  script collects `cgroup.procs` from each named unit's cgroup and excludes
  those pids by identity. Same reasoning as bobgpt's, one unit longer. The
  RUN tab keeps the box up the way it does today: the station page's port is
  already a keep-awake signal.

- **Migration**: one-time, guarded, inside the role: create the user, tree,
  and env, then copy three things from robertcowher's home, each only if its
  source exists and its target does not. A fresh-host bootstrap has nothing
  to copy and never depends on a home directory. The role only reads home.
  - Checkpoints, file by file (the role has already created the directory,
    so its existence proves nothing). Keep mtimes: the RUN tab lists newest
    first by mtime. Copy to a name not ending in `.pth`, then rename:
    `fetch.py` skips any `.pth` that exists, so a truncated one would stay.
  - The backbone: the model's directory in the HuggingFace cache AND the
    shared blob its weights point to. The model directory is only 3.5 MB;
    its `model.safetensors` resolves through two relative symlinks to a
    2.0 GB file in `hub/blobs/cd/`. Keep the layout relative to `hub/` so
    the links still resolve, and take only that blob: all of `hub/blobs` is
    29 GB, mostly an unrelated dataset.
  - The pick file, rewritten rather than copied: its `checkpoint` value is
    an absolute home path that `ProtectHome` makes unreadable, and the
    server treats that as no pick at all. Keep the file name, whichever model
    it is at that moment, point it into the new checkpoints dir, and keep
    `execute_steps`. The server then comes up with the same model loaded.

- **Cutover**: two applies, arm idle for the second. A person stops the old
  server; the role never kills a process it does not own.
  1. The first apply builds the tree and env and copies the checkpoints and
     backbone while the old server still runs. Then, finding :5570 held by
     something other than `marty-vla.service`, it fails with a message that
     says to stop the hand-run server. Without that guard the unit would
     crash-loop on the port.
  2. Stop the hand-run server and apply again. The role copies any checkpoint
     that arrived in between, writes the pick file, and enables and starts the
     unit. The pick is last so that it is the old server's final one.

  The station stays up throughout. A fresh host has nothing on :5570 and goes
  through in one apply. `~/marty-vla` retires by hand after the RUN tab test
  passes — a probe process was using that env as of 2026-12-16, so the plan
  sequences the removal.

- **On a fresh host**: the server starts and waits with no model — verified
  against `vla_server`'s code, not assumed — listing checkpoints and
  answering the RUN tab, which loads whatever it picks. No `--checkpoint`
  in the unit: the pick is the RUN tab's state, not the unit's. The one
  fresh-host cost is the backbone download at first start.

## Verify

- The unit is enabled, active, `User=vla`, and its `ReadWritePaths` is what
  the template says — the shape of the station's check.
- The server answers a `status` request on 127.0.0.1:5570 (`vla_server.cli`),
  retried until its state is no longer `loading`. A listening port is not
  enough: the server opens it before it loads the policy. The retry window
  has to cover a fresh host's 2 GB backbone download.
- If the state file exists and names a checkpoint, that path is inside the
  tree, and `status` reports that model loaded with no error. This catches a
  verbatim pick-file copy. With no state file or no pick, as on a fresh host,
  it is skipped.
- ufw has no rule for :5570. The server binds every interface, so the
  default deny is what keeps it off the LAN.
- The checkpoints dir is `vla:ml`.
- After `status` has left `loading`, the unit's HuggingFace cache holds the
  backbone weights, checked through the symlinks (`stat -L`, about 2 GB); a
  dangling link fails.
- The idle check's dry run still evaluates every signal, and its gpu line
  reports the exclusions.
- `scripts/test_idle_checks.sh` covers two excluded units: both units' pids
  are dropped, and a pid outside them still vetoes. Today it tests only the
  pid filter.
- A second apply ends `changed=0`.

## Left to the builder

- Task list and ordering in `roles/vla` (model on `roles/station`, with
  `roles/bobgpt` for the venv and GPU unit details), and the role's line in
  `hosts/lab/main.yml` — after `station`, before `power`.
- Names in `hosts/lab/vars.yml` (`vla_user`, `vla_root`, `vla_branch`,
  `vla_port`, `vla_gpu`, ...), the `vla` entry in `lab_users`, UID 2005 in
  `user_uids`.
- The task-level form of the guarded copies and of the :5570 guard.
- The rename's leftovers: `docs/RUNBOOK.md` and the comments in
  `hosts/lab/vars.yml` and the idle script still describe a single
  `power_gpu_exclude_unit`.
- `verify.yml` wording, the README's "what is deployed" line, and the
  RUNBOOK section: status, logs, the by-hand redeploy — which pulls BOTH
  trees (`src/` and `policy/`), installs the policy's requirements and the
  editable package, then restarts, the same shape the by-hand build used; a
  `src/`-only pull would silently keep the old policy serving — and the
  note that `~/marty-vla` is retired.
