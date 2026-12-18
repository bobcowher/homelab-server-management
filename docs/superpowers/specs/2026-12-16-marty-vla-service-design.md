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

## My calls (Robert to check)

- **User**: `vla`, UID 2005 (next free in `user_uids`), nologin, group `ml`
  to read the tree. No `input`, no docker.

- **Tree**: `/opt/marty-vla`, owned `robertcowher:ml` 2775 — owned by
  robertcowher, not the service user, so the deploy (git pull, pip install)
  needs no sudo; setgid keeps everything in `ml`; the unit's
  `ProtectSystem=strict` is what keeps the server out of its own code, and
  verify asserts that. Station's reasoning, verbatim.
  - `src/` — marty-v1, bootstrap branch `audio` (what runs today), cloned
    once, `update: false`.
  - `policy/` — marty-v1-vla, read-only to the server, used through
    `--vla-repo` (a `sys.path` insert in `__main__.py`).
  - `env/` — a venv on the shared conda `py312`, built with the policy
    repo's `requirements.txt`, then `-e src` (bobgpt's pattern, and how the
    live env was built by hand on the 14th).
  - `checkpoints/` — owned `vla:ml` 2775. The server writes here — `fetch.py`
    pulls finished runs from Beekeeper's local API every minute — and lists
    it for the RUN tab; robertcowher reads via `ml` for by-hand probes.

- **State**: `--state-file /var/lib/marty-vla/server.json` with
  `StateDirectory=marty-vla`. Out of home, out of the code tree, survives
  redeploys, and the unit gets it read-write automatically under
  `ProtectSystem=strict`.

- **Unit**: `User=vla`, `Group=ml`, `WorkingDirectory=/opt/marty-vla/src`,
  the command line it runs today, with the new paths:
  `-m vla_server --vla-repo /opt/marty-vla/policy
  --checkpoint-dir /opt/marty-vla/checkpoints --gpu 3060 --port 5570`.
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
  and env; copy three things only if their targets are absent — the
  checkpoints, the pick file, and the warm backbone snapshot from
  robertcowher's HuggingFace cache. A fresh-host bootstrap then has nothing
  to copy and never depends on a home directory: it downloads the backbone
  on first start instead, reproducibly, at the pinned revision. The pick
  file is not copied verbatim — its `checkpoint` value is an absolute home
  path that `ProtectHome` makes unreadable, and the server treats that as
  no pick at all — so the migration rewrites the value into the new
  checkpoints dir, keeping `execute_steps`, and the cutover comes up with
  model 16 already loaded rather than asking for a RUN-tab re-pick. Then the
  cutover, arm idle: stop the hand-run server, `systemctl enable --now
  marty-vla`. The copies happen while the old server still runs, so the
  switch itself stays short, and the station stays up throughout.
  `~/marty-vla` retires by hand after the RUN tab test passes — a probe
  process was using that env as of 2026-12-16, so the plan sequences the
  removal; the role never touches home.

- **On a fresh host**: the server starts and waits with no model — verified
  against `vla_server`'s code, not assumed — listing checkpoints and
  answering the RUN tab, which loads whatever it picks. No `--checkpoint`
  in the unit: the pick is the RUN tab's state, not the unit's. The one
  fresh-host cost is the backbone download at first start.

## Verify

- The unit is enabled, active, `User=vla`, and its `ReadWritePaths` is what
  the template says — the shape of the station's check.
- :5570 is listening, locally.
- The checkpoints dir is `vla:ml`; the state file exists, and its
  checkpoint path points inside the tree — the assertion that would have
  caught a verbatim pick-file copy.
- The unit's HuggingFace cache holds the backbone.
- The idle check's dry run still evaluates every signal, and its gpu line
  reports the exclusions.
- A second apply ends `changed=0`.

## Left to the builder

- Task list and ordering in `roles/vla` (model on `roles/station`, with
  `roles/bobgpt` for the venv and GPU unit details), and the role's line in
  `hosts/lab/main.yml` — after `station`, before `power`.
- Names in `hosts/lab/vars.yml` (`vla_user`, `vla_root`, `vla_branch`,
  `vla_port`, `vla_gpu`, ...), the `vla` entry in `lab_users`, UID 2005 in
  `user_uids`.
- The guarded migration tasks (copy-if-absent) and the cutover's exact
  sequence in the plan.
- `verify.yml` wording, the README's "what is deployed" line, and the
  RUNBOOK section: status, logs, the by-hand redeploy — which pulls BOTH
  trees (`src/` and `policy/`), installs the policy's requirements and the
  editable package, then restarts, the same shape the by-hand build used; a
  `src/`-only pull would silently keep the old policy serving — and the
  note that `~/marty-vla` is retired.
