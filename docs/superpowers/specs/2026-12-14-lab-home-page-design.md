# lab home page

Short design, 2026-12-14. A small change: one template, Caddy, the firewall,
verify, and the docs.

## Why

lab runs a dozen services now, and `http://lab.local/` opens straight into
Open WebUI. Every other service is a port number you have to remember. The
home page puts them all in one place.

## Goals

- `http://lab.local/` is a home page with one grid of tiles, one per service
  that has a web page, each with a line icon (picked from mockups).
- Below the grid, a table of the services that have no page, with how to
  reach each one.
- Each tile shows a live status dot: green if the service answered when the
  page loaded, red if not.
- The tile list cannot drift from the real ports: it is generated from
  `hosts/lab/vars.yml`, and verify checks that every tile's link answers.

## Non-goals and anti-goals

- **Beekeeper and the marty station do not move.** Their tiles link to `:5000`
  and `:8090`. Robert's call: neither should be affected.
- No dashboard product, no metrics, and no graphs. The exporters stay
  unconsumed on purpose.
- Nothing new is published to the LAN except through Caddy.

## Approaches

- **A. A static page that Ansible writes, served by Caddy (picked).** It has
  no new dependency, the tile list sits next to the ports in `vars.yml`, and
  it matches how the rest of the repo works.
- B. A ready-made dashboard container (Homepage, Homarr, Dashy). Rejected: a
  floating-tag dependency with its own config, often wanting the Docker
  socket, and its tile list would drift from `vars.yml`.
- C. Links inside Open WebUI. Rejected: chat would stay the front door.

## Decided

- **One grid, line icons** (Robert, from the mockups). Icons are inline SVG in
  the page, in the text color.
- **Chat moves to `http://lab.local:8000/`**, served by a second Caddy site
  that proxies to `open-webui:8080`. Wife and daughter use chat rarely and
  will follow a tile. They will have to log in again, because a new port is
  a new origin.
- **The status check is a status dot on each tile** (Robert: yes).

## My calls (Robert to check)

- **Port 8000 for chat, not 3000.** `:3000` is the runbook's canary: "curl
  lab.local:3000 must fail to connect" proves Open WebUI is not exposed past
  Caddy, and verify asserts it. Reusing 3000 would turn that check upside
  down. Open WebUI keeps its loopback-only `127.0.0.1:3000` publication for
  debugging.
- **The tile list lives in `vars.yml`**, as `home_tiles` (name, blurb, URL,
  icon) and `home_services` (name, address, note). URLs are built from the
  existing port variables, never typed as literal numbers.
- **The status dot** uses `fetch(url, {mode: 'no-cors'})` with a 3 s timeout.
  An opaque response means the service answered; a network error or a timeout
  means it didn't. It can't tell "up" from "answering with an error", and
  that's fine for a dot. Services with no web page get no dot.
- **Tiles for:** Chat (:8000), marty station (:8090), Beekeeper (:5000),
  Files (/files/), Models (llama-swap :8080), SonarQube (:9000).
  **The table lists:** Mumble, the OpenAI-compatible API at `:8080/v1`,
  bobgpt at `:8100` (started by hand), and SSH.
- **Page file:** templated to `/etc/docker/compose/webstack/home/index.html`,
  mounted read-only into the Caddy container. Caddy serves it at exactly `/`
  with `file_server`. Other unmatched paths return 404 instead of falling
  through to Open WebUI.
- **The old redirects** `/beekeeper` and `/sonar` stay, so existing bookmarks
  keep working.
- **DOCKER-USER** gains a rule for container port 8000 from the LAN, like the
  one for 80. The rule matches the port after DNAT, so it is the container
  port that is named.

## Verify

- `/` returns the home page, and `:8000/` returns Open WebUI, both from the
  controller, so the traffic goes through the firewall.
- Every tile URL answers from the controller.
- Every tile's port appears in the rendered page, so the page and `vars.yml`
  agree.
- The existing check that nothing is published on `0.0.0.0:3000` still holds.

## Left to the builder

The icon artwork, colors and spacing, as long as they match the picked
mockup. The page's wording.
