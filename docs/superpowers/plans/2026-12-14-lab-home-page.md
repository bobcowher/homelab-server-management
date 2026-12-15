# lab home page Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `http://lab.local/` becomes a home page of service tiles with live status dots, and chat moves to `http://lab.local:8000/`.

**Architecture:** Ansible renders one static HTML page from two lists in `hosts/lab/vars.yml`. The existing Caddy container serves it at `/` and serves Open WebUI from a second site on `:8000`. Tests are `verify.yml` assertions, written before the change and run against lab. The repo has no other test harness, and these assertions are how every role here is tested.

**Tech Stack:** Ansible, Jinja2, Caddy 2 (`caddy:2-alpine`), plain HTML/CSS/JS with inline SVG and no libraries, iptables DOCKER-USER.

**Spec:** `docs/superpowers/specs/2026-12-14-lab-home-page-design.md`

## Global Constraints

- Chat at `http://lab.local:8000/`, served by Caddy. Not `:3000`, which stays loopback-only and remains the "must fail to connect" canary.
- Beekeeper (`:5000`) and the marty station (`:8090`) are not touched. Their tiles only link to them.
- Caddy is the only container published to the LAN.
- Tile URLs are built from the existing port variables (`station_port`, `sonarqube_port`, `bobgpt_port`, `mumble_port`, and so on), never typed as literal numbers. llama-swap and Beekeeper have no port variable today: add `llama_swap_port: 8080` and `beekeeper_port: 5000` to `vars.yml`, used only by the page.
- One grid, line icons as inline SVG in the text color (the picked mockup: `.superpowers/brainstorm/57594-1797300908/content/icons.html`, option A).
- Status dot: `fetch(url, {mode: 'no-cors'})` with a 3 s abort. Resolved means green; rejected or aborted means red. Rows in the no-page table get no dot.
- Tiles: Chat, marty station, Beekeeper, Files, Models (llama-swap), SonarQube. Table: Mumble, OpenAI API (`:8080/v1`, key `none`), bobgpt (`:8100`, started by hand), SSH.
- `/beekeeper` and `/sonar` keep redirecting. Any other unmatched path on `:80` returns 404.
- Changing the page must not restart the webstack. Mount the page's DIRECTORY, not the file, because a bind-mounted single file goes stale when Ansible replaces it atomically.
- Do not run `--tags webstack` without telling Robert first: a Caddyfile or compose change restarts the whole stack, including Open WebUI.

## Review Focus

1. **A service is down.** Its dot turns red within about 3 s, and the rest of the page is unaffected. Covered in Task 1 (the abort timer), checked by hand in Task 3.
2. **The page is reached by some other name than `lab.local`** (the IP address, or `lab.pool` from pool). Tiles should still work. The script rewrites each tile's host to `location.hostname`. The hrefs stay absolute to `lab.local` so the page works with JavaScript off. Task 1.
3. **Chat on `:8000` works fully, not just the login page.** Open WebUI streams over a websocket (`/ws/socket.io`), and Caddy's `reverse_proxy` passes websockets by default. Check it by hand in Task 3: log in and get a streamed reply.
4. **Open WebUI has a persisted `WEBUI_URL` pointing at `http://lab.local/`.** If so, links it generates go to the home page. Task 3 reads it and, if it is set, forces it to `http://lab.local:8000` through `openwebui-desired-config.json.j2`.
5. **`/files` without the trailing slash.** It used to fall through to Open WebUI; under the 404 rule it would just break. Add `redir /files /files/`, as `/beekeeper` and `/sonar` already have. Task 2.

---

## File Structure

| File | Change |
|---|---|
| `hosts/lab/vars.yml` | add `home_tiles`, `home_services`, `llama_swap_port`, `beekeeper_port`, `openwebui_port` |
| `roles/webstack/templates/home.html.j2` | create: the page |
| `roles/webstack/tasks/main.yml` | create `/etc/docker/compose/webstack/home/`, template `index.html` into it |
| `roles/webstack/templates/docker-compose.yml.j2` | caddy: publish `{{ openwebui_port }}`, mount `home/` at `/srv/home:ro` |
| `roles/webstack/templates/Caddyfile.j2` | `:80` serves the page at `/` and returns 404 otherwise; new `:{{ openwebui_port }}` site proxies to Open WebUI |
| `roles/firewall/templates/docker-user-rules.sh.j2` | RETURN rule for container port `{{ openwebui_port }}` from the LAN |
| `hosts/lab/verify.yml` | new and changed webstack and firewall assertions |
| `README.md`, `docs/RUNBOOK.md` | chat URL, home page, the "What runs where" table |

---

### Task 1: The page, rendered from vars

**Files:**
- Modify: `hosts/lab/vars.yml` (a new `# --- home page ---` section just before `# --- station ---`)
- Create: `roles/webstack/templates/home.html.j2`
- Modify: `roles/webstack/tasks/main.yml` (after "Write the Caddyfile")
- Test: `hosts/lab/verify.yml` (webstack section, after "Caddy serves File Browser under /files")

