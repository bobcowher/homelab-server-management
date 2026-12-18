# Lab Server Runbook

How to run, change, and repair `lab` — the two-GPU inference and training box — and how to add new models to it.

**This file is the canonical copy.** A formatted version is published at
<https://claude.ai/code/artifact/54148b8a-a0a5-4ee5-9319-af427f12abae>
for convenience; if the two ever disagree, this one is right.

| | |
|---|---|
| **Host** | `lab.local` — the LAN is DHCP, never pin the IP |
| **OS** | Ubuntu 26.04.1 LTS (`resolute`), kernel 7.0.0-31 |
| **GPUs** | RTX 3060 12GB (device 0) + RTX 3090 24GB (device 1) |
| **Disk** | 1.8T root, LVM, single NVMe; nightly restic backup to a 1TB SATA disk in the same box |
| **Design** | [`docs/superpowers/specs/2026-09-04-lab-server-ansible-design.md`](superpowers/specs/2026-09-04-lab-server-ansible-design.md) |

---

## Contents

1. [Everyday commands](#everyday-commands)
2. [Where to change what](#where-to-change-what)
3. [What runs where](#what-runs-where)
4. [Adding a model](#adding-a-model)
5. [Web search](#web-search)
6. [bobgpt](#bobgpt)
7. [SonarQube](#sonarqube)
8. [marty station](#marty-station)
9. [marty VLA server](#marty-vla-server)
10. [Routine changes](#routine-changes)
11. [Overnight power saving](#overnight-power-saving)
12. [GPU power and heat](#gpu-power-and-heat)
13. [Upgrades and holds](#upgrades-and-holds)
14. [When it breaks](#when-it-breaks)
15. [Sensors and memory faults](#sensors-and-memory-faults)
16. [Handle with care](#handle-with-care)
17. [Known gaps](#known-gaps)

---

## Everyday commands

Run from the repo root. Sudo on `lab` is passwordless for `robertcowher`, so no `--ask-become-pass`.

### Apply the whole configuration

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml
```

Applies every role, then automatically runs the full verification. A healthy run ends `changed=0`. Anything reporting `changed` on a second consecutive run is a bug — a role doing work it already did.

### Check health without changing anything

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/verify.yml
```

This is the "is everything actually up?" test. It reads the machine back and asserts ~70 facts: service states, listening sockets, GPU visibility inside a container, firewall rule *ordering*, file ownership, the beekeeper redirect. It changes nothing.

> **Why two playbooks.** `changed=0` proves Ansible didn't redo work. It does *not* prove the host is correct. The verify playbook never trusts Ansible's own reporting — it queries the machine. That distinction caught four real bugs during the build that a green apply had hidden.

### Work on one role

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml   --tags webstack
ansible-playbook -i inventory/hosts.yml hosts/lab/verify.yml --tags webstack
```

Tags: `base users diagnostics storage nvidia docker firewall conda tools llama_swap webstack beekeeper bobgpt sonarqube mumble station vla power backup`

### Syntax check, no host needed

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml --syntax-check
```

---

## Where to change what

Roles are a shared library at the top level; `hosts/lab/` composes them for this one machine. A second lab server gets its own `hosts/<name>/` and picks the roles it wants — a box with AMD GPUs gets a new `amd_gpu` role *instead of* `nvidia`, rather than a vendor branch inside it.

| Path | Holds | Edit when |
|---|---|---|
| `inventory/hosts.yml` | How to reach the host — `lab.local`, not an IP | Adding a machine |
| `inventory/group_vars/all.yml` | Fleet invariants: UID/GID map, LAN subnet | Almost never |
| `hosts/lab/vars.yml` | Host specifics: driver branch, versions, tool lists, conda envs, timezone | Most changes start here |
| `hosts/lab/main.yml` | Which roles this host runs, in order | Adding/removing a role |
| `hosts/lab/verify.yml` | End-state assertions, tagged per role | Adding something worth checking |
| `roles/<name>/` | Reusable logic, no host specifics | Changing *how* something is done |

> ⚠️ **Never drift the numeric IDs.** `ml=3000`, `robertcowher=1000`, `beekeeper=2001`, `llm=2002`, `files=2003`. Pinned so `/data` ownership survives a rebuild. Restoring `/data` onto a host where they differ silently produces wrong ownership, and nothing tells you until something can't read its own files. They live in exactly one file for that reason.

> ⚠️ **The LAN is DHCP — never pin an IP.** Addresses change on lease renewal. The inventory uses `lab.local`, which avahi keeps pointed at the right machine. A literal IP fails in the worst way: plays fail to connect, and every URL assertion in `verify.yml` would end up testing whatever machine later took that address. `lan_subnet` is the one address-shaped constant — a subnet is stable where a host address is not.

> ⚠️ **`group_vars` must sit beside the inventory.** A repo-root `group_vars/` is **not** loaded — Ansible looks beside the inventory file or beside the playbook, and `hosts/lab/main.yml` is neither. Move it and every UID silently becomes undefined, with no error.

---

## What runs where

Only native services and Caddy are reachable from the LAN, each by its own ufw rule. Everything containerized binds loopback and is reached through Caddy.

| Service | Bind | Reach it at | Managed by |
|---|---|---|---|
| SSH | **LAN** `:22` | `ssh robertcowher@lab.local` | system |
| Caddy | **LAN** `:80` | `http://lab.local/` — the home page | `webstack` |
| Caddy | **LAN** `:8000` | `http://lab.local:8000/` — chat | `webstack` |
| llama-swap | **LAN** `:8080` | `http://lab.local:8080/` | `llama-swap.service` |
| Beekeeper | **LAN** `:5000` | `http://lab.local:5000/` | `beekeeper.service` |
| bobgpt | **LAN** `:8100` | `http://lab.local:8100/` | `bobgpt.service` (not at boot) |
| SonarQube | **LAN** `:9000` | `http://lab.local:9000/` | `sonarqube.service` |
| marty station | **LAN** `:8090` | `http://lab.local:8090/` | `marty-station.service` |
| marty VLA server | `:5570`, all interfaces, **no ufw rule** | `127.0.0.1:5570` — the station's RUN tab only | `marty-vla.service` |
| Mumble | **LAN** `:64738` tcp+udp | `lab.local:64738` | `mumble-server.service` |
| Open WebUI | local `127.0.0.1:3000` | `http://lab.local:8000/` | `webstack` |
| File Browser | local `127.0.0.1:8081` | `http://lab.local/files/` | `webstack` |
| node-exporter | local `127.0.0.1:9100` | local scrape only | `webstack` |
| DCGM exporter | local `127.0.0.1:9400` | local scrape only | `webstack` |

### Why Caddy exists

**ufw cannot filter Docker published ports.** Docker writes into the `nat` PREROUTING and FORWARD chains, evaluated before ufw's INPUT rules — a container published with `-p 3000:3000` is LAN-reachable even under default-deny. So containers bind loopback, Caddy is the one exposed container, and container traffic is filtered in the `DOCKER-USER` chain instead.

Caddy is a security control here, not a convenience. To confirm it works, run this **from another machine** — from lab itself it proves nothing:

```bash
curl -m5 http://lab.local/        # 200 — Caddy answers with the home page
curl -m5 http://lab.local:8000/   # 200 — Caddy answers with chat
curl -m5 http://lab.local:3000/   # must fail to connect
```

Chat moved from `/` to `:8000` on 2026-12-14, when the home page took `/`. It
is a Caddy site, not Open WebUI's own port; 3000 stays loopback-only, which is
what the last line proves. Any other path on `:80` now returns 404 rather than
falling through to Open WebUI.

### Beekeeper is the deliberate exception

It sits directly on `:5000` rather than behind a Caddy subpath. It has no `ProxyFix`, `SCRIPT_NAME`, or `APPLICATION_ROOT` handling and its templates hardcode absolute paths like `/admin`. Proxied under a subpath it would break — and break *silently into Open WebUI*, whose routes match the escaped paths. `lab.local/beekeeper` is a 302 to port 5000, not a proxy.

---

## Adding a model

Models are declared in **`hosts/lab/vars.yml`** under `llama_models` — not in the template, which only renders them. llama-swap starts a backend on demand, proxies to it, and shuts it down after its TTL, so many models can be configured while only the one in use holds VRAM.

### Know your GPUs before you place a model

| Index | Card | VRAM | PCI |
|---|---|---|---|
| `0` | RTX 3060 | 12 GB | `04:00.0` |
| `1` | RTX 3090 | 24 GB | `0A:00.0` |

**Index 0 is the smaller card**, and that one numbering holds everywhere — `gpus`, `tensor_split`, and `nvidia-smi` all agree.

> ⚠️ That agreement is *manufactured*, not natural. Left alone, CUDA orders devices fastest-first and calls the **3090** index 0 — the exact reverse. The role passes `-e CUDA_DEVICE_ORDER=PCI_BUS_ID` into each container to force PCI order. Remove that env var and every `tensor_split` silently inverts, quietly loading the big half of a model onto the small card. The `CUDA_DEVICE_ORDER` in the systemd unit does **not** cover this: it applies to the llama-swap process, and the model runs in a container with its own environment.

### Placement: keep the 3060's share small

`-sm layer` is pipelined, not parallel, so the 3060 is the slow link in the chain. The less of a model it holds, the faster generation runs. The swapping-lane models are tuned for speed. If one of them is running, nothing is training.

**Never set `ngl`.** `tensor_split` is allowed only on `gpus: all` with the 3090 taking the larger share, and `verify.yml` enforces both rules. Leaving `tensor_split` unset hands placement to llama.cpp's `--fit`, which splits by *free* VRAM. On an empty 3060 that puts ~9 GB on the slow card and leaves Gemma ~1.5 GB if it loads afterwards.

Measured 2026-12-08 with `scripts/bench_split.sh`, generation tok/s:

| Model | Split | 3060 empty | Gemma resident | VRAM (3060 + 3090) |
|---|---|---|---|---|
| laguna | `--fit` | 159 | 162 | 9.3 + 17.5 GB |
| laguna | `1,9` | **173** | **170** | 3.8 + 23.0 GB |
| qwen3.8-27b | `--fit` | 24.7 | 25.0 | 7.7 + 16.4 GB |
| qwen3.8-27b | `1,9` | **28.7** | **28.4** | 3.0 + 21.1 GB |
| qwen3-coder (removed) | `--fit` | 136 | 99 | 10.0 + 18.3 GB |
| qwen3-coder (removed) | `1,6` | 148 | **fails to load** | 4.5 + 23.8 GB |

A model past ~25 GB of weights gets no split: no fixed ratio fits both with and without Gemma, and `--fit`'s CPU spill is what lets it load when Gemma is up. That is why the 35B-A3B coders run Q4_K_M, not Q6_K. At Q6_K they fell from 172 to 87 tok/s with Gemma resident. Before adding a split to any model, check that it loads with Gemma resident, that Gemma loads after it, and that Gemma can still take an image.

> ⚠️ `-ngl 99` silently defeats all of this. llama.cpp says so plainly and then fails to load: `common_fit_params: failed to fit params to free device memory: n_gpu_layers already set by user to 99, abort`. That is why `ngl` is opt-in in the template rather than defaulted.

It also degrades gracefully in the case that matters. With a training job holding 18 GB of the 3090 and the family model holding the 3060, a 19 GB model still loaded — 4.4 GB on the 3090, 2.5 GB on the 3060, the rest on CPU, at 34 tok/s. **The training job was untouched.** Slower, but serving, and nothing had to be evicted.

### The current catalog, measured

Gemma resident on the 3060, measured 2026-12-08 with `scripts/bench_split.sh`. The coders were measured on a coding prompt, 500 tokens, because MTP draft acceptance depends on the content:

| Model | Lane | Generation | Notes |
|---|---|---|---|
| `qwen3.6-35b` | swapping | **220 tok/s** | Q4_K_M, MTP, coding candidate |
| `ornith-1.5-35b` | swapping | **199 tok/s** | Q4_K_M, MTP, coding candidate |
| `laguna-xs-2.1` | swapping | **164 tok/s** | Q4_K_M, general + coding |
| `qwen3.8-27b` | swapping | **28 tok/s** | dense Q6_K, coding candidate |
| `gemma-4-12b` | resident | **41 tok/s** | 3060 only, text+image+audio |

Prompt processing on the 35B-A3B coders is about half Laguna's (250 vs 530 tok/s on a cold prompt). On long agent contexts that narrows their lead.

All of these models reason before answering, and so does Gemma — a short `max_tokens` can be consumed entirely by `reasoning_content`, returning an empty `content` that looks like a failure but is not. Raise `max_tokens` or cap thinking with `--reasoning-budget`.

### Two lanes: swapping and resident

Models land in one of two llama-swap groups, chosen by the `group:` key.

| | `gpu` (default) | `resident` |
|---|---|---|
| Placement | `gpus: all` | `gpus: device=0` (3060) |
| Concurrency | one at a time | stays loaded |
| Eviction | TTL, and by each other | never |
| For | big transient models | the always-on family model |

`resident` sets `persistent: true`, which is the load-bearing flag: without it the exclusive `gpu` group unloads the family model every time you ask a big model a question. **Verified**: with Gemma resident, loading laguna left Gemma loaded and answering.

`verify.yml` enforces that a `resident` model is pinned to `device=0`. A never-evicted model on the 3090 would permanently deny the training card, which is the one thing this box must not do.

### 1. Get the weights

Use `scripts/fetch_model.sh`, which fetches in parallel and **verifies the sha256** against what Hugging Face publishes:

```bash
ssh lab
bash scripts/fetch_model.sh google/gemma-4-12B-it-qat-q4_0-gguf gemma-4-12b-it-qat-q4_0.gguf
```

> ⚠️ **Never skip the checksum.** A parallel fetch of a 24 GB model produced a file of *exactly* the right byte length whose contents were wrong. It loaded with no error and generated fluent gibberish (`告诉她-même-than淯-neck-neck-than...`). Size proves nothing; only the hash does. The script refuses to fetch anything Hugging Face does not publish a hash for.

Two reasons not to use llama.cpp's built-in `-hf` downloader: it measured 0.5–4 MB/s where parallel fetching sustains ~100 MB/s, and it does no verification you can see. Hugging Face shapes throughput per connection — one stream starts near 30 MB/s and decays to ~2 MB/s within a minute.

Weights can also be placed by hand; `/data/models` is group `ml` with setgid, so files stay readable by the `llm` and `beekeeper` users.

### 2. Declare it

Add an entry to `llama_models` in `hosts/lab/vars.yml`. `${PORT}` is llama-swap's macro — it assigns a free loopback port per backend, so backends are never LAN-exposed.

```yaml
  - name: my-model
    file: my-model-q6_k.gguf     # fetched by scripts/fetch_model.sh
    hf_repo: org/my-model-GGUF   # REQUIRED -- see below
    gpus: all                    # all | device=0 (3060) | device=1 (3090)
    ctx: 65536
    threads: 16
    args: "--jinja -fa on --cache-type-k q8_0 --cache-type-v q8_0"
```

> ⚠️ **`hf_repo` is mandatory on any `file:` model, and `verify.yml` enforces it.**
> `/data/models` (49 GB) is **excluded from backups** precisely because these weights are
> re-downloadable — and that exclusion is only safe while the upstream is written down. On
> 2026-11-09 all three models were hand-placed with no recorded source, and recovering
> `Laguna-XS-2.1-Q4_K_M.gguf`'s origin (`poolside/Laguna-XS-2.1-GGUF`) took a web search. A model
> with no `hf_repo` exists in exactly one place: the drive that has dropped out three times.
>
> Nothing in Ansible fetches these. `scripts/fetch_model.sh` is a manual step, no task calls it,
> every declared model uses `file:` rather than `hf:`, and `hf-cache/` is empty. "Rebuildable from
> code" is therefore only true for models whose source is recorded here.

For an always-on model on the 3060, add `group: resident` and `ttl: 0`. A multimodal model also takes `mmproj: <projector>.gguf`, which becomes `--mmproj`.

`--jinja` is required for anything doing tool calls: it makes llama.cpp use the model's real chat template.

Gemma 4 reasons before answering, which costs latency on trivial questions — 254 thinking tokens for "17 × 23", about six seconds. `--reasoning-budget N` caps it (`0` disables thinking, `-1` is unrestricted and the default). Left unrestricted for now; add it to `args` if the family model feels slow to answer simple things.

### 3. Apply and confirm

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml --tags llama_swap
```

The config installs with `validate: llama-swap -config %s -validate`, so a malformed config is rejected *before* it reaches disk and the running service is never left broken. By hand:

```bash
ssh robertcowher@lab.local \
  '/usr/local/bin/llama-swap -config /etc/llama-swap/config.yaml -validate'
# config is valid: 1 model(s), 0 peer(s)
```

### Using it from the web UI

Open WebUI at `http://lab.local:8000/` is already pointed at llama-swap's OpenAI-compatible endpoint (`OPENAI_API_BASE_URL=http://host.docker.internal:8080/v1`, in the compose file). New models appear in its dropdown once llama-swap knows about them. If one doesn't show, refresh the model list under **Settings → Connections**.

> ⚠️ **Container → host traffic needs its own firewall rule.** Open WebUI reaches llama-swap over the Docker bridge, so its packets arrive from `172.16.0.0/12`, *not* the LAN subnet. The `lan_subnet` ufw rule does not cover them and default-deny drops the traffic — the symptom is an empty model dropdown, **not** an error. There is a separate ufw rule for the bridge range. Any other native service containers must reach needs the same treatment.

### Using it from a harness or agent

llama-swap speaks the OpenAI API, so anything accepting a custom base URL works. There is no API key — it's LAN-only and unauthenticated, so pass any non-empty placeholder where a client demands one.

```bash
export OPENAI_BASE_URL="http://lab.local:8080/v1"
export OPENAI_API_KEY="none"

# what does the server actually offer?
curl -s http://lab.local:8080/v1/models | jq '.data[].id'

# a real completion
curl -s http://lab.local:8080/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen3.6-35b","messages":[{"role":"user","content":"hi"}]}' \
  | jq -r '.choices[0].message.content'
```

The first request to an unloaded model blocks while llama-swap starts the backend — that's the swap working, not a hang. `healthCheckTimeout` (currently 900s) bounds the wait; raise it for large models on a cold cache.

Prefer `lab.local:8080` over a raw IP in anything you keep. mDNS resolves exactly one name — `webui.lab.local` and friends will **not** resolve without extra avahi configuration, which is why all web routing is path-based on the single host.

### Freeing the GPU for a training run

A loaded model holds its VRAM until it is unloaded. CUDA allocations are not preemptible: if a
training run asks for memory llama.cpp is holding, the **training run** is what fails, with
`CUDA_ERROR_OUT_OF_MEMORY`. llama.cpp is never asked to yield and never learns anything wanted the
memory. Measured with laguna resident on the 3090 (16634 MiB held): a 20 GiB request failed, and
five seconds later the model was still loaded and holding every byte.

This matters more now that the default placement spans **both** cards — a loaded model puts weights
on the 3090 *and* the 3060, so it is the whole box that is occupied, not one card.

Before a large run, free the card by hand:

```bash
curl -s http://lab.local:8080/unload    # drops loaded models; VRAM returns to ~1 MiB
nvidia-smi --query-gpu=index,memory.used --format=csv
```

Left alone, a model releases itself after its `ttl` (currently 900s idle). That is the intended
default: this is an RL box that occasionally serves models, so the automatic path is to wait it
out, and the command above is for when you would rather not.

The failure is deferred, which is the part that bites. PyTorch grows its allocator pool on demand,
so a run can start inside the leftover VRAM, train for an hour, and then die on a batch that
spikes — or when llama-swap loads a *larger* model mid-run. If a run must not fail, unload first
rather than trusting the headroom.

To re-measure any of this, `scripts/vram_probe.py` asks for a given amount of VRAM on a given card
and reports what the driver says. It uses `libcuda` directly, so it needs no torch — but it has to
run on the host with the GPUs:

```bash
scp scripts/vram_probe.py lab:/tmp/
ssh lab '/opt/conda/envs/py312/bin/python /tmp/vram_probe.py 1 20'   # device 1 = the 3090, 20 GiB
```

Exit code 2 means out of memory, 1 means any other CUDA failure.

---

## Web search

Open WebUI can search the web before answering. The backend is **SearXNG**, running in the same compose project.

It publishes no ports and Caddy does not proxy it, so nothing on the LAN can query it — Open WebUI reaches it by service name at `http://searxng:8080`. Its secret key is generated on the host at `/data/searxng/secret_key` and never enters this repo, which is public.

Two settings are load-bearing and easy to lose:

- **`formats: [html, json]`** in `searxng-settings.yml.j2`. SearXNG ships HTML-only; Open WebUI's backend parses JSON. Without it every search fails with a 403.
- **`limiter: false`**. The limiter exists to stop scraping by strangers, and the only client here is Open WebUI issuing bursts of programmatic queries — exactly what it blocks. Safe only because the container is unreachable from outside the compose network.

Check it directly:

```bash
ssh lab 'docker exec webstack-open-webui-1 \
  curl -s "http://searxng:8080/search?q=test&format=json" | jq ".results | length"'
```

An engine failing is normal and not a fault — SearXNG aggregates many, and a `CAPTCHA` entry under `unresponsive_engines` (DuckDuckGo does this often) just means the others carried the query.

### ⚠️ Open WebUI settings do not come from the compose file

Most Open WebUI settings are **PersistentConfig**: the environment variable seeds the value on the *first* start only, and from then on the copy in `webui.db` wins. A compose env var can therefore say one thing while the running app does another, with nothing reporting the drift.

This is not hypothetical. A hard-coded `192.168.1.30` survived the DHCP audit inside that database, and `ENABLE_OLLAMA_API=false` silently did nothing while every page load spent ~10s waiting on an Ollama that does not exist.

Declare such settings in `roles/webstack/templates/openwebui-desired-config.json.j2`. The play forces them into the database, reports `changed` only when it writes, and restarts the container. **Changing one of these in the Open WebUI admin UI will be reverted on the next Ansible run** — that is the point, but it will surprise you if you forget.

---

## bobgpt

A from-scratch GPT served behind the same Open WebUI as everything else. The
code lives in **`github.com/bobcowher/bobgptv1`** and is owned there, not
here. This repository does deployment only: a user, a directory, a facts file,
a bootstrap clone, a unit, and the Open WebUI upstream. Nothing here names a
run, a checkpoint, a model size or a package version.

Design and rationale: `docs/superpowers/specs/2026-10-04-bobgpt-serving-design.md`.

### Turning it on

```bash
sudo systemctl start bobgpt      # it does NOT start at boot, on purpose
sudo systemctl status bobgpt
```

It is a GPU service on a box whose GPUs exist for training, so it is started
by hand and `verify.yml` asserts it stays disabled. The box powers itself off
overnight, so it is off again every morning regardless.

If it fails with `status=203/EXEC`, the repository has not supplied
`/opt/bobgpt/src/serve.sh` yet. `verify.yml` warns about this by name rather
than leaving you with systemd's error.

### The contract

Ansible publishes every host-specific fact to **`/etc/bobgpt/host.env`**. The
unit loads it with `EnvironmentFile`, and the repository's `deploy.sh` can
read the same values with `set -a; . /etc/bobgpt/host.env; set +a`.

| Variable | Value |
|---|---|
| `BOBGPT_SRC` | `/opt/bobgpt/src` — the checkout, owned `robertcowher:ml` |
| `BOBGPT_VENV` | `/opt/bobgpt/venv` — **not** created by Ansible; `deploy.sh` owns it |
| `BOBGPT_PYTHON` | the interpreter to build that venv from |
| `BOBGPT_CHECKPOINT_ROOT` | `/data/datasets/bobgptv1/checkpoints`, read-only |
| `BOBGPT_HOST` / `BOBGPT_PORT` | `0.0.0.0` / `8100` — see below |
| `BOBGPT_DEVICE` | which card |
| `BOBGPT_MAX_LOADED` | how many runs may be resident at once |
| `BOBGPT_CACHE` | the one writable path |

The repository must provide `$BOBGPT_SRC/serve.sh`, executable, serving an
OpenAI-compatible API on `$BOBGPT_HOST:$BOBGPT_PORT`. Everything else —
dependencies, uvicorn flags, logging, which checkpoints are exposed — is the
repository's business.

**`BOBGPT_PYTHON` is not a detail.** The 3.14 that ships natively has no torch
wheels, so the venv has to be built from the conda 3.12. The beekeeper role
documents the same trap.

### Updating it

`deploy.sh` in the repository owns this, and needs sudo only for the restart:

```bash
cd /opt/bobgpt/src && git pull && sudo systemctl restart bobgpt
```

Ansible clones the checkout **once** and never updates it (`update: false`),
so a pull or a branch switch is never reverted by a playbook run. Change the
branch on the box, not in `hosts/lab/vars.yml`.

### Deploying as beekeeper rather than as yourself

The checkout is owned by `robertcowher` and group `ml`, and **group membership
alone is not enough to deploy from a second account.** Three things had to be
granted, and each one fails in a way that does not name itself:

| | Symptom without it |
|---|---|
| `safe.directory` in `/etc/gitconfig` | `fatal: detected dubious ownership in repository` — git's check is on the **owner**, so being in `ml` does not satisfy it |
| default ACL `group:ml:rwx` on `/opt/bobgpt` | the *next* deploy, run by the other user, fails on whatever directory the previous one created — `umask 0022` makes them `2755` |
| `/etc/sudoers.d/bobgpt-deploy` | `sudo systemctl restart bobgpt` is refused |

`setgid` was already on the tree and is **not** sufficient: it fixes the group
of a new file, not its mode, and the mode is what `umask` gets wrong. A default
ACL overrides `umask`, which is why it is the fix.

⚠️ **One side effect, and it undoes the fix by another road.** On this kernel,
coreutils `mkdir` inside a directory that has a default ACL also sets the
**sticky** bit (`7775` here; `5775` in the checkpoint tree, where the storage
role's ACL has done the same since it shipped). A sticky directory lets only
its owner delete files inside it — so the other user's `git reset --hard`
fails there. `git`, `python` and `install -d` are unaffected, so a deploy never
creates one; a hand `mkdir` in this tree does. `chmod 2775` it, and note that
`verify.yml` fails on any sticky directory under `/opt/bobgpt` so this gets
caught before a deploy log blames something else.

`restart` **starts a stopped bobgpt**, which is not always what a pipeline
wants from a unit that is deliberately not enabled. `try-restart` is granted
too and leaves a stopped service stopped.

The log needs a wrapper. A system unit's journal is readable by `root`, group
`systemd-journal` and group `adm`, and journald cannot scope any of that to one
unit — so the choice was every log on the box or a bounded reader:

```bash
sudo /usr/local/sbin/bobgpt-logs        # last 200 lines of bobgpt.service
sudo /usr/local/sbin/bobgpt-logs 500
```

It takes a line count and nothing else; the unit is a constant inside it.
`sudo journalctl -u bobgpt *` would have been simpler and is **wrong**:
sudoers wildcards match further arguments, so `-u bobgpt -u ssh` satisfies the
pattern and prints the ssh journal. `scripts/test_bobgpt_logs.sh` holds the
wrapper to that boundary, and it must stay root-owned — it runs as root on a CI
account's say-so.

Beekeeper has **no ssh private key**, so it cannot run the repository's
`deploy.sh` top-level: that script ssh's to lab. Its pipeline runs the host-side
steps directly.

### Why it binds 0.0.0.0 and is still private

Open WebUI is a container. It reaches host services through
`host.docker.internal`, which `host-gateway` resolves to the **Docker bridge
gateway** (`172.17.0.1`) — not the host's loopback. **A service bound to
`127.0.0.1` is unreachable from it.** llama-swap works precisely because it
binds all interfaces too.

ufw default-denies incoming, and the firewall role allows `8100` from **two**
sources: `docker_bridge_subnet`, so Open WebUI can reach it, and
`lan_subnet`, so you can `curl` it from the desktop while iterating.

**The Docker rule is not redundant, and it is the one that looks it.** Because
the port is open to the LAN, it is easy to conclude the `172.16.0.0/12` rule
is covered by the `192.168.1.0/24` one and remove it. It is not: container
traffic arrives from a bridge address, which `lan_subnet` does not match.
Delete it and the model dropdown breaks while every hand test from the desktop
still passes. `verify.yml` asserts it for that reason.

Verified by experiment on 2026-10-04: a listener on `0.0.0.0:8100` answers
`200` both from inside the `open-webui` container and from the desktop. Before
the Docker rule existed the container connection **timed out** regardless of
bind address, which reads like a dead service rather than a blocked port —
worth remembering the next time something on the host is unreachable from a
container.

### What protects the training checkpoints

**POSIX does not.** The checkpoint tree is group `ml` with group write, which
is deliberate — it is how beekeeper writes runs and how you share them — and
the service user is in `ml` so it can read the weights. It can also create
files there.

`ProtectSystem=strict` on the unit is what prevents it, by making the whole
filesystem read-only except `BOBGPT_CACHE`. Verified with `systemd-run` using
the unit's exact settings: the write fails with *Read-only file system* while
the cache stays writable and the weights stay readable. `verify.yml` asserts
`ProtectSystem=strict` and that the checkpoint root never appears in
`ReadWritePaths`.

So that line in the unit is load-bearing. Do not relax it to fix a permissions
problem; fix the permissions.

### Shared dataset readability

bobgpt reads checkpoints that **beekeeper** writes: two services, two users,
one tree. The setgid bit on `/data` fixes the *group* of new files, but not
their *mode* — that comes from the writing process's umask. bobgpt could read
those checkpoints only because `beekeeper.service` happens to run
`UMask=0022`.

A **default ACL** on `storage_ml_read_dirs` makes it structural instead: when
a directory carries one, the umask is not applied to files created in it.

Proven on 2026-10-04, writing as `beekeeper` under `umask 0077`:

| | New file mode | bobgpt can read |
|---|---|---|
| With default ACL | `-rw-rw-r--` | yes |
| Without | `-rw-------` | **no** |

Without the ACL this would have failed only for runs written *after* a umask
change, while older runs kept working — a slow and confusing shape of bug.

To extend it to another shared tree, add the path to `storage_ml_read_dirs` in
`hosts/lab/vars.yml`. Keep the list short; it is for data genuinely shared
between services, not a blanket loosening.

### How it interacts with the overnight poweroff

Two settings in `hosts/lab/vars.yml`, and they are a pair:

- `power_gpu_exclude_units: [bobgpt.service, marty-vla.service]` — a CUDA
  context lives for the life of a process once initialised, so a running
  bobgpt (or VLA server) would appear in `nvidia-smi` forever and veto every
  shutdown. They are excluded **by cgroup**, not by switching the GPU check
  off, so a hand-run training script still vetoes.
- `power_bobgpt_unit: bobgpt.service` — a completion request in the last hour
  vetoes the shutdown, so the box cannot power off during a conversation.

Net effect: left running and idle, the box still powers off overnight. In use,
it does not.

**Both halves verified in production on 2026-10-04**, with the service
actually running and holding 1530 MiB on the 3060:

```
bobgpt inference         1 request(s) in 60m      <- vetoes, correctly
gpu compute processes    0 (excluding bobgpt.service)
```

And the exclusion is by identity, not blanket — a CUDA process started outside
the unit (in a `session-*.scope`) still counts:

```
gpu compute processes    1 (excluding bobgpt.service)
  - 1 process(es) holding a CUDA context
```

That second check is the one worth repeating if the GPU signal is ever
changed. It is what distinguishes "ignore bobgpt" from "ignore the GPU", and
only the first is safe.

### The 3060 is shared

`bobgpt_device` is `cuda:0`, the 3060 — and `gemma-4-12b` is llama-swap's
resident-lane model, pinned to the same card, where a Q4 12B at 32k context
takes most of its 12GB. A 124M model is around 0.7GB so it should still fit,
but if both are loaded and something OOMs, move `bobgpt_device` to `cuda:1` or
stop one of them. This is a variable because it is a judgement call per
session, not a constant.

---

## SonarQube

Robert's fork of SonarQube Community Build
(`github.com/bobcowher/sonarqube`), built from source on this host. It adds
long-lived branch analysis, bundled as a plugin rather than installed as one.
Design: `docs/superpowers/specs/2026-10-12-sonarqube-deployment-design.md`.

- **URL:** `http://lab.local:9000`, or `http://lab.local/sonar` which redirects
  there. Same URL for the browser and for `sonar.host.url`.
- **Deploy or update:** `ssh lab sonarqube-deploy`. It resets
  `/opt/sonarqube/src` to `origin/master`, builds the zip, unpacks it to
  `/opt/sonarqube/releases/<version>-<sha>`, flips `/opt/sonarqube/current`,
  restarts, and **rolls the symlink back if the new release does not reach
  `UP`**. The first build on 2026-10-13 took 6m34s on a cold Gradle cache,
  well under the 20-45 minutes budgeted.
- **Which release is live:** `readlink /opt/sonarqube/current`, cross-checked
  against `curl -s localhost:9000/api/server/version`. `verify.yml` asserts
  these agree, because a flipped symlink with a stale process serving looks
  healthy in every other way.
- **Roll back by hand:** point `current` at an older release directory and
  restart. `sonarqube-deploy` keeps three.
- **Logs:** `/var/log/sonarqube/{sonar,web,ce,es}.log`. The journal
  (`journalctl -u sonarqube`) carries only the launcher's output; the useful
  detail is in those four files. Both startup failures on 2026-10-13 were
  diagnosable only from `web.log` and the journal's Elasticsearch stack trace,
  not from `systemctl status`.
- **Configuration:** `/etc/sonarqube/sonarqube.env`, read by the unit as an
  `EnvironmentFile`. `SONAR_JDBC_URL` style keys map from `sonar.jdbc.url` by
  uppercasing and replacing `.` and `-` with `_`. Nothing is configured inside
  a release directory, which is what makes the symlink swap atomic.

### 🔴 Branch analysis does not work yet

This is the reason the fork exists, and as of commit `22b9e9e965a` it is only
half wired. A branch scan is accepted, the branch is created, and
`api/project_branches/list` returns it — then the compute engine rejects the
report:

    api/ce/activity -> status FAILED, branch "feat", branchType BRANCH
    errorMessage "Branches and Pull Requests are not supported in
    Community Edition"

That check is `AnalysisMetadataHolderImpl.setBranch` (line 129 of
`server/sonar-ce-task-projectanalysis`), gated on
`EditionProvider.Edition.COMMUNITY`. The feature commit adds 26 new files and
never touches that class — its single deletion is an expected object count in
`CeWsModuleTest`. The scanner and web-server halves are implemented; the
compute-engine gate is not. `docs/community-branch-analysis.md` in the fork
states "No Java agent or replacement web archive is required", while the
upstream plugin it was derived from patches exactly this class with an agent.
The doc and the code disagree.

`scripts/smoke_sonarqube.sh` is the regression check and **currently fails**,
on purpose. Run it on lab with a user token:

    SONAR_TOKEN=squ_xxx ./scripts/smoke_sonarqube.sh

Beware the weaker assertion it replaced: "the branch is in
`project_branches/list`" **passes** against the broken server, because a
branch is listed the moment the scanner registers it, with an empty status
object. The script now asks for a *measure* on that branch, which exists only
once the compute engine has analyzed it.

### Never install a plugin through the web UI

There is no `sonar.path.extensions`: a Marketplace plugin lands inside the
release directory and the next deploy destroys it. Anything needed must be
bundled in the fork, where a git SHA describes it. This is also what keeps
"clone the Ansible repo and get this host back" true.

Since 2026-10-13 the filesystem enforces this rather than merely documenting
it. The unit runs `ProtectSystem=strict`, so the release tree is read-only at
runtime and a Marketplace install fails outright instead of appearing to work
until the next deploy. `extensions/downloads` is pre-created by
`sonarqube-deploy` — the web server refuses to start without it, because
`PluginDownloader.start()` throws if it cannot create it.

### A dirty Elasticsearch index after a hard poweroff

This box powers off nightly, and an unclean Elasticsearch shutdown can leave
the index inconsistent — the symptom is SonarQube starting but projects or
issues being missing or unsearchable. The index is **derived state**, rebuilt
from PostgreSQL:

    sudo systemctl stop sonarqube
    sudo rm -rf /data/sonarqube/data/es*
    sudo systemctl start sonarqube

Reindexing takes a few minutes and loses nothing.

### What a rebuild does not restore

`ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml --tags sonarqube`
against a bare host restores the toolchain, the database, the checkout, a
build, the service, the firewall rule and the route — one command, because the
role runs `sonarqube-deploy` when `/opt/sonarqube/current` is absent.

It does **not** restore the contents of PostgreSQL: projects, issues, analysis
history, quality gates, users and tokens. No backup is taken, by Robert's
decision on 2026-10-12. A rebuild gives a clean working server with no past
analyses. If that ever stings, a nightly `pg_dump` at ~23:30 is the fix — not
midnight, because the power role's shutdown window opens at 00:00 and the job
would race the poweroff.

### 🟡 The admin password is still the default

`admin`/`admin` works on a LAN-reachable service. Change it in the UI (My
Account → Security). It is deliberately not managed by Ansible: a password in
this repo would be a password in a public repository, and the DB password
pattern — generated on the host, never leaving it — does not fit a credential
a human has to type.

### Idle cost

Measured 2026-10-13: **0.0176% of 32 cores**, against a
`power_idle_cpu_max` of 5.0%. That is 1.69 CPU-seconds in a 300-second
window — 0.56% of a single core — read from the unit's own cgroup accounting
(`systemctl show sonarqube.service -p CPUUsageNSec`, sampled twice). Resident
memory 3.61GB across 450 tasks and three JVMs. The load-average contribution
is about 0.006.

Comfortably clear, so SonarQube has no exclusion in the power role and gets no
veto signal — an idle SonarQube means nobody is using it.

**Why the cgroup and not `sar`:** the ambient numbers over the same hour were
`ldavg-5` 1.06 and CPU 3.24%, which trips `power_idle_load_max` of 0.50 — and
none of it was SonarQube. A `bobgpt-v1-tuning` run was holding one core at
99.9%, and one core of 32 is 3.1%, which is essentially the whole ambient
reading. `sar` measures the machine; the question here was what this one
service costs. If you ever need to re-measure, measure the unit, or measure
the machine with nothing else running on it.

For the record, the real idle check's verdict during that window
(`sudo /usr/local/sbin/lab-idle-shutdown --dry-run`) was *staying up* on four
signals — load peak, beekeeper training, a CUDA context, and open login
sessions — and SonarQube was not among them.

---

## marty station

The demo-recording station from **`github.com/bobcowher/marty-v1`**: the HUD
and calibration page, the DATASET panel, the recorder, and (on `v2`) the RUN
tab. It is a ZMQ client of the marty arm, which it finds as `marty.local`.
The code and its dependencies are owned in that repository. This one owns the
user, the first clone, the first environment build, the unit, the firewall
rule, and write access to the dataset. The split is the same as bobgpt's.

| | |
|---|---|
| Page | `http://lab.local:8090/` |
| Unit | `marty-station.service`, enabled at boot, `Restart=always` |
| Runs as | `station` (UID 2004), groups `ml` and `input` |
| Checkout | `/opt/marty-station/src`, owned by `robertcowher`, bootstrapped on `v2` |
| Environment | `/opt/marty-station/env`, a venv on the conda Python in `/opt/marty-station/python` |
| Dataset | `/data/datasets/marty-v1`, **the master copy** since 2026-12-13 |

```bash
systemctl status marty-station
journalctl -u marty-station -f          # "Connected to marty.local" / "Waiting for marty.local"
curl -s http://lab.local:8090/api/state | jq .clients
```

It starts in any order: with marty off it logs `Waiting for marty.local` and
keeps polling. Leaving it running is safe because an idle station sends marty
nothing, so it never holds the arm. A pad plugged into lab is picked up through
`/dev/input`. With no pad, the page still works and says there is no station
pad.

### Redeploying from marty-v1

Ansible clones once (`update: false`) and installs dependencies only if the
station's imports do not resolve, so a deploy is never undone by an apply. A
deploy is three steps as `robertcowher`, none of which needs anything from
this repository. marty-v1's `./deploy_station.sh [branch]` runs them from the
desktop: with no argument it pushes the current branch and deploys that, and
with a branch name it deploys that branch from GitHub without pushing. By hand:

```bash
ssh lab 'cd /opt/marty-station/src && git fetch -q origin && git checkout -q <branch> \
  && git pull -q --ff-only origin <branch> \
  && /opt/marty-station/env/bin/pip install -q -e ".[station]" \
  && sudo systemctl restart marty-station'
```

What the unit fixes is the command line: `python -m station --robot
marty.local --port 8090 --root /data/datasets/marty-v1`. The repository's
`station.sh` activates a conda env from the desktop's home, so it cannot be
the entrypoint here. A new flag the station needs on lab is a change to
`roles/station/templates/marty-station.service.j2`. Everything inside the
station is not.

> ⚠️ **Install with the venv's own `pip`, as above.** The venv is there so that
> `pip` run as `robertcowher` cannot count a package in
> `~robertcowher/.local` as already installed. The service runs with
> `ProtectHome=true` and cannot see that directory. This happened on the first
> install: flask's `click` was skipped that way and the station died on import.

### The dataset is master here now

Demos recorded at this station land in `/data/datasets/marty-v1`, which the
nightly restic backup covers. Before 2026-12-13 this directory was a mirror of
the desktop's copy, pushed by marty-v1-data's `scripts/sync_data.sh`. The two
copies were identical (137 shards) when lab took over.

> ⚠️ **Do not run `sync_data.sh` from the desktop any more.** It makes lab
> match the desktop, offers to delete every shard the desktop lacks, and
> overwrites `phrases.json`, so it would delete demos recorded here. Anything
> still recorded on the desktop has to be copied up without `--delete`.

The tree is `robertcowher:ml`, setgid, with a default ACL granting group
`ml` write. The station writes shards and renames task folders, and
`robertcowher` can still edit or delete anything by hand. A hand `mkdir` in
there comes out sticky on this kernel (see the bobgpt notes), which stops the
other user deleting in it. `verify.yml` fails on a sticky directory, and
`chmod 2775` fixes it.

### Overnight

An open station page holds an event stream connected, and the idle check
counts that as use, the same way it counts a Mumble client. A browser tab left
open on the station overnight therefore keeps lab up.

---

## marty VLA server

The policy server behind the station's RUN tab, from
**`github.com/bobcowher/marty-v1`** (`src/`) and
**`github.com/bobcowher/marty-v1-vla`** (`policy/`). It holds the policy on
the RTX 3060, answers the command inbox on `:5570`, remembers the model the
RUN tab last picked, and copies each finished Beekeeper run's checkpoint into
`/opt/marty-vla/checkpoints` for picking. Since 2026-12-14 it ran on lab by
hand out of `~/marty-vla`; since the cutover it is `marty-vla.service`,
enabled at boot, and comes back with the same model loaded.

| | |
|---|---|
| Unit | `marty-vla.service`, enabled at boot, `Restart=always` |
| Runs as | `vla` (UID 2005), group `ml` |
| Trees | `/opt/marty-vla/{src,policy,env}`, owned `robertcowher:ml`; `checkpoints/` is `vla:ml` |
| State | `/var/lib/marty-vla/server.json` (the pick) and the HF cache beside it |
| Port | `:5570`, binds all interfaces, **no ufw rule** |

Design and rationale: `docs/superpowers/specs/2026-12-16-marty-vla-service-design.md`.

```bash
systemctl status marty-vla
journalctl -u marty-vla -n 100
# the server's own view: state, model, loading, error
cd /opt/marty-vla/src && /opt/marty-vla/env/bin/python -m vla_server.cli \
  --lab 127.0.0.1:5570 status
```

Nothing on `:5570` answers HTTP, so it has no home-page tile — it is a row
in the no-page table instead. It binds all interfaces, and ufw's default
deny is what keeps it off the LAN: there is no rule for the port on
purpose, and `verify.yml` asserts there is none. Its only client is the
station on this box.

### The cutover: two applies, arm idle for the second

The role migrates the checkpoints, the 2 GB backbone and the RUN tab's pick
out of `~/marty-vla`, but it never kills a process it does not own, so the
move is two applies.

The role clones `src/` and `policy/` only if they are missing, and never
touches them again, so the branch matters only on the first apply. Pass
`-e vla_branch=audio` there: the default, `v2`, is 14 commits behind what the
hand-run server runs, and lacks `fetch.py`, STEPS PER PLAN and HOME ending a
run. Once `audio` has merged into `v2`, switch the checkout by hand at the next
deploy, and drop the flag.

Both applies use only the tags this needs. `power` is one of them: without it
the server's CUDA context would keep the box up every night.

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml --tags users,vla,power -e vla_branch=audio
```

The home-page row is separate: `--tags webstack`, whenever convenient.

1. The first apply builds the tree and the environment and copies the
   checkpoints and the backbone while the old server still runs — then it
   finds `:5570` held by something other than `marty-vla.service` and fails
   with a message saying to stop the hand-run server. That guard is the
   point: without it the unit would crash-loop on the port.
2. Stop the hand-run server, with the arm idle, and apply again. The role
   copies any checkpoint that arrived in between, writes the pick — the old
   server's final one — and enables and starts the unit.

The station stays up throughout, and a fresh host with nothing on `:5570`
goes through in one apply.

`~/marty-vla` is retired once the RUN tab test passes. Before deleting it by
hand, check that nothing still runs from its env (`pgrep -af marty-vla/env`;
a probe process did on 2026-12-16). The masters of every run live in
Beekeeper's project space, and the serving copies are re-fetchable.

### Redeploying by hand

Pull **both** trees, always. A `src/`-only pull would silently keep the old
policy serving — the server reads the policy through `--vla-repo`, and
nothing about updating `src/` touches it. The requirements come before the
editable install, for the same reason as the bootstrap: they pin an older
marty-gym that the editable install must replace.

```bash
ssh lab 'git -C /opt/marty-vla/src pull --ff-only \
  && git -C /opt/marty-vla/policy pull --ff-only \
  && /opt/marty-vla/env/bin/pip install -q -r /opt/marty-vla/policy/requirements.txt \
  && /opt/marty-vla/env/bin/pip install -q -e /opt/marty-vla/src \
  && sudo systemctl restart marty-vla'
```

Ansible clones both checkouts once and never updates them (`update: false`),
so a pull or a branch switch is never reverted by a playbook run.

### Overnight

The server holds a CUDA context for its whole lifetime, exactly like
bobgpt, so it is in `power_gpu_exclude_units` and excluded by cgroup: left
running and idle, the box still powers off overnight, and any hand-run CUDA
script still vetoes. The RUN tab keeps the box up the way it does today —
the station page's port is already a keep-awake signal.

---

## Routine changes

### Add a command-line tool

One line in `hosts/lab/vars.yml`, never a role edit:

```yaml
tools_apt:  [htop, nvtop, iotop, ncdu, tree, ripgrep, ..., your-tool]
tools_pipx: [nvitop, your-python-tool]
```

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml --tags tools
```

Use `tools_pipx` for anything from PyPI — Ubuntu 26.04 enforces PEP 668, so a system-wide `pip install` fails outright.

### Add a shared conda environment

```yaml
conda_envs:
  - { name: beekeeper, python: "3.12" }
  - { name: py312,     python: "3.12" }
  - { name: yourenv,   python: "3.12" }
```

Shared environments live in `/opt/conda/envs` and are **read-only** — deliberately, so nobody can mutate an environment a running service depends on. To install into one, clone it first; the clone lands in your home directory and is writable:

```bash
conda create -n mywork --clone py312
conda activate mywork
pip install whatever
```

`base` does not auto-activate. That's intentional — a base environment silently prepended to every shell's `PATH` is how the wrong Python ends up running a service.

### Open a new port to the LAN

For a **native** service, add the port to the loop in `roles/firewall/tasks/main.yml`. For a **container**, ufw won't help — add a rule to `roles/firewall/templates/docker-user-rules.sh.j2` above the DROP line and publish the container on the LAN. Prefer routing it through Caddy instead.

---

## Overnight power saving

The box **powers itself off** overnight when nothing has used it recently, and
stays off until you press the power button. There is no scheduled wake.

The check runs hourly from 00:00 to 08:00 and shuts down on the first pass where
nothing has touched the box in the last hour. If it stays busy through the whole
window it simply stays up for the day.

### Why it powers off rather than suspending

It suspended to S3 with a 17:00 RTC wake for about two hours on 2026-09-07,
until a suspend with 8.3GB resident on the 3060 corrupted both GPUs:

```
NVRM: Xid 31, MMU Fault: ENGINE CE2_PBDMA0
NVRM: uvm encountered global fatal error 0x60, requiring os reboot to recover
NVRM: Xid 154, GPU recovery action changed to 0x2 (Node Reboot Required)
```

Both cards needed a reboot and a training run crashed on the poisoned state. A
cycle with idle GPUs was clean, so the suspect is the driver's VRAM save/restore
under `PreserveVideoMemoryAllocations=2` rather than S3 itself.

A cold boot reinitialises the driver from nothing, so that failure cannot occur.
Powering off also draws less than S3 and removes the RTC alarm, its UTC
conversion, and any dependency on a BIOS wake feature. Cold boot is 36 seconds.

Wake-on-LAN was removed with the same change: it does not wake this board from a
full power-off (tested, no response), and the box is now never in any other
state.

### Skip tonight

```bash
ssh robertcowher@lab.local 'touch /run/lab-no-suspend'
```

On `/run`, so it clears itself at the next boot. Forgetting to remove it costs
one night, not every night.

### Find out why it did or didn't shut down

```bash
ssh robertcowher@lab.local 'journalctl -u lab-idle-shutdown -n 40'
```

Every run prints each signal and its verdict, on quiet nights and busy ones
alike. To ask the same question now, without waiting for the timer:

```bash
ssh robertcowher@lab.local 'sudo /usr/local/sbin/lab-idle-shutdown --dry-run'
```

`--dry-run` never powers off. Your own SSH session counts as a login session, so
a dry-run you invoke by hand always reports at least one reason to stay up.

### What counts as "in use"

| Signal | Window |
|---|---|
| Uptime at least 3 hours | since boot |
| CPU and load peak, via `sar` | last hour |
| llama-swap inference requests | last hour |
| Beekeeper training | now |
| Processes holding a CUDA context | now |
| Login sessions, via `loginctl` | now |
| bobgpt inference requests | last hour |
| Mumble clients connected | now |
| Browsers connected to the marty station | now |
| `/run/lab-no-suspend` | — |

Any single one cancels the shutdown, and anything the script cannot determine
counts as activity. The bias is deliberate: a false shutdown costs a training
run, a needless wakeful night costs pennies.

`sar` is the only signal with an hour of memory — every other one is
instantaneous and would happily power off a box whose run ended at 23:30. That
is why `sysstat` collection is not optional here; without it the script refuses
to shut down rather than guess.

**`sar` cannot see across a boot, which is why the uptime guard exists.** The
minutes a box spends powered off produce no samples, and no samples look
exactly like a quiet hour — so without the guard a machine that came up twenty
minutes ago reads as *maximally* idle. The "no history at all" check does not
catch it either: that one tests for zero rows, and twenty minutes of uptime
already yields two or three real ones, which is plenty to compute a peak of
0.00 and power off.

That is not hypothetical. On 2026-10-03 lab was switched on at 07:35:50 and
powered itself off at 08:00:06, reporting `Idle on every signal` on the
strength of two samples spanning ten minutes. The three-hour minimum is set
well above the one-hour history window on purpose: it is not padding to cover
the gap in the data, it is honouring the power button. This box has no RTC
alarm and no wake-on-LAN, so it is only ever running because someone walked
over and pressed the button — the clearest statement of intent to use it that
the machine ever receives.

Replayed against the six shutdowns on record, the guard changes exactly one of
them: the 08:00 one above. The other five all had 6 to 40 hours of uptime.

### Checking GPU health

```bash
sudo -u beekeeper /home/beekeeper/.conda/envs/<env>/bin/python scripts/gpu_health.py
```

Allocates and runs a kernel on every card. Worth knowing why it exists: during
the corruption above, `nvidia-smi` listed both GPUs with sane memory and a
running llama-server kept serving normally. Nothing visible said anything was
wrong — the failure only appeared when something asked for a *new* CUDA context.
"It booted and nvidia-smi looks fine" is not a health check.

### Changing the schedule

The `power_*` variables in `hosts/lab/vars.yml`. Set `power_shutdown_enabled:
false` to stop it without removing the role.

**Never set `Persistent=true` on the timer.** systemd would replay the overnight
runs missed while the box was off, so switching it on would power it straight
back down. `verify.yml` asserts this is off, and asserts the inverse too — that
a disabled timer is actually stopped, which caught a handler re-arming a feature
that config said was off.

---

## GPU power and heat

The 3090 is capped at **260 W** of its 350 W default, applied at boot by
`gpu-power-limit.service` from `gpu_power_limits` in `hosts/lab/vars.yml`. The
3060 is left at its 170 W default.

**Why a unit and not a command.** Power limits are *driver* state, not firmware
state: they reset on every reboot, and this box reboots every morning. A limit
set by hand is gone by tomorrow and nothing reports it. `verify.yml` asserts
the live `enforced.power.limit`, so a failed unit or a driver upgrade that
resets the cap is caught.

### The measured curve

bf16 matmul on the 3090, 30 s warmup + 60 s measured, 2026-10-04. Reproduce
with `scripts/gpu_power_sweep.py`.

| Limit | TFLOPS | Slower by | Peak heat | Total energy/job | GFLOPS/W |
|---|---|---|---|---|---|
| 350 W | 72.34 | — | — | — | 207.3 |
| 320 W | 69.61 | 3.9% | −8.5% | −5.0% | 218.1 |
| 290 W | 66.24 | 9.2% | −17.1% | −9.5% | 229.1 |
| **260 W** | **62.07** | **16.5%** | **−25.7%** | **−13.4%** | **239.4** |
| 230 W | 56.65 | 27.7% | −34.7% | −16.6% | 248.7 |

**Efficiency rises as the cap falls** (207 → 249 GFLOPS/W), so a fixed job at
260 W uses 13% *less total energy*, not merely a lower peak. You pay in
wall-clock time, not in kilowatt-hours. On an 8-hour run, 260 W finishes in
about 9h19m.

Ignore temperature as a tuning signal here: the sweep measured 320 W *cooler*
than 290 W, which is fan ramp plus 60 s being far too short for a 3090 to
reach thermal steady state. Watts are what heat the room, and watts are what a
power cap bounds.

### Raising or lowering it for one session

```bash
sudo nvidia-smi -i 1 -pl 290     # or any value in 100..400
```

That holds until the next reboot, when the unit restores the configured value.
The thing that makes power limits annoying to manage is what makes this safe:
there is no cleanup to forget.

To change it permanently, edit `gpu_power_limits` and apply the `nvidia` tag.

### The clock offset (the headless "undervolt")

The 3090 also runs a **+100 MHz GPC clock offset**, applied by the same unit.

No consumer GeForce exposes a voltage setter on Linux, and the usual
`nvidia-settings -a GPUGraphicsClockOffset` route needs an X server this box
does not have. NVML 525+ exposes `GpcClkVfOffset` without X, which
`/usr/local/sbin/gpu-clock-offset` drives — `nvidia-smi` has no flag for it.

**Why it is equivalent to an undervolt.** At a fixed cap the card already picks
the highest voltage/frequency point that fits the budget. A positive offset
makes each voltage point deliver *more clock*, so the same watts do more work.
Same destination as flattening a curve in Afterburner, reached from the other
side.

Measured at a constant 259.4 W, every step verified **bit-exact over 300
iterations** with zero Xid errors:

| Offset | TFLOPS | Gain | Correctness |
|---|---|---|---|
| +0 | 62.80 | — | clean |
| +50 | 63.51 | +1.1% | clean |
| **+100** | **64.06** | **+2.0%** | clean |
| +150 | 65.12 | +3.7% | clean |
| +200 | 66.15 | +5.3% | clean |

At +200 the card matched the 290 W cap's throughput (66.15 vs 66.24 TFLOPS)
while drawing 260 W — the heat/throughput trade largely dissolves.

**+100 is deliberately conservative**, and the reason matters more than the
number: an unstable offset does not reliably crash, it returns **silently
wrong arithmetic**. Corrupted gradients that still converge produce a
checkpoint nothing flags, with no way to tell which runs were affected. On a
box whose entire output is model weights, err toward margin.

Two honest limits on that table. Run-to-run noise on this benchmark is about
1.2%, so a 2.0% gain is real but only barely distinguishable — it is kept
because it costs nothing, not because it is a big win. And **the stability
limit was never found**: +200 passed and nothing higher was tried, so the
margin above +100 is unknown, though at least 100 MHz.

Re-measure with `scripts/gpu_power_sweep.py` and the offset test after any
driver upgrade; a driver can shift the voltage/frequency curve underneath these
numbers.

### The 3060

Capped at **126 W** of 170 W — the same 74% ratio as the 3090 — with the same
+100 MHz offset, and it is effectively free:

| Setting | TFLOPS | vs stock |
|---|---|---|
| 170 W stock | 26.97 | — |
| 126 W | 26.34 | −2.3% |
| **126 W +100 MHz** | **27.06** | **+0.3%** |

The concern going in was that this card hosts the *interactive* services
(bobgpt, gemma) where latency is felt, unlike the 3090's batch training. It
turned out not to matter: a 3060 sits far closer to its efficiency sweet spot
than a 3090 pushed to 350 W, so capping it costs almost nothing. +0.3% is
inside the noise, so read it as "indistinguishable from stock at 26% less
power".

Neither figure is a clean sweep — `gpu_power_sweep.py` refuses to run while
another process holds the GPU, and bobgpt is resident there. Both numbers were
taken with bobgpt idle-resident so they compare fairly, but stop bobgpt first
if they ever need to be trusted harder than "the cap is free".

### Persistence mode is load-bearing

Both capped GPUs run with persistence mode on, set by the same unit **before**
the cap. Without it, the driver de-initialises a GPU once its last client exits
and **resets the power limit to default** — so the cap would silently revert to
stock and the next training run would start uncapped, with nothing reporting
it. `nvidia-smi` warns about exactly this in its Known Issues.

Measured cost: 0.08 W of extra idle draw. `verify.yml` asserts it, because a
capped GPU with persistence mode off is a cap that only looks applied.

### Locked clocks were measured and rejected

`nvidia-smi -lgc` was measured as an alternative across 1400–1700 MHz. At
matched wattage it was indistinguishable from a power cap — every gap inside
the 0.25% run-to-run noise. A power cap is preferred regardless, because it
bounds **watts**, which is the thing that heats the room; a locked clock bounds
clocks and lets power float with the workload.

### What is not available

Fan curves. They need `nvidia-settings`, which needs an X server, and this box
is headless. There is no way to trade fan noise for temperature here.

Direct voltage control. No consumer GeForce exposes a voltage setter on Linux.
The practical equivalent is a GPC clock offset at a fixed power cap — see
"Clock offsets" below if that is ever pursued.

---

## Upgrades and holds

Sixteen packages are held: everything matching `nvidia*`, `libnvidia*`, `docker-ce*`, `containerd*`. Unattended-upgrades is scoped to security origins only — and since the box started suspending overnight, **its timer is masked and it no longer runs on its own**. Its 06:53 slot falls inside the suspend window with `Persistent=yes`, so on resume it would have installed updates and restarted the Docker and NVIDIA stacks at the exact moment the box was wanted. Security updates are now a deliberate act:

```bash
ssh robertcowher@lab.local 'sudo unattended-upgrade -v'
```

Both exist for the same reason: an automatic driver bump moves the userspace libraries out from under the loaded kernel module and breaks every GPU container, with no warning until something tries to use a GPU. The distro default allowed the full release pocket, which would have done exactly that.

```bash
ssh robertcowher@lab.local 'apt-mark showhold'
```

### Deliberately upgrade the driver

1. Check what apt intends first — **if any line starts with `Remv`, stop**:
   ```bash
   sudo apt-get install --dry-run nvidia-utils-<branch> | grep -E '^(Remv|Inst)'
   ```
2. Update `nvidia_driver_branch` in `hosts/lab/vars.yml`.
3. Unhold, upgrade, **reboot** — the kernel module and userspace libraries must match, and a running kernel keeps the old module until restart.
4. Re-run the playbook to reapply holds, then verify GPUs still reach containers:
   ```bash
   ansible-playbook -i inventory/hosts.yml hosts/lab/verify.yml --tags nvidia,docker
   ```

### Update llama-swap

Set `llama_swap_version` and `llama_swap_sha256` in `hosts/lab/vars.yml`. Get the checksum from the release's own file — the download is verified against it before install:

```bash
curl -sL https://github.com/mostlygeek/llama-swap/releases/download/v<N>/llama-swap_<N>_checksums.txt \
  | grep linux_amd64
```

---

## When it breaks

Start here. The verify playbook usually names the problem faster than reading logs.

```bash
ansible-playbook -i inventory/hosts.yml hosts/lab/verify.yml
```

| Symptom | Likely cause | Check |
|---|---|---|
| SSH: *"System is booting up. Unprivileged users are not permitted to log in yet"* | `/run/nologin` still present — `systemd-user-sessions` queued behind a slow `network-online.target`. **Not a lockout; it clears.** Stop retrying: rapid attempts trip `MaxStartups` and add confusing `kex_exchange_identification` resets on top. | `systemd-analyze blame \| head` |
| Boot takes minutes | `systemd-networkd-wait-online` waiting on a NIC with no cable | `systemd-analyze critical-chain systemd-user-sessions.service` |
| Containers can't reach the internet | conntrack RETURN in `DOCKER-USER` missing or ordered after the DROP. Presents as silent hangs, no error. | `sudo iptables -S DOCKER-USER` |
| Open WebUI model dropdown is empty | Container → host traffic blocked; the bridge-range ufw rule is missing | `sudo docker exec webstack-open-webui-1 curl -s -o /dev/null -w '%{http_code}' http://host.docker.internal:8080/v1/models` |
| A container is LAN-reachable that shouldn't be | It's publishing to `0.0.0.0`. ufw will not save you. | `ss -ltn` |
| Caddy returns 502 | Backend still starting, or Caddyfile points at `127.0.0.1` instead of a compose service name | `sudo docker ps` |
| `nvidia-smi` works, containers see no GPU | Container toolkit or the nvidia runtime in `daemon.json` | `docker run --rm --gpus all nvidia/cuda:12.4.1-base-ubuntu22.04 nvidia-smi -L` |
| Driver/library version mismatch | Userspace packages moved without a reboot | `cat /proc/driver/nvidia/version` |
| llama-swap won't start | Bad model config — a wrong path fails at load, not at validate | `journalctl -u llama-swap -n 50` |
| nvitop shows no process owners | Not running as root; unprivileged it masks `beekeeper` and `llm` processes | `sudo nvitop` |

```bash
ssh robertcowher@lab.local 'sudo docker ps --format "{{.Names}}: {{.Status}}"'
ssh robertcowher@lab.local 'sudo docker compose -f /etc/docker/compose/webstack/docker-compose.yml logs --tail 50'
ssh robertcowher@lab.local 'systemctl status llama-swap beekeeper docker-compose@webstack docker-user-rules'
ssh robertcowher@lab.local 'sudo nvitop -1'

# restart the web stack
ssh robertcowher@lab.local 'sudo systemctl restart docker-compose@webstack'
```

---

### The empty second NIC

This box has two network ports and one cable. `systemd-networkd-wait-online`
waits for **all** managed links by default, and netplan generates a drop-in
whose first `ExecStart` has no `--any` — so it required both links to come up.
The empty port sits at `no-carrier` forever, and the unit burned its full 120s
timeout on every boot.

That is not just slow. `docker.service` and `llama-swap.service` both
`Wants=network-online.target`, which pulls the waiter into the boot;
`remote-fs.target` queues behind it, and `systemd-user-sessions.service` —
which deletes `/run/nologin` — queues behind that. The result was a two-minute
window after every boot where SSH answered but refused every non-root login.
On a headless machine that reads as a lockout.

The `base` role installs a drop-in scoping the wait to `wan_interface` with
`--any` and a 30s cap. Userspace boot went from **2min 6s to 10.6s**, and
`verify.yml` now asserts both the scoping and that `/run/nologin` is absent.

**If you ever plug in the second port**, nothing breaks — `--any` is satisfied
by the first link that comes up.

---

### The box stops dead under load, with nothing in the journal

Traced on 2026-09-26. The journal simply ends — no `Shutting down.`, no `Journal stopped`, no panic.
That looks like a power cut or a memory fault and is neither. The cause is in the Realtek NIC's
transmit path:

```
19:03:54  WARNING: drivers/iommu/dma-iommu.c:828 at __iommu_dma_unmap+0x15b/0x170, CPU#29
            iommu_dma_unmap_phys → dma_unmap_phys → dma_unmap_page_attrs
            rtl8169_unmap_tx_skb [r8169]      <-- here
            rtl8169_poll [r8169] → __napi_poll → net_rx_action
19:04:27  first  IO_PAGE_FAULT  r8169 0000:06:00.1
19:12:10  the same WARNING again
19:15:46  145 faults later, the journal ends mid-line
```

The `WARN` at `dma-iommu.c:828` fires when the kernel is asked to unmap a DMA address the IOMMU has
no mapping for. `r8169` unmapped a TX buffer twice (or unmapped a corrupted one), the driver's TX
ring and the IOMMU's mapping table diverged, and the NIC went on DMA-ing to IOVAs that were no
longer mapped — which is what the `IO_PAGE_FAULT` stream is. Transmit then wedges and the machine
goes with it.

Check for it after any unexplained stop:

```bash
sudo journalctl --no-pager | grep -c 'dma-iommu.c:828'          # the WARN
sudo journalctl --no-pager | grep -c 'rtl8169_unmap_tx_skb'     # names the driver
sudo journalctl --no-pager | grep 'IO_PAGE_FAULT' | tail        # the consequence
```

Note `journalctl -k` implies the **current** boot, so it will report zero for an event that happened
before the last reboot. Drop `-k` to search the persistent journal.

Things that are *not* the cause, checked and ruled out:

- **Not ASPM.** `lspci -vv -s 06:00.1` already reports `LnkCtl: ASPM Disabled`, so the usual
  `pcie_aspm=off` workaround is already in effect.
- **Not memory.** Zero machine checks, and the fault addresses are a fixed repeating set of 15 IOVAs
  rather than the random scatter corruption would produce.
- **Not the GPUs.** Xid 32/31/13 appeared on both cards between 18:59 and 19:05 with a *different
  PID every time*, which is a training script crashing and relaunching, and the first IOMMU fault
  came after them. Coincident, not causal.
- **Not chronic.** Exactly two occurrences, both on that one boot, none across the other eleven. It
  is a race that needs load to hit.

**The fix was to stop using that NIC — done 2026-09-27.** The board has an Intel I211 at `enp5s0`
driven by `igb`, which has none of this, and `/etc/netplan/00-installer-config.yaml` already
configured it with `dhcp4: true`; it had been sitting at `no-carrier / configuring` waiting for a
cable. The original design targeted `enp5s0`, so moving the cable back was a return to the
documented configuration rather than a new one. **The cable now belongs in the Intel port. If it ends
up back in the Realtek, this whole failure mode comes back with it.**

Identify the port before unplugging anything, rather than counting from the case:

```bash
sudo ethtool -p enp5s0 30          # blinks that port's LED for 30s
sudo ethtool enp5s0 | grep -E 'Speed|Link detected'   # must be 1000Mb/s after the move
```

With no cable in it, `enp5s0` advertises only `10baseT/Half 10baseT/Full`, which is not what an I211
should report and looks alarming. It is an unpowered PHY; it negotiated 1000Mb/s full duplex the
moment a cable went in. A port that comes up at 10 or 100 Mbit is a real fault — move back.

What the swap fixed, all of it downstream of `wan_interface: enp5s0` finally matching reality:

- **`wait-online` stopped failing.** It had timed out for 30s on every boot while scoped to the empty
  port. `systemctl is-system-running` went `degraded` → `running`. Note the unit does not retry
  within a boot, so it stays `failed` until either a reboot or
  `systemctl restart systemd-networkd-wait-online.service`.
- **The `DOCKER-USER` DROP rule is in the traffic path again**, where it can actually catch a
  container published on `0.0.0.0` by mistake.
- **The IP went back to `192.168.1.30`.** The lease follows the MAC and the old reservation was still
  held, so the address the original design docs cite is correct again. Nothing in this repo depended
  on that — the inventory addresses `lab.local` on purpose — but a literal IP pinned in
  `/etc/hosts` elsewhere on the LAN was stale while lab sat on `.33`, and is now right again by
  accident rather than by design.

`verify.yml` asserts `wan_interface` against the live default route, so this particular drift cannot
recur silently.

---

### The disk disappears while the box stays up

Traced on 2026-11-08, and a **different fault** from the one above — the NIC swap on 2026-09-27
held, and this was the first stop in the six weeks after it. Full write-up in
`nvme-dropout-2026-11-08.md` at the repo root.

The only NVMe left the bus while training ran. The box stayed up, so this does not look like the
r8169 stop: services answered for a few minutes, then everything touching the disk returned
`Input/output error` — `dmesg` and `uptime` both failed that way over SSH.

```
/sys/class/nvme/nvme0/state      dead          <-- the drive, not the filesystem
/sys/block/nvme0n1/size          0
/proc/mounts  /                  ext4 rw,relatime,emergency_ro
/sys/fs/ext4/dm-0/errors_count   11            first at ext4_journal_check_start
Dirty in /proc/meminfo           ~2.4 GB, not draining
```

Two traps in reading it afterwards:

- **The mount line still says `rw`.** `emergency_ro` in the options is the flag that matters.
- **Those ext4 counters are gone after a reboot.** Writing them back to the superblock needs the
  disk that failed, so `dumpe2fs -h` shows a clean filesystem with no error count and that is *not*
  evidence the errors never happened. Read them from sysfs while it is down or lose them.

Likewise the journal's last entry does **not** date the failure — it is buffered before it is
written. On 2026-11-08 the journal stopped at 20:50:45 and a 167 MB checkpoint committed intact at
20:51:22, four minutes before the first ext4 error. To find the real last moment of life:

```bash
sudo find / -xdev -newermt "<last journal entry>" -printf '%TH:%TM:%.2TS %10s %p\n' | sort | tail
```

What SMART will tell you: **nothing.** It was pristine before and after — 0 media errors, 100%
spare, 9% used. Its 2,443 error-log entries are all one benign `Invalid Field in Command` on the
admin queue, which is the kernel probing a log page this drive does not support. There is also **no
firmware update** for `P9CR40A`; LVFS has none, and the two updates `fwupdmgr` offers are Secure
Boot `dbx`.

Also check for silent truncation. `rsync` reported success and 55 of 197 files in
`/data/datasets/franka-kitchen-v2-clean` were 0 bytes afterwards — its exit code does not prove the
data landed, because the loss was in those undrained dirty pages.

```bash
find <dir> -type f -size 0        # anything written in the last few minutes
```

Causes still open as of 2026-11-08: APST power states, the PCIe link or seating, power delivery
under sustained GPU load, and the drive's controller. No evidence favours any of them. Change one
thing at a time so a fix can be attributed.

---

### Capturing a crash that leaves no log

Both stops above lost the kernel's own account of them, for the same reason: every persistent store
needs the disk. journald could not write; `kdump` was off (`USE_KDUMP=0`) and targets `/var/crash`
anyway; `efi_pstore` only records on a panic, and **nothing panicked** — root is mounted
`errors=continue`, so a dead disk becomes `emergency_ro` rather than a crash.

The `diagnostics` role closes that with **ramoops**, which needs neither the disk nor the network:
it writes the kernel ring buffer into a reserved DRAM region. It is cause-agnostic, so it records a
NIC fault storm or a plain lockup as readily as another dropout.

```bash
cat /proc/cmdline | tr ' ' '\n' | grep -E 'reserve_mem|ramoops'
```

`reserve_mem=24M:4096:oops` names a region and `ramoops.mem_name=oops` finds it by name, so no
physical address is hardcoded. **`ramoops.console_size=8388608` is the load-bearing part** — the
dmesg records are only written on an oops or panic, which is exactly what 2026-11-08 was not.
`console_size` makes ramoops a console and records continuously.

#### ⚠️ Reboot warm, or you destroy the evidence

DRAM keeps its contents across a **reset**, not across a power cut. This reverses the usual advice:

1. Run `sudo /usr/local/sbin/lab-crash-capture` **first**, before touching anything. It is bash
   builtins only on purpose — when root is gone, `grep` and `dmesg` cannot be paged in, and it
   writes to `/run`, which is tmpfs. Read it off the screen or `scp` it; a photo is fine.
2. Reboot **warm** — `reboot -f` or the reset button. **Not** a power-off.
3. Read the capture: `ls /sys/fs/pstore/` then `sudo cat /sys/fs/pstore/console-ramoops-0`.
   `systemd-pstore` moves it to `/var/lib/systemd/pstore/` early in boot, so look there too.
4. Only then power-cycle, if you still want to.

#### It is unproven until this test passes

A green `verify.yml` proves the parameters are on disk and in `grub.cfg`. It does **not** prove
capture works — some firmware scrubs memory during init. Prove it once, on an idle box with nothing
training:

```bash
sudo sync
sudo bash -c 'echo c > /proc/sysrq-trigger'    # deliberate panic; the box dies instantly
# after it comes back up:
ls /sys/fs/pstore/ /var/lib/systemd/pstore/*
```

A file there means ramoops survives a reset on this board. An empty `/sys/fs/pstore` means it does
not, and the fallback is a log device independent of the NVMe — both SATA ports are empty
(`ata1`/`ata2` link down), so a small SSD or even a USB stick with its own filesystem would do, and
unlike ramoops it survives a power-off.

`netconsole` was considered and rejected as the primary: it is UDP with no retransmit, needs a
listener process up on the desktop at the moment of failure, and on 2026-09-26 the implicated device
*was* the NIC. Useful as a supplement, not as the thing you rely on.

---

### It happened again, and the log was already gone

**2026-11-09.** The same fault, a second time. Read this before trusting any capture plumbing.

The box was rebooted at 21:06 on 11-08 to recover from the first dropout. **It died again at
22:16:15.** Nobody noticed for nineteen hours, because from the outside the box looks fine: ssh
answers, services are "running", `uptime` works. Only the disk is gone.

**The correlation is with training time, not uptime** (this is the other instance's finding in
`nvme-dropout-2026-11-08.md`, and it is better supported than reading it as "70 minutes after a
reboot"):

| | run started | drive died | elapsed |
|---|---|---|---|
| Run 31 | 19:41 | ~20:55 | ~74 min |
| Run 33 | 21:10 | 22:16 | ~66 min |

Two points are not a pattern, but both landed about an hour into sustained GPU load, and the
second had no rsync or large copy running at all — so a big write is **not** needed to trigger it.
That points at heat or power delivery under load, and it is why the watcher now carries its own
thermal history. Do not start a long training run until one of the experiments below has said
something: at this rate lab cannot hold an overnight queue.

**The evidence had already destroyed itself.** With root read-only, `systemd-journald` retries the
write it cannot make roughly once a second and logs each failure to the kernel ring buffer:

```
systemd-journald[893]: Failed to write entry to /var/log/journal/.../system.journal
(21 items, 707 bytes) despite vacuuming, ignoring: Read-only file system
```

About a megabyte an hour. The ring buffer held **twenty minutes**. The fault at 22:16 was long
evicted by the time anyone looked, and **ramoops would have lost it too** — an 8 MB console ring
recycles in about two and a half hours at that rate. Capacity was never the problem. Latency was.
Anything that waits for a human loses this race.

That is why `lab-crash-watch` exists and why it is a resident loop rather than a timer: by the time
the disk is gone, nothing new can be paged in. On 11-09 even `pgrep` returned `Input/output error`,
and its failure made a shell `if` take the wrong branch and report "no drain running" when the
process was very much running. **Once root is dead, a non-zero exit means "the binary could not
load", not "the answer is no".** Prefer `/proc` and bash builtins, and distrust any check that
shelled out.

#### What the second event added

| Observation | Reading |
|---|---|
| `aer_dev_correctable/fatal/nonfatal` all zero | No PCIe error was ever signalled |
| `01:00.0` `current_link_width=63`, speed `Unknown` | All-ones: the endpoint is not answering config reads |
| Parent `00:01.1` still 16 GT/s ×4 | The root port is healthy; the device behind it is not |
| `l1_aspm`, `l1_1_aspm`, `l1_1_pcipm` all `0` | **ASPM is ruled out** |
| `nvme_core.default_ps_max_latency_us=100000` | APST is enabled and is now the leading suspect |
| ext4 `errors_count=17`, first == last == 22:16:15 | All seventeen errors inside one second |

A device that stops answering, with no error signalled, on a link that is still up and has ASPM
off, is the signature of **a drive that entered a deep idle power state and never came back**.

#### Two competing hypotheses

**Heat or power under sustained GPU load** — favoured by the timing above. The M.2 slot sits near
the 3090 and both failures came about an hour into a run. `lab-crash-watch` samples every NVMe
hwmon sensor every 5 seconds and keeps the last hour in RAM, so the next snapshot answers "did the
drive get hot before it went" without needing a second machine to log to.

**APST** — favoured by the electrical evidence: no AER, no error signalled, link up, ASPM off.
Tested below. The two are not exclusive, and both experiments can run at once.

#### The APST experiment

`diag_nvme_apst_max_latency_us: 0` in `hosts/lab/vars.yml` adds
`nvme_core.default_ps_max_latency_us=0` to the kernel command line, which disables APST entirely.
It is one variable and it is reversible — put it back to `100000`.

It is a **test, not a fix**. Read the result honestly:

- **A training run lasts materially longer than ~70 minutes** → evidence for APST, not proof.
  Keep watching.
- **Dropout at about the same point anyway** → APST is eliminated. Read the thermal history in
  `/run/lab-crash-watch.txt`: a climb before the fault implicates heat, a flat trace leaves the
  drive itself, the M.2 slot, or power delivery. At that point stop testing and replace the drive.

#### ⚠️ A warm reboot may not bring the drive back

On 11-09 `systemctl reboot` took the box down in under five seconds and it did **not** return —
no ping, no ARP, thirteen minutes in. A NVMe that has dropped off the bus frequently needs power
actually removed before it re-initialises. Budget for a physical power cycle, and remember lab is
headless: if it comes up without a root filesystem it will sit somewhere you cannot see.

This cuts against the ramoops advice above, and the ramoops advice still wins **when the box is
reachable**: capture first, warm reset, read `/sys/fs/pstore`, and only then pull power. But if a
warm reset leaves it dark, pull power — a drive that will not initialise is worth more than a
ring buffer.

#### The ramoops setup was dead for a day and every check was green

Worth reading before trusting any instrumentation in this repo.

`pstore` accepts **one** backend and the first to register wins. On the 11-09 boot:

```
[    4.810378] pstore: Registered efi_pstore as persistent store backend
[    4.812093] pstore: backend 'efi_pstore' already in use: ignoring 'ramoops'
[    4.812095] ramoops: registering with pstore failed
[    4.812232] ramoops ramoops: probe with driver ramoops failed with error -16
```

`efi_pstore` beat ramoops by 1.7 ms. The grub parameters were correct, `update-grub` had run, the
module was loaded, the 24 MB was reserved — and ramoops would have recorded **nothing**, forever.
The fix is `pstore.backend=ramoops` on the kernel command line, which costs nothing: `efi_pstore`
only records on a panic, and these faults do not panic.

Check the kernel's verdict, never the configuration:

```bash
cat /sys/module/pstore/parameters/backend    # must say: ramoops
sudo dmesg | grep -iE 'ramoops|pstore'       # must say: Registered ramoops as ...
```

Prefer the sysfs file. A dmesg string can be evicted from the ring buffer by a message storm hours
later, and this box produces exactly such a storm when root goes read-only.

#### Two ways an assertion can silently not exist

Both of these were live in this repo and both hid the failure above.

**Gated on a condition that was never true.** The ramoops runtime check was `when:
diag_ramoops_armed | bool`, and nothing was armed until 11-09. It referenced `diag_kmsg`, a
variable no task ever registered. It sat there looking like coverage for a day, and the first time
it ran it errored rather than reported. **A green run tells you nothing about assertions that were
skipped.** Read the `skipped=` count in the recap, not just `failed=`.

**Missing its tag.** Its replacement had no `tags: [diagnostics]`, so `--tags diagnostics`
filtered it out and the run reported `failed=0` with the backend still wrong. An untagged task in a
tagged play does not fail — it disappears. Every task in `hosts/lab/verify.yml` must carry a tag;
this one-liner finds any that do not:

```bash
python3 -c "
import yaml
for p in yaml.safe_load(open('hosts/lab/verify.yml')):
    if p.get('hosts') == 'lab':
        print([t.get('name') for t in p.get('tasks', []) if 'tags' not in t])"
```

#### What ramoops can and cannot capture here

Proven on 2026-11-09, and the limit matters more than the capability.

**It captures a panic.** `echo c > /proc/sysrq-trigger` produced a 110 KB `dmesg-ramoops-0` with
the full call trace, harvested by `systemd-pstore` into `/var/lib/systemd/pstore/`. The chain
works end to end across a warm reboot on this board.

**It will NOT capture the NVMe dropout.** ramoops writes dmesg records on an **oops or panic
only**, and the dropout does neither: root is mounted `errors=continue`, so a dead disk becomes
`emergency_ro` and the kernel carries on. The continuous-logging mode that would cover it does not
exist on this kernel — Ubuntu builds without `CONFIG_PSTORE_CONSOLE`:

```bash
grep -E '^CONFIG_PSTORE' /boot/config-$(uname -r)   # no CONFIG_PSTORE_CONSOLE
cat /proc/consoles                                  # tty0 only -- no pstore
```

`ramoops.console_size` is accepted silently, reserves the memory, and registers nothing. It was set
to 8 MB for a day on the belief that it was the load-bearing setting. It is now `0`.

So: **`lab-crash-watch` is the thing that covers the actual fault**, and ramoops is the backup for a
real panic or lockup. Do not reverse those in your head.

#### Proving ramoops actually captures

Configuration being right is not evidence, as above. The test is a deliberate panic, and it needs
two runtime changes first — **neither persists across a reboot**:

```bash
cat /proc/sys/kernel/sysrq     # 176 on this box: lacks bit 8, so `echo c` is IGNORED
cat /proc/sys/kernel/panic     # 0 on this box: the panic HANGS and needs the power button

sudo bash -c 'echo 10 > /proc/sys/kernel/panic'   # auto-reboot, and warm, so ramoops survives
sudo bash -c 'echo 1  > /proc/sys/kernel/sysrq'
sudo bash -c 'echo c  > /proc/sysrq-trigger'      # panics immediately
```

Then after it comes back: `sudo ls /sys/fs/pstore/`. A `dmesg-ramoops-0` there is proof. Do this on
an idle box with no training running, and note `panic=0` means a **real** panic would hang lab
until someone presses the button.

#### 2026-11-09 18:21: the first captured dropout, and what it settles

`lab-crash-watch` caught it 2 seconds after the kernel gave up. Raw capture:
`docs/nvme-dropout-3-captured-2026-11-09.txt`. The kernel's own words:

```
[1563.149] nvme nvme0: controller is down; will reset: CSTS=0x3, PCI_STATUS=0x10
[1563.161] nvme0n1: I/O Cmd(0x2) @ LBA 487261952, 8 blocks, I/O Error (sct 0x3 / sc 0x71)
[1691.177] nvme nvme0: Device not ready; aborting reset, CSTS=0x3
[1691.347] nvme nvme0: Disabling device after reset failure: -19
```

Read the registers, because they are the whole answer:

- **`CSTS=0x3`** is `RDY|CFS`. Bit 1 is **Controller Fatal Status** — the controller reporting its
  *own* internal fatal error. The drive killed itself.
- **`PCI_STATUS=0x10`** is only the capabilities-list bit. **None** of the error bits are set: no
  parity error, no target or master abort, no SERR. **The PCIe bus was clean.**
- The kernel then spent **128 seconds** trying to reset it. It never came back ready.

**What this eliminates:**

| Theory | Verdict |
|---|---|
| Motherboard M.2 slot / traces / regulator | **Out.** The bus was clean and the device answered register reads at fault time. |
| CPU PCIe root complex | **Out**, same evidence. |
| Thermal | **Out.** Captured trace: 61 °C flat, peak 71 °C, against the drive's own 84.8 °C warning point. |
| APST | **Out.** Disabled on this run; the drive died *sooner* — 16 min in, versus ~66 and ~74. |
| Mains / circuit | **Out.** Dedicated 240 V line. |
| RAM | **Out.** Same sticks ran clean on the previous Intel platform. |

⚠️ **Correct an earlier reading.** Previous events showed the endpoint answering config reads with
all-ones (`current_link_width=63`, speed `Unknown`), which was taken as evidence the device had
fallen off the bus and pointed at the board. It is the opposite: that is a **consequence** of
`Disabling device after reset failure` — once the kernel unbinds the device, reads return all-ones.
The fault is upstream of it. A board/link theory was built on an artifact of the kernel giving up.

**What is left is the drive's controller**, and the log already names the mechanism to suspect:

```
nvme nvme0: missing or invalid SUBNQN field.
nvme nvme0: allocated 32 MiB host memory buffer (1 segment).
nvme nvme0: Ignoring bogus Namespace Identifiers
```

This is a **DRAM-less** drive running a **Host Memory Buffer**, on firmware that already shows two
quirks the kernel has to work around. HMB bugs are a known cause of controller fatal errors on
DRAM-less drives. And the time-to-failure under load is **variable** — 16, 66, 74 minutes — which
fits a firmware bug tripped by a particular I/O pattern, not anything cumulative like heat.

**The experiment:** `nvme.max_host_mem_size_mb=0` (`diag_nvme_hmb_max_mb`) disables HMB. Reversible;
128 is the default. If the drive still dies with HMB off, the controller is simply failing — replace
it, and note that a DRAM-less QLC drive holding root *and* `/data` on a training box is the wrong
part for the job regardless of this bug.

**One early-warning signal, for free:** the thermal trace stops at 18:20:36 but the kernel did not
log CFS until 18:21:18. Temperature comes from an admin command, so **the controller stopped
answering admin commands ~37 seconds before the driver declared it dead.** A watcher that notices
hwmon reads failing has a ~37 s head start on the fault.

#### The GPUs are doing it too, and that reframes everything

**2026-11-09, same boot, after HMB was disabled.** The NVMe survived 75 minutes of continuous 3090
load — clearing the 16, 66 and 74-minute marks where the three previous runs died. But a *different*
run on the same box died at 31 minutes with:

```
torch.AcceleratorError: CUDA error: unspecified launch failure
Returning 719 (CUDA_ERROR_LAUNCH_FAILED) from cuMemcpyDtoHAsync_v2
```

and the kernel log explains why:

```
NVRM: Xid (PCI:0000:04:00): 32  x2      18:57:52   RTX 3060
NVRM: Xid (PCI:0000:04:00): 69           18:58:15   RTX 3060
NVRM: Xid (PCI:0000:04:00): 32  x2      19:03:32   RTX 3060
NVRM: Xid (PCI:0000:0a:00): 32  x2      19:03:49   RTX 3090
                                        19:03:52   the run dies
```

**Xid 32 is "invalid or corrupted push buffer stream."** The push buffer is a command stream the
driver writes into **system RAM** and the GPU DMAs out of. Two *different* GPUs, on two *different*
PCIe paths — `04:00` behind the chipset, `0a:00` behind CPU root port `00:03.1` — both reading
corrupted command streams within six minutes. That is not two independent GPU faults.

**And the NVMe's Host Memory Buffer is also a system-RAM structure a device DMAs from.** Three
devices, one mechanism. The common factor is system memory or the path to it.

Note what disabling HMB therefore actually did: it removed the *drive's* dependency on a RAM-resident
structure. **That protects the drive whether or not the drive was ever at fault.** A clean run with
HMB off is not evidence that the controller was the root cause — it is equally consistent with bad
memory. Do not read the 75-minute run as a diagnosis.

#### The memory is out of spec on this platform

```
DIMM_A1  32GB  CMK64GX4M2E3200C16  Rank 2  3200 MT/s
DIMM_A2  16GB  CMK32GX4M2D3600C18  Rank 2  3200 MT/s
DIMM_B1  32GB  CMK64GX4M2E3200C16  Rank 2  3200 MT/s
DIMM_B2  16GB  CMK32GX4M2D3600C18  Rank 2  3200 MT/s
```

**Four dual-rank DIMMs. Zen 3 rates that topology at 2667 MT/s.** 533 MT/s over spec, in the most
demanding memory arrangement AM4 supports.

⚠️ **A reasoning trap that cost most of a day.** These parts came off a stable Intel 12700f build,
and that was used to *demote* the RAM hypothesis. It is not evidence. Intel's memory controller runs
four DIMMs at 3200 routinely; AMD's frequently will not. **The memory controller is exactly what
changed between the platforms**, so stability on the old one says nothing about this one. Provenance
evidence is only as good as the part of the system it holds constant.

**`memtest86+` may pass anyway.** Corruption of DMA structures under mixed CPU+GPU+device traffic
often does not reproduce under memtest's access patterns. A clean pass is **not** exoneration here —
only a failure is informative. It is installed now (`apt install memtest86+`, a GRUB menu entry, and
a monitor to read it — lab is headless).

**Buying one more matched kit does not fix this.** 4 x 32GB of a single SKU is still four dual-rank
DIMMs, still rated 2667. For 3200 the board needs only **two** DIMMs. It is 128GB at 2667, or 64GB
at 3200 — not both.

Could also be the used 5950X's memory controller or IO die rather than the DIMMs. Setting 2667 tests
the combination, which is the right first move either way.

**How to tell if it worked:** the Xid errors are the discriminator. Nothing done on 2026-11-09 —
HMB, APST, pstore — could affect them. If they stop after 2667, that is the answer.

#### `/data` is now backed up

Two deaths in twenty hours on a single drive with no backup, and the first one silently truncated
55 of 197 files that `rsync` had reported as copied successfully. That is what prompted
`roles/backup`: restic, nightly at 23:00, to a separate SATA disk mounted at `/backups`, with a
weekly read-back check. See [Backups are local only](#-backups-are-local-only) for what it does
and does not cover.

---

### tmux: "missing or unsuitable terminal: xterm-ghostty"

`ssh` forwards `TERM` verbatim, so a session opened from Ghostty arrives on lab
as `TERM=xterm-ghostty`. Ubuntu's `ncurses-term` carries that terminal under the
bare name `ghostty` and ships **no `xterm-ghostty` alias**, so the lookup failed
and `tmux` refused to start. `less`, `vim` and anything else using terminfo
degraded quietly at the same time.

The `tools` role vendors Ghostty's own entry
(`roles/tools/files/terminfo/xterm-ghostty.terminfo`) and compiles it with
`tic -x -o /etc/terminfo`. **`/etc/terminfo`, not `/usr/share/terminfo`** — the
latter is dpkg-owned, so an entry compiled there survives exactly until the next
`ncurses` upgrade. Debian builds ncurses with
`TERMINFO_DIRS=/etc/terminfo:/lib/terminfo:/usr/share/terminfo`, so `/etc` is
both writable and searched first. (`/usr/local/share/terminfo` is not on that
path at all — installing there looks right and does nothing.)

Check it:

```bash
ssh robertcowher@lab.local 'TERM=xterm-ghostty tput longname'   # -> Ghostty
```

**For any other terminal**, the fix is the same shape: regenerate the source on
a machine running it and add three tasks to `roles/tools/tasks/main.yml`.

```bash
infocmp -x xterm-ghostty > roles/tools/files/terminfo/xterm-ghostty.terminfo
```

`-x` matters — the extended capabilities are where truecolor (`Tc`, `Su`) lives,
and `verify.yml` asserts they survived.

> Note what the verify does **not** do: `tmux new-session -d` exits 0 on a host
> with no entry at all, because the lookup only happens when a client attaches
> to a tty. A tmux-based check would have passed for the entire outage. The
> assertion resolves the terminfo name instead, and confirms the compiled file
> is in `/etc/terminfo`.

---

## Sensors and memory faults

### What `sensors` reports — and what it does not

`sensors` reads what the kernel's `asus_ec_sensors` driver pulls out of the board's embedded
controller: chipset, CPU, motherboard, T_Sensor and VRM temperatures, chipset fan RPM, CPU core
voltage and CPU current. `k10temp` adds the CPU die sensors and `nvme` the SSD.

Two readings look broken and are not:

- `T_Sensor: -40.0°C` — the board's optional thermistor header, with nothing plugged into it.
- `CPU: 0.00 A` and `CPU Core: 199.00 mV` — the EC exposes these registers, this BIOS doesn't
  populate them meaningfully. Use the temperatures, ignore the electrical readings.

**There is no DRAM voltage reading, and no Linux driver will give you one on this board.** Recorded
with the evidence so it doesn't get re-litigated:

- `asus_wmi_sensors` loads but registers no hwmon device — its `asus` node has a `name` and nothing
  else. That driver covers specific ROG X470/X570 boards; Pro WS X570-ACE is not one of them.
- `asus_ec_sensors` does register, reporting `board has 8 EC sensors that span 10 registers`. None
  of the eight is a DRAM rail.
- `nct6775` would reach the Nuvoton Super I/O, which *does* have a DIMM voltage input — but ACPI
  owns those I/O ports and the driver needs `acpi_enforce_resources=lax` to take them. Don't. Two
  drivers racing the embedded controller on a machine reachable only over SSH is how you get a hang
  with no console to watch it happen.
- `dmidecode -t 17` prints `Configured Voltage: 1.2 V`, and that is **not** a live measurement.
  Minimum, Maximum and Configured all read 1.2 V, which is the JEDEC nominal copied out of SPD. It
  would say 1.2 V whether or not XMP is enabled.

Settling 1.2 V vs 1.35 V requires the BIOS. Nothing on the running system knows the answer.

### Has there been a memory fault?

```bash
sudo ras-mc-ctl --errors
```

This is the persistent record, and persistence is the whole point: `dmesg` covers the current boot
only and lab powers off every night, so a machine check on Tuesday is gone by Wednesday morning.
`rasdaemon` subscribes to the kernel's MCE tracepoints and writes to sqlite under
`/var/lib/rasdaemon`. A clean machine reports `No Memory errors.` and `No MCE errors.` Ignore the
`SIGNAL events` table — rasdaemon records ordinary `SIGCHLD`s there and it is not a fault log.

**Know what this cannot see.** The DIMMs are non-ECC, and that is not a gap in the tooling, it is a
property of the hardware:

- There are **no correctable-error counters at all**. `modprobe amd64_edac` returns
  `No such device`, nothing registers under `/sys/devices/system/edac/mc`, and `edac-utils` is
  deliberately not installed because it would report nothing forever — a tool that always says
  "clean" is worse than no tool. A quietly flipped bit in non-ECC RAM is undetectable by
  construction; nothing in the machine is checking.
- What rasdaemon *can* catch is a fault severe enough to raise a machine check, plus PCIe AER and
  disk errors. Empty output means "nothing failed loudly," not "the RAM is good."

Cross-check the journal, which is persistent (`/var/log/journal`) and spans many boots:

```bash
sudo journalctl -k --no-pager | grep -iE "mce|hardware error|correctable|oops|panic|BUG:"
journalctl --list-boots    # a boot that ended well before 00:00 is the tell
```

Every normal boot ends at the nightly poweroff, so an entry ending at an odd hour is an unplanned
stop worth reading the tail of.

### Test the RAM without rebooting

Both tools test only memory the kernel will hand them, so neither covers RAM already allocated.
Size them against `free -g`, not against the installed 96 GB.

```bash
sudo memtester 8G 1                      # targeted bit patterns over a fixed allocation
sudo stressapptest -M 8192 -s 300 -W     # concurrent threads; better at finding a marginal DIMM
```

Check nothing is training first — a large run competes with Beekeeper for RAM. Neither tool opens a
login session, so neither vetoes the overnight shutdown on its own; start a long run with tonight's
shutdown skipped (see [Skip tonight](#skip-tonight)).

`memtest86+` is the only thing that tests *all* of RAM, and it is **not installed**, because it
cannot be used here: it runs as a bootloader payload, needs a GRUB menu selection and a monitor to
read the results, and lab is headless. Attach a display and install it ad hoc if it ever comes to
that.

### Suspect the configuration before the chips

`sudo dmidecode -t 17` shows four populated slots running two different kits:

| Slots | Part number | Kit |
|---|---|---|
| DIMM_A1, DIMM_B1 | `CMK64GX4M2E3200C16` | 2 × 32 GB, DDR4-3200 CL16 |
| DIMM_A2, DIMM_B2 | `CMK32GX4M2D3600C18` | 2 × 16 GB, DDR4-3600 CL18 |

96 GB total, all four dual-rank, everything running at 3200 MT/s with the 3600 kit downclocked to
match. ⚠️ **The derating table below is UNVERIFIED — treat it as community lore, not as AMD spec.**
Re-checked on 2026-11-09: the only figure traceable to AMD for Ryzen 5000 is **DDR4-3200 as the
supported speed, with no per-population derating published**. The 2933/2667 pattern is repeated
widely in enthusiast sources, but the only primary-looking source found was a Zen 1-era table with
much lower numbers (1866/2133/2400/2667). This table entered the repo uncited in `a696ed2` and was
then repeated as fact — including the claim that this box ran "533 MT/s over spec", which is
probably wrong, since 3200 may simply *be* in spec.

| Population | Commonly cited ceiling (UNVERIFIED) |
|---|---|
| 2 DIMMs, single-rank | 3200 MT/s |
| 2 DIMMs, dual-rank | 3200 MT/s |
| 4 DIMMs, single-rank | 2933 MT/s |
| **4 DIMMs, dual-rank (what's installed)** | **2667 MT/s** |

**What survives the correction is the direction, not the number.** Four dual-rank DIMMs is the
hardest configuration the AM4 controller faces — eight ranks across two channels — and it is
demonstrably harder at 3200 than at 2666. So lowering the clock is a legitimate way to buy
stability margin. It is NOT "returning to spec", and should not be described that way.

Two kits that were never validated against each other remains a real and separate concern.

**Matching kits does not raise the clock ceiling.** The constraint is DIMM count and rank. 4 x 32GB
of a single SKU is still four dual-rank DIMMs. The only way to a genuinely higher clock is **two**
DIMMs: 2 x 32GB runs 3200 comfortably and often 3600 with tuning, which is also where Zen 3 wants
to be, because FCLK should sit at half the memory clock (1:1) and most Zen 3 chips top out near
FCLK 1800-1900. So the real choice is **128GB at a conservative clock, or 64GB fast** -- not both.
For a GPU-bound training box the bandwidth difference is expected to be small.

**Do not size memory from `sar` alone.** `sar` samples every 10 minutes
(`sysstat-collect.timer`, `OnCalendar=*:00/10`) on a host that reboots daily, so a training run that
allocates tens of GB for a few minutes does not appear in it at all. Reading it as a ceiling
understates real demand — a week of samples showed ~17 GB peak while `Committed_AS` in the same
window reached 31 GB. For a real number, sample at seconds:

```bash
# peak memory across a run, 5s resolution
while true; do awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^Committed_AS:/{c=$2}
  END{printf "%s used=%.1fG committed=%.1fG\n", strftime("%H:%M:%S"), (t-a)/1048576, c/1048576}' \
  /proc/meminfo; sleep 5; done
```

**The one free improvement is the clock, not the sticks.** Lowering it costs nothing and is the
only change that reduces risk without buying anything — but see the correction above: this buys
margin on a hard topology, it is not a return to a documented limit. Done on 2026-11-09: set to
**2666 MT/s** (the BIOS offers 2666, not 2667; they are the same 2666.67 MT/s rounded differently). Capacity is the
binding constraint on everything else — see the gap below for what the options actually cost.

---

## Handle with care

Five operations can take the machine away from you. Each is guarded — the guards are the point, don't remove them.

**`ufw enable`** — Port 22 is allowed by a task that runs *before* the enable task. Reordering them disconnects you from a headless machine permanently. New rules go above the enable.

**Anything under `/etc/sudoers.d`** — A parse error breaks `sudo` for **every** user, including yours, and the playbook has no other route to root. Every sudoers file installs with `validate: /usr/sbin/visudo -cf %s`, which refuses to write a file that doesn't parse. Never drop that. *(It has already earned its keep once: it caught a wildcard the local sudo rejects.)*

**The LVM extend** — Growing a mounted ext4 filesystem is routine and one-way. Already run; root fills the volume group and `VFree` is 0, so the task is now a no-op. The restic backup covers `/data` and `/etc` but not the OS, so a bad extend still means a rebuild, followed by a restore.

**`sshd_config`** — Installed with `validate: /usr/sbin/sshd -t -f %s`, and the handler *reloads* rather than restarts so existing sessions survive. After any change, open a genuinely new connection before trusting it — an existing multiplexed session will happily mask a broken config:
```bash
ssh -o ControlPath=none robertcowher@lab.local true
```

Password logins are **on** (`PasswordAuthentication yes` in `roles/base/tasks/main.yml`), so a device with no key on it can still get in. `PermitRootLogin` stays `no`. Two things about this are easy to get wrong:

- **Drop-in order decides the winner, not the file you edited.** `Include /etc/ssh/sshd_config.d/*.conf` reads in lexicographic order and sshd keeps the **first** value it sees for a keyword. Ours is `10-lab.conf`; cloud-init ships `50-cloud-init.conf` with its own `PasswordAuthentication`. Renumbering ours above 50 silently hands the setting to cloud-init. Ask sshd what it actually resolved rather than reading a file:
  ```bash
  ssh robertcowher@lab.local 'sudo sshd -T | grep -E "^(passwordauthentication|permitrootlogin)"'
  ```
- **The flag and the account have to agree.** `PasswordAuthentication yes` on an account whose password is locked or unset looks enabled and refuses every login. `passwd -S robertcowher` must report `P` in the second field (`L` = locked, `NP` = none). The verify play asserts both the effective flag and the account state, for exactly this reason.

**Driver packages** — Dry-run apt before installing anything `nvidia-*`. A userspace/kernel-module mismatch breaks every GPU workload until reboot.

---

## Known gaps

### 🟡 bobgpt and gemma both want the 3060, and bobgpt's appetite grew

`gemma-4-12b` is llama-swap's resident-lane model, pinned to `device=0`, where
a Q4 12B at 32k context wants most of a 12 GB card. bobgpt is on the same card
and its footprint is not fixed: it was **1530 MiB** shortly after deployment
and **5906 MiB** a few hours later, because it lazily loads a checkpoint per
model id and holds up to `BOBGPT_MAX_LOADED` of them.

So the original "0.7 GB will fit alongside" assessment is stale, and gemma may
now fail to load while bobgpt is warm. Nothing detects this: llama-swap would
report a failed model load, and the symptom is a model missing from the Open
WebUI dropdown rather than an error anyone sees.

Not yet hit, so not yet fixed. The levers, cheapest first: lower
`bobgpt_max_loaded` (currently 2); move `bobgpt_device` to `cuda:1`, accepting
contention with training instead; or move gemma off the 3060. Stopping bobgpt
when not in use also works and costs nothing, which is part of why it is not
enabled at boot.

### 🟠 Backups are local only

`roles/backup` runs restic nightly at 23:00 (`lab-backup.timer`) into `/backups/local`, on a 1TB SATA disk that is separate from the NVMe. `lab-backup-check.timer` reads a 5% sample of the repository back every Sunday at 22:00. Retention is 7 daily, 4 weekly, and 6 monthly snapshots. The fixed UIDs mean a restore comes back with correct ownership.

```bash
systemctl list-timers 'lab-backup*'
journalctl -u lab-backup -n 50
sudo RESTIC_REPOSITORY=/backups/local RESTIC_PASSWORD_FILE=/etc/restic/local-password restic snapshots
```

What it covers: `/data`, `/etc`, and `/home/beekeeper/beekeeper/projects`.

What it does not:

- **`/data/models`** is excluded on purpose, because every model records its `hf_repo` and can be downloaded again.
- **Beekeeper's run history, `data/beekeeper.db`,** sits in the checkout outside `projects/`, so it is not backed up. Neither are `.secret_key` or `config.properties`.
- **SonarQube's PostgreSQL** lives in `/var/lib/postgresql`. See [What a rebuild does not restore](#what-a-rebuild-does-not-restore).
- **Nothing leaves the machine.** The backup disk shares the box, its PSU, and its power circuit, so a fire, theft, or electrical fault takes both copies.

### 🟠 Beekeeper's sudo grant is wider than intended

Beekeeper is deployed and running. But `setup.sh` installs its unit with `sudo cp "$(mktemp)" …`, and this `sudo` rejects wildcards in command arguments, so the grant could not be scoped to a source path — it is an unrestricted `/usr/bin/cp`. The ceiling is unchanged in kind (anyone who can write a systemd unit can already run code as root) but the path is wider than it should be.

Fix is upstream and small — have `setup.sh` write the unit with:
```bash
sudo tee "$SERVICE_FILE" < "$TEMP_SERVICE"
```
which leaves a fixed argument sudoers can name exactly.

### 🟠 Beekeeper's state lives inside its checkout

`data/beekeeper.db`, `projects/`, `.secret_key` and `config.properties` all sit in the git working tree, which `deploy.sh` subjects to `git reset --hard` and `rm -rf venv`. It survives only because those paths are gitignored — a stray `git clean -xdf` destroys the training history.

### 🟠 `deploy.sh` targets the wrong path

It points at `/home/bobcowher/beekeeper`; this host installs to `/home/beekeeper/beekeeper`. Reconcile before relying on it.

### 🟡 Inference and training contend for VRAM with no arbiter

llama-swap arbitrates its own models against each other and knows nothing about training jobs;
training jobs know nothing about it. Nothing coordinates the two — the manual path is
[Freeing the GPU for a training run](#freeing-the-gpu-for-a-training-run).

**This is smaller than it was.** Two things now blunt it without any coordination between the
systems. The always-on family model is pinned to the 3060, so the thing most likely to be resident
never touches the training card at all. And `--fit` sizes a model to whatever VRAM is *free* at
load time, so a big model started while training is running takes what is left and spills the rest
to CPU rather than failing — measured at 34 tok/s against a job holding 18 GB, with the job
untouched. What remains unhandled is the reverse order: a training run that starts **after** a
model is already resident still gets `CUDA_ERROR_OUT_OF_MEMORY`, because CUDA will not preempt.

Automating it was considered and **deliberately deferred**. The obvious trigger, a Beekeeper
job-start hook, would push a lab-specific VRAM policy into a public project that every other user
would inherit; and "always unload before training" is not always the wanted behavior, since running
a model and a training job side by side is sometimes the point. Revisit if a real run is ever lost
to this. If it is automated, it belongs in a local job-launch wrapper, not upstream in Beekeeper.

### 🟡 Nothing rate-limits SSH password attempts

Password logins are enabled and `fail2ban` is not installed, so there is no lockout after repeated
failures. The exposure is bounded rather than absent: port 22 is scoped to `192.168.1.0/24` by ufw
and nothing is forwarded from the internet, so an attacker has to already be on the LAN, and root
cannot be logged into at all. Worth fixing if lab is ever reachable from outside the LAN — which,
per the gap below, is the shape a Tailscale rollout would take.

### 🟡 Memory is non-ECC, and two mismatched kits fill all four slots

Nothing detects a silently flipped bit: non-ECC DIMMs mean no correctable-error counters exist to
read, so `rasdaemon` only ever sees a fault big enough to raise a machine check. `dmidecode -t 16`
confirms it — `Error Correction Type: None`. On top of that the 96 GB is two different Corsair kits
(a 3200 CL16 pair and a 3600 CL18 pair) filling all four dual-rank slots, which caps the rated
memory ceiling at 2667 MT/s while the board runs 3200. No errors have been recorded to date.

**ECC would fix the visibility half, and it is priced out.** This is a Pro WS board with a
Ryzen 9 5950X, so ECC UDIMM works, and with it `amd64_edac` would load, a controller would appear
under `/sys/devices/system/edac/mc`, and correctable-error counters would finally exist. But DDR4 is
end-of-life and prices have spiked: **a single 32 GB DDR4 ECC UDIMM is ~$270 as of 2026-09**, so
128 GB of ECC is ~$1080. That is not proportionate to the risk, and 64 GB of ECC is not enough
capacity to be an option. Costs actually quoted for 128 GB:

| Option | Cost | Trade |
|---|---|---|
| Two more sticks of `CMK64GX4M2E3200C16` | ~$300 | 4 × identical SKU, non-ECC |
| Matched 4 × 32 GB kit, used market | ~$700 | Validated as a set, non-ECC |
| 4 × 32 GB ECC UDIMM | ~$1080 | Error counters exist |

**The ~$300 route is the right buy**, and the reason is not that it is cheapest: the crash that
prompted this investigation was traced to the `r8169` driver, not to memory, so there is no evidence
worth $700–1080 chasing. Four sticks of one SKU removes the real defect in the current
configuration, which is two kits with *different rated timings* (3200 CL16 against 3600 CL18) that
the board has to find common settings for. Buy them as a single 2 × 32 GB kit rather than two loose
sticks so the new pair is at least matched to each other, and set 2667 in the BIOS once all four are
in.

Until ECC is affordable, the substitute for error counters is `rasdaemon` plus watching for the
signatures in [When it breaks](#when-it-breaks) — that is detection after the fact, not prevention,
and the distinction is the gap. Revisit ECC if DDR4 prices fall or the platform changes.

See [Sensors and memory faults](#sensors-and-memory-faults).

### 🟡 Tailscale, TLS, and real hostnames

Excluded from this iteration. A tunnel egresses *from* the box, so it needs no inbound firewall change — the LAN-only default-deny stays correct. Real hostnames and TLS behind Caddy additionally require subpath support in Beekeeper, which belongs in that repo.