**Interfaces:**
- Produces, in `vars.yml`:
  - `openwebui_port: 8000`, `llama_swap_port: 8080`, `beekeeper_port: 5000`
  - `home_tiles`: a list of `{name, blurb, url, icon}`. `icon` is one of `chat`, `arm`, `hive`, `folder`, `chip`, `gauge`. `url` is absolute, for example `"http://lab.local:{{ station_port }}/"`. Files is `"http://lab.local/files/"`.
  - `home_services`: a list of `{name, address, note}`.
- Produces: the rendered page at `/etc/docker/compose/webstack/home/index.html`, mode 0644, with no handler. Caddy reads it from disk.

- [ ] **Step 1: Write the failing verify assertions**

```yaml
    - name: Read the rendered home page
      ansible.builtin.slurp:
        src: /etc/docker/compose/webstack/home/index.html
      register: vrf_home
      tags: [webstack]

    - name: The home page lists every tile and every service from vars.yml
      ansible.builtin.assert:
        that:
          - (vrf_home.content | b64decode) is search(item | regex_escape)
        fail_msg: "{{ item }} is in vars.yml but not on the home page"
      loop: "{{ home_tiles | map(attribute='url') | list + home_services | map(attribute='address') | list }}"
      tags: [webstack]
```

- [ ] **Step 2: Run it and see it fail**

Run: `ansible-playbook -i inventory/hosts.yml hosts/lab/verify.yml --tags webstack`
Expected: FAIL on "Read the rendered home page" (no such file), or on undefined `home_tiles`.

- [ ] **Step 3: Add the vars, and write `home.html.j2` from the picked mockup**

- Dark page with the header "lab" and a one-line subtitle, then one grid of tiles. Each tile is an `<a href="{{ url }}">` containing its icon, name, blurb, and a status dot. Below the grid, a table headed "No web page".
- Icons: one `<symbol>` per icon name, copied from the mockup file, used with `<use href="#name">`.
- The script, inline at the end of the page:
  - Rewrite each tile's `href` host to `location.hostname`, keeping the port and path.
  - Then probe each tile's URL with `fetch(url, {mode: 'no-cors', cache: 'no-store', signal})`, where `signal` comes from an `AbortController` aborted at 3000 ms. Set the dot to an `up` or `down` class.
  - Dots start grey, meaning unknown.
- No external requests: no web fonts, no CDNs.

- [ ] **Step 4: Template it**

The task creates the `home` directory (0755 root) and templates the page to `/etc/docker/compose/webstack/home/index.html`, with no `notify`. Apply only this task's files, with `--tags webstack --check --diff` first so Robert can see that the only changes are the new directory and file. The compose file and Caddyfile aren't changed yet, so nothing restarts.

- [ ] **Step 5: Run verify and see it pass**

Run: `ansible-playbook -i inventory/hosts.yml hosts/lab/verify.yml --tags webstack`
Expected: the two new tasks pass. "Caddy serves Open WebUI at the root" still passes, because Caddy isn't changed yet.

- [ ] **Step 6: Commit**

```bash
git add hosts/lab/vars.yml roles/webstack/templates/home.html.j2 roles/webstack/tasks/main.yml hosts/lab/verify.yml
git commit -m "feat(webstack): render a home page of service tiles from vars.yml"
```

### Task 2: Caddy serves the page at `/` and chat at `:8000`

**Files:**
- Modify: `roles/webstack/templates/Caddyfile.j2`
- Modify: `roles/webstack/templates/docker-compose.yml.j2` (the caddy service)
- Modify: `roles/firewall/templates/docker-user-rules.sh.j2`
- Test: `hosts/lab/verify.yml` (replace "Caddy serves Open WebUI at the root"; extend "Container traffic is filtered")

**Interfaces:**
- Consumes: `openwebui_port` and the page directory from Task 1.
- Produces: `http://lab.local/` is the home page, and `http://lab.local:{{ openwebui_port }}/` is Open WebUI.

- [ ] **Step 1: Write the failing verify assertions**

Replace "Caddy serves Open WebUI at the root" with two tasks, keeping its retries and its comment explaining them:

```yaml
    - name: Caddy serves the home page at the root
      ansible.builtin.uri:
        url: "http://{{ ansible_host }}/"
        return_content: true
      register: home_root
      retries: 20
      delay: 5
      until: home_root.status == 200 and 'No web page' in home_root.content
      tags: [webstack]

    - name: Caddy serves Open WebUI on its own port
      ansible.builtin.uri:
        url: "http://{{ ansible_host }}:{{ openwebui_port }}/"
        status_code: [200, 302, 401]
        follow_redirects: none
      register: webui_root
      retries: 20
      delay: 5
      until: webui_root.status in [200, 302, 401]
      tags: [webstack]

    - name: Unknown paths on port 80 are 404, not Open WebUI
      ansible.builtin.uri:
        url: "http://{{ ansible_host }}/api/config"
        status_code: 404
      tags: [webstack]

    # From the controller, through the firewall, like a browser on the LAN.
    - name: Every tile on the home page answers
      ansible.builtin.uri:
        url: "{{ item.url }}"
        status_code: [200, 301, 302, 303, 307, 308, 401]
        follow_redirects: none
        timeout: 10
      loop: "{{ home_tiles }}"
      loop_control:
        label: "{{ item.name }}"
      tags: [webstack]

    - name: /files without the slash redirects
      ansible.builtin.uri:
        url: "http://{{ ansible_host }}/files"
        status_code: [301, 302, 308]
        follow_redirects: none
      tags: [webstack]
```

Add `- duser.stdout is search('dport ' ~ openwebui_port)` to "Container traffic is filtered, with return traffic preserved". Leave the existing `0.0.0.0:3000` assertion as it is.

- [ ] **Step 2: Run them and see them fail**

Run: `ansible-playbook -i inventory/hosts.yml hosts/lab/verify.yml --tags webstack,firewall`
Expected: "Caddy serves the home page" fails, because `/` is still Open WebUI and has no "No web page" text. "Open WebUI on its own port" fails with connection refused. The DOCKER-USER assertion fails.

- [ ] **Step 3: Change Caddy, compose and the firewall**

- **Caddyfile, the `:80` site:**
  - Keep the `/files/*`, `/beekeeper` and `/sonar` blocks, and add `redir /files /files/`.
  - Replace the final `handle { reverse_proxy open-webui:8080 }` with `handle / { root * /srv/home; file_server }` followed by `handle { respond 404 }`.
- **Caddyfile, new site:** `:{{ openwebui_port }} { reverse_proxy open-webui:8080 }`. Move the comment that explains addressing upstreams by service name so it covers both sites.
- **Compose:** the caddy service gets ports `"80:80"` and `"{{ openwebui_port }}:{{ openwebui_port }}"`, and the volume `/etc/docker/compose/webstack/home:/srv/home:ro`. Open WebUI keeps `127.0.0.1:3000:8080`.
- **DOCKER-USER:** after the `--dport 80` rule, add `iptables -A DOCKER-USER -p tcp -s "$LAN" --dport {{ openwebui_port }} -j RETURN`, commented that it is the CONTAINER port, matched after DNAT.

- [ ] **Step 4: Tell Robert, then apply**

This restarts the whole webstack, so chat drops for about a minute. Robert said go, but state the blast radius in one line before running it. Then:

Run: `ansible-playbook -i inventory/hosts.yml hosts/lab/main.yml --tags webstack,firewall`
Expected: ends with the verify play, `failed=0`. Run it a second time: `changed=0`.

- [ ] **Step 5: Commit**

```bash
git add roles/webstack/templates/Caddyfile.j2 roles/webstack/templates/docker-compose.yml.j2 roles/firewall/templates/docker-user-rules.sh.j2 hosts/lab/verify.yml
git commit -m "feat(webstack): home page at /, chat moves to :8000"
```

### Task 3: Check it by hand, fix the Open WebUI URL, and update the docs

**Files:**
- Modify, only if Step 2 finds a URL set: `roles/webstack/templates/openwebui-desired-config.json.j2`
- Modify: `README.md`, `docs/RUNBOOK.md`

- [ ] **Step 1: Check the page in a browser.** Load `http://lab.local/` in Chrome. Every dot goes green, except SonarQube or bobgpt if they're stopped. Then `sudo systemctl stop marty-station` on lab, reload, and see the marty dot go red within 3 s. Start it again. Load the page by lab's IP address and see that the tile links use the IP. (Review Focus 1 and 2.)
- [ ] **Step 2: Check chat.** Log in at `http://lab.local:8000/` and get a streamed reply from `gemma-4-12b`. Read the `webui.url` key from the `config` table in `/data/open-webui/webui.db`: inspect its schema first, because there is no `data` column. If the URL is set and isn't `:8000`, add `"webui.url": "http://lab.local:{{ openwebui_port }}"` to the desired config and apply. (Review Focus 3 and 4.)
- [ ] **Step 3: Update the docs.**
  - **README:** the endpoints table shows Open WebUI at `:8000` and a Home row at `/`, and the "What is deployed" list mentions the home page and that adding a service means adding a tile in `vars.yml`.
  - **RUNBOOK "What runs where":** Caddy `:80` is the home page and Caddy `:8000` is chat.
  - **The `curl` canary block:** add `curl -m5 http://lab.local:8000/` returning 200, and keep `:3000` failing to connect.
- [ ] **Step 4: Commit and push**

```bash
git add README.md docs/RUNBOOK.md roles/webstack/templates/openwebui-desired-config.json.j2
git commit -m "docs: the home page at /, chat at :8000"
git push origin main
```
