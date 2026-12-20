# The `dsh` agent — DeepSeek Harness on local inference

A guide for someone who has not used this repository before. It assumes you know
Linux and git, and nothing about permafrost, microvms, or dsh.

Everything below was checked against dsh `0.1.1-rc.2` and the built guest. Where a
claim could not be checked, it says so. The package has since moved to
`0.1.5-rc.2`; the plugin and model-adapter names used here were re-checked
against that release, the remaining config keys were not.

---

## 1. What you are getting

`dsh` is one of several **harnesses** carried by the one disposable guest this repo boots —
see the [README](../README.md) if you have not met `permafrost` yet. This harness runs the [DeepSeek
Harness](https://github.com/deepseek-ai/deepseek-harness), pointed at the **Bifrost
gateway at `inference.home.lan`**, which fronts the local vLLM server — no external API, no key,
nothing leaves the network.

What is set up for you:

| | |
|---|---|
| Model | `radiance/Qwen3.8`, 256k context, text + images |
| Reasoning | **medium** by default (the models' own default is `xhigh`) |
| MCP servers | one row, pointed at the LAN gateway — no setup |
| Skills | seven curated skills, pre-installed and editable |
| Browser | `playwright` on `PATH`, chromium/firefox/webkit already built |
| Sandbox | **off** — see [§8](#8-the-permission-posture) before you get comfortable |

---

## 2. The one thing to understand first: the guest is disposable

The `permafrost` guest is rebuilt from scratch on each boot. Its entire home
directory is a fresh disk image; when the VM stops, it is deleted.

**Assume anything you create inside the VM is gone when it stops.** That includes anything
you `git clone` and any edit you make to dsh's own configuration. This is deliberate — it
is what makes it safe to run an agent with no sandbox — so the workflow is *push your work
out before you stop the VM*. `git push` to a real remote, or copy it out over ssh.

A short list of paths is exempt, because they are host directories mounted into the guest
over virtiofs. Writes to these land on your actual machine:

| Path in the guest | What it is |
|---|---|
| `~/.agents` | The host's real `~/.agents` — skills and instructions every harness reads |
| `~/.dsh/sessions` | Your conversation history |
| `~/.dsh/attachments` | The blobs those sessions reference |
| `~/.dsh/storages` | The web UI's own state — workspace list, session cache |

The three under `~/.dsh` are there so a long-horizon task can be picked up again after a
shutdown. Everything *else* under `~/.dsh` is deliberately not shared and comes back
Nix-fresh on every boot — `settings.yaml`, `cordis.patch.yml`, `skills/` and `profiles/`.
[§6](#6-how-dsh-is-configured) has the full tree and the reasoning.

Two paths that look like they should be on that list and are not:

- `~/workspace` — despite the name, this is **not** a share of the host's. It is a private,
  ephemeral directory on the guest's own disk, and it is wiped with everything else.
- `~/.dsh/profiles` — regenerated on every launch, and mostly a farm of symlinks into the
  guest's own Nix store, which would mean nothing on the host.

---

## 3. Launching it

From a checkout of this repo, on the host:

```bash
sudo nix run .#permafrost
```

Root is needed to create the guest's network interface, not by dsh. This boots the whole
`permafrost` guest — every harness, dsh included — there is no `dsh`-only runner.

That command builds the VM if needed, boots it, and attaches your terminal to its
console. **To shut it down, press `Ctrl-a` then `x`.**

To run it in the background instead:

```bash
sudo nix run .#permafrost start   # boot detached
nix run .#status                   # is the guest up, and at what address
sudo nix run .#permafrost stop
```

The guest is `192.168.33.10`. Launching also writes an ssh config entry for you, so:

```bash
ssh permafrost
```

That is the normal way in — the console works, but a real ssh session gives you a proper
terminal and agent forwarding. Your ssh agent is forwarded, so `git clone` from your
private forges works inside the guest without copying any key in.

---

## 4. Actually talking to it — there is no TUI

This is the biggest surprise coming from other agent CLIs. `dsh` is a *profile launcher*,
not a chat program. Typing `dsh` alone gets you a help page. There are two ways to use it.

### One-shot, from the shell

```bash
dsh --profile headless "list the files in ~ and tell me what this project is"
```

It runs the task, prints the final answer to stdout, and exits — 0 if it completed,
non-zero otherwise. No server, no port, nothing to clean up. Good for scripting.

### The browser UI

There is no terminal UI, so anything interactive happens in a browser. You start a server
in the guest, then reach it from the host.

#### Starting it

The server starts by itself on every boot as the system unit `dsh-web.service`, running as
the `agent` user. It is ordered after `tailscale-serve` (so it reads the settled tailnet
name), after home-manager has written `~/.dsh`, and after the `.dsh` shares are mounted. It
starts whether or not the guest joined the tailnet; without one it is reachable through the
ssh tunnel only.

To watch it:

```bash
ssh permafrost
journalctl -u dsh-web -f
```

The `agent` user cannot `systemctl stop` or `start` it — a guest with no route to root has no
polkit — but can restart it, because the unit is `Restart=always`:

```bash
pkill -f 'dsh web'     # comes back in 5 seconds; needed after editing cordis.patch.yml
```

Stopping it for good takes root (ssh certificate) or a reboot. The same command is also on
`PATH` as `dsh-web`, if you would rather have the output in front of you than in the
journal. It runs in the foreground; `Ctrl-C` stops it. Only one of the two can hold port
3080, so the second one exits with an address-in-use error; stop the service's copy first.

#### Reaching it

**Over the tailnet, no tunnel.** When the guest joined the tailnet at launch
([below](#joining-the-tailnet)), open `https://permafrost-<host>.<tailnet>.ts.net` from any
device the ACL lets in. `<host>` is the hostname of the machine that launched the guest, so
guests launched on different hosts get different names. `tailscale serve` terminates the
https in front of the server with a real certificate for that name, so the browser says
nothing at all.

**Over an ssh tunnel.** Always available, and the way in when the guest is not on the
tailnet. From the host:

```bash
ssh -L 3080:127.0.0.1:3080 permafrost    # leave this running
```

Open <http://localhost:3080>. No certificate prompt, because `localhost` gets the same
treatment `https` does.

> **The UI does not work over plain `http` to anything but localhost.** Every request the
> page makes mints an id with `crypto.randomUUID()`, which browsers define only in a *secure
> context* — `https`, or `http` on `localhost`. A plain-http origin on a private address
> is neither, so the first API call dies with
>
> ```
> Loading the provider directory failed: crypto.randomUUID is not a function
> ```
>
> and Agent preset, Models and everything behind them stay empty. That is the whole reason
> for serving it over https; there is no dsh setting that avoids it.

#### Staying logged in

The first time a browser opens the UI it redeems the `?token=…` URL that `dsh-web` prints at
start (`journalctl -u dsh-web | grep token`), and gets a signed cookie good for 30 days. The
token itself is random per start and cannot be set. What the cookie is checked against can:
dsh keeps a signing secret in `~/.dsh/.credentials.yaml`, and the guest's home is fresh every
boot, so by default each boot mints a new secret and logs every browser out.

To keep the cookie across launches, put a secret in `pass` as `dsh/session_secret`:

```bash
head -c 32 /dev/urandom | basenc --base64url | tr -d '=' | pass insert -m dsh/session_secret
```

The launcher reads it as you and hands it to the guest over the same root-only share as the
tailnet key; `dsh-web-credentials.service` writes it into `.credentials.yaml` before the
server starts. It must be exactly 43 base64url characters encoding 32 bytes (the command above
always produces one); anything else is ignored with a message. With no entry, dsh mints its
own and you redeem a fresh token each boot. The cookie is bound to the hostname, so it also
depends on the tailnet name being stable.

#### Joining the tailnet

Nothing needs configuring per launch. `nix run .#permafrost` reads a Tailscale OAuth client
with [secretspec](https://secretspec.dev) from your `pass` store (as you, not root;
`secretspec.toml` maps `TS_OAUTH_CLIENT_ID` and `TS_OAUTH_CLIENT_SECRET` to the entries
`tailscale/sandbox_client_id` and `tailscale/sandbox_client_secret`), mints an auth key, says
which way it went, and carries on either way. A launch never fails because Tailscale was
unreachable or no client was configured; the guest just stays off the tailnet.

**The guest never holds the OAuth client.** The launcher exchanges it on the host for a
single-use, ephemeral, pre-authorised key tagged `tag:permafrost-guest` that expires in five
minutes, and passes only that key in over a root-only share destroyed with the VM. By the
time anything running in the guest could read it, it has been spent. Override `TS_TAG`,
`TS_TAILNET` or `TS_KEY_TTL` in the environment if your tailnet is arranged differently.

**One-time setup, in the Tailscale admin console:**

1. Enable MagicDNS and HTTPS certificates.
2. Define `tag:permafrost-guest` and an owner for it.
3. Create an OAuth client with only the `auth_keys` scope, restricted to that tag, and store
   it in `pass` as `tailscale/sandbox_client_id` and `tailscale/sandbox_client_secret`.
4. Grant your users `tag:permafrost-guest:443` and give the tag **no outbound access**. This
   is the real boundary: the default allow-all would let anything running in the guest reach
   every device on the tailnet.

The node is ephemeral, so it disappears from the admin console when the guest stops.

#### What is exposed

The guest opens no port to the bridge beyond `22`. dsh's own listener stays on the guest's
loopback, so the plaintext UI is not on the bridge at all; the https side exists only on the
tailnet, served by tailscaled, and reachable by whoever the ACL allows. It is still worth
knowing this UI drives an agent with its sandbox off.

Requests are additionally fenced on their `Host` header. `dsh-web` reads the node's own
tailnet name at start and passes it as `--trusted-host`, so a request arriving under any
other `Host` gets `403 forbidden`. With no tailnet only loopback is trusted.

---

## 5. Switching models

The catalogue lives in **`modules/_lib/models.nix`**, on the host, and is shared with `pi` —
both harnesses read the one source and render it into two config files inside the same
`permafrost` guest. Ten models are declared, under the `radiance/` namespace Bifrost gives the
petunia backend:

```
radiance/Qwen4-35B-A3B                   <- the default (first entry)
radiance/Qwen4-35B-A3B-Uncensored
radiance/Qwen4-35B-A3B-Pi                (pi harness adapter)
radiance/Qwen4-35B-A3B-Uncensored-Pi     (pi harness adapter, not evaluated)
radiance/Qwen3.8
radiance/Qwen3.8-Super                   (harness adapter)
radiance/Qwen3.8-Flash-Next              (200k context)
radiance/Qwen3.8-Flash-Next-Uncensored   (200k context)
radiance/Gemma4-31B
radiance/Gemma4-31B-NoThink
```

> Declared is not the same as served. Check what Bifrost is actually offering with
> `curl -s https://inference.home.lan/v1/models | jq -r '.data[].id' | grep '^radiance/'`.
> Selecting a model the gateway is not serving fails at request time, not at startup.

**Inside the guest**, to switch:

```bash
dsh-model                      # list, and show the current default
dsh-model <model-id>           # switch, e.g. one added to models.nix
```

Then restart the profile — the default model lives in the composition layer, which is
read at boot. The change lasts until the VM stops.

You can also switch per-session in the web UI's Models page.

**To change it permanently**, or to add a model, edit `modules/_lib/models.nix` on the host
and relaunch. Adding a model is one entry in the `models` list; it reaches `dsh` and `pi`
together.

### Reasoning effort

The models default to `xhigh`, which spends most of a 128k context thinking before
reaching the task. This config sets **`medium`**, and that is what every request uses
unless it asks for something else.

All levels stay available — `off`, `minimal`, `low`, `medium`, `high`, `xhigh` — so you
can ask for more on a specific turn. Nothing escalates on its own.

---

## 6. How dsh is configured

dsh is built on a plugin-injection framework, and configuration comes in **two separate
planes**. Knowing which is which saves a lot of confusion.

| File | What it is | Reloads |
|---|---|---|
| `~/.dsh/settings.yaml` | **User settings.** Model providers, endpoints, credentials-by-name. What the web Models page writes. | Live, on save |
| `~/.dsh/cordis.patch.yml` | **Composition.** Which plugins are mounted and how. MCP servers and the default model. | On profile restart |

Both are generated from `modules/harness/dsh.nix` and **copied** into the guest — not symlinked.
That matters: dsh rewrites files under `~/.dsh` on every boot, and the web UI writes
`settings.yaml` in place, so read-only files there would break it.

The upshot is a nice property: you get a declarative baseline you can freely edit at
runtime, reset on every boot. Your *conversations* are not part of that reset — see the
tree below.

### What lives under `~/.dsh`

Observed after a real run:

```
~/.dsh/
├── settings.yaml          generated — model providers
├── cordis.patch.yml       generated — plugins, MCP servers, default model
├── skills/                generated — the curated skills (§7)
├── profiles/
│   ├── web/               rewritten by dsh on every boot — do not manage this
│   ├── headless/
│   └── node_modules/      symlink farm, healed on every launch
├── attachments/           SHARED — blobs the sessions reference
├── sessions/              SHARED — conversation logs, zstd-compressed JSONL
└── storages/              SHARED — web UI state
```

The three marked `SHARED` are `permafrost.shares` entries: symlinks into `/mnt/persist`,
backed by `~/.dsh/<name>` on the host, and they outlive the guest. Everything else in the
tree is rebuilt on every boot — see [usage.md](usage.md#2-persistent-shares-mutable) for why
the split falls where it does.

To see the fully composed plugin tree, with every layer applied:

```bash
dsh --profile headless --dump-config
```

That is the fastest way to check whether an edit took effect.

### One rule that will bite you

A patch **replaces the targeted row's entire `config`** — it does not merge keys into it.
If you override a plugin row, restate its whole configuration, or you will silently drop
the parts you left out.

---

## 7. Skills

Skills are a directory per skill, each with a `SKILL.md` whose YAML frontmatter carries a
`name` and a `description`. The agent reads the descriptions and pulls in the body when
one looks relevant.

Seven come pre-installed, from a private repo pinned in `flake.nix`:

```
crawl4ai                        nixos-den-architect
devenv2-environment-generator   nomad-ops-skill
hybrid-web-search               tika-analyst
nix-flake-architect
```

They land in `~/.dsh/skills/` and are **writable** — edit one mid-session to try a change.
It reverts on the next boot; to keep it, commit it to the skills repo and re-lock.

**To add a skill for one session**, just make the directory:

```bash
mkdir -p ~/.dsh/skills/my-skill
$EDITOR ~/.dsh/skills/my-skill/SKILL.md
```

Two things will silently drop a skill: a `name` that is not kebab-case, and a nested
layout. Only `<name>/SKILL.md` one level down is scanned — `a/b/SKILL.md` is ignored.
(The skills repo has one such nested file; it is correctly not picked up.)

### You will also see the host's skills

dsh scans several roots. Two matter here:

| Root | Contents |
|---|---|
| `~/.dsh/skills` | the seven above |
| `~/.agents/skills` | **your host's own skills**, via the shared mount from §2 |

So the guest sees the union of both. Where a name appears in both, `~/.dsh/skills` wins —
it is the higher-precedence root. If that surprises you, `~/.agents` is the one host
directory this guest inherits from the fleet-wide default.

---

## 8. The permission posture

**dsh's own sandbox is turned off in this guest, and nothing asks for approval.** The
agent can run any command and edit any file as the `agent` user, without prompting.

`DSH_PERMISSION_MODE=danger-full-access` is set in the spec on purpose: the VM *is* the
boundary. It is disposable, it holds nothing you have not put there, and it maps no host
directories of its own.

Two things that boundary does **not** cover:

- `~/.agents` is your real host directory. The agent can write to it.
- The guest has full network access, including your internal network.

If you want prompts back for a session, launch with `DSH_PERMISSION_MODE=workspace-write`.
Note that dsh's sandbox wants `bwrap` on `PATH` to actually enforce anything, and it is
deliberately not installed here — so that setting will restore the *approval prompts* but
not real confinement.

---

## 9. The MCP gateway

MCP servers are plugin rows in the composition layer, and **none are enabled by default**
upstream — each one is tool code the model can reach outside the agent's sandbox, so
mounting one is meant to be deliberate. Exactly one row is wired up here, and it points at
the LAN gateway rather than at anything running in the guest:

```yaml
- id: mcp-gateway
  name: '@deepseek-ai/dsh-mcp-client'
  config:
    serverName: gateway          # [A-Za-z0-9_-]{1,32}, must be unique
    transport: streamable-http
    url: https://inference.home.lan/mcp
```

Its tools appear as `mcp__gateway__<toolname>` — one namespace for everything the gateway
fronts. The address comes from `permafrost.mcp.gatewayUrl`, declared in
`modules/harness/mcp.nix`; change it there and rebuild, or edit
`~/.dsh/cordis.patch.yml` and restart the profile to try one for a session.

**Adding a second server.** Prefer putting it behind the gateway. If you do need one
mounted directly, add another row to the `insert` list. A local binary is `transport:
stdio` with a `command` and optional `args`; give it a store path rather than a bare name,
since `PATH` inside a plugin's spawn environment is not guaranteed.

**A note on stderr, if you mount a stdio server.** It is a child process and inherits the
terminal's stderr, so anything it logs lands in your session, interleaved with dsh's own
output. Expect that from any server that is chatty there — and if one hangs at startup
instead, check stderr first, since that is where it will say why. The gateway has neither
problem: it is a network call, not a spawned child.

**Authentication.** The gateway needs none today. If one that does replaces it, the
credential goes in a `headers` entry rather than in the URL:

```yaml
    headers:
      Authorization: !!js '`Bearer ${process.env.MCP_TOKEN}`'
```

`!!js` marks a value evaluated when the config loads — that is how you forward an
environment variable, since a server's environment is otherwise scrubbed of credentials.
Note that the Nix-generated patch file cannot express a `!!js` tag, so a row needing one
has to be written by hand.

Only **tools** are bridged. MCP Resources and Prompts are not wired to anything.

---

## 10. Things that are not here

Verified absent, so you do not go looking:

- **Git worktree isolation for subagents.** Subagents exist (`spawn` and `fork`, in
  process), but nothing creates isolated worktrees — the scripting API rejects an
  `isolation` option outright. The VM is the isolation boundary instead.
- **A TUI.** See §4.
- **Theme and keybinding configuration.** No config surface for either.
- **Project-local config.** MCP servers and settings are per-harness-home or per-profile.
  There is no `.dsh/` discovery in your project directory for these.

Optional subagent providers for Codex and Claude Code exist upstream and can be installed
into a profile with `dsh plugin --profile web add <package>` — that needs `pnpm`, which is
installed, and network access. Not tried here.

---

## 11. Where things live in this repo

| Path | Role |
|---|---|
| `modules/harness/dsh.nix` | Everything dsh-specific: generated config, the three helpers, the `dsh-web` system unit, the three data shares |
| `modules/guest/shares.nix` | How a `permafrost.shares` entry becomes a mount and a symlink |
| `modules/_lib/models.nix` | The shared model catalogue — endpoint, models, thinking budgets |
| `modules/guest/identity.nix` | The guest's address, `permafrost.identity.ip = 192.168.33.10` |
| `modules/_pkgs/dsh.nix` | The dsh package itself — version pin, source hash, update procedure |
| `flake.nix` | The `agent-skills` and `llm-agents` inputs |
| `modules/_pkgs/runner.nix` | `nix run .#permafrost` |

Two notes for anyone editing these:

- `modules/_lib/models.nix` renders **two shapes**, because the consumers disagree. dsh's
  thinking-budget schema accepts only `minimal`/`low`/`medium`/`high` and rejects the
  `xhigh` key that pi accepts. That is what `dshThinkingBudgets` is for.
- The `agent-skills` input is a private repo over ssh, so `nix flake check` needs an ssh
  key that can reach it. Drop the input and the skills copy in `modules/harness/dsh.nix` if you
  are forking this.

---

## 12. Troubleshooting

**The model returns an error on every request.** dsh infers the request shape from the
endpoint URL and treats anything it does not recognise as OpenAI. Two corrections are
already applied (`supportsDeveloperRole: false`, `maxTokensField: max_tokens`). The next
lever is `compat.thinkingFormat` in `settings.yaml` — try `qwen`, then `qwen-chat-template`,
then `deepseek`.

**`UNSUPPORTED_REASONING_EFFORT`.** The requested level is not in that model's
`reasoningEfforts` map in `settings.yaml`.

**Config changes do nothing.** Check which plane you edited — `settings.yaml` reloads
live, `cordis.patch.yml` needs a profile restart. Confirm with `--dump-config`.

**A skill is not showing up.** Kebab-case `name` in the frontmatter, and
`<name>/SKILL.md` exactly one level down.

**403 from the web UI.** The Host-header fence. Reach the UI at the node's tailnet name or
<http://localhost:3080>, not through a proxy or alias of your own.

**`crypto.randomUUID is not a function`.** You are on a plain-http origin that is not
localhost. Use the tailnet name or the tunnel — see [§4](#the-browser-ui).

**The tailnet name does not load, or 502.** For a name that does not resolve, check the launch
output: it says whether a key was minted, and the guest stays off the tailnet if not
(`tailscale status` in the guest). A 502 means the node is up but the server is not running
in the guest: `systemctl status dsh-web` and `journalctl -u dsh-web` say why. It restarts
itself every 5 seconds, so a persistent 502 is a startup error, usually visible in the journal.

**`Address already in use` on port 3080.** The service and the foreground `dsh-web` command
are the same server and cannot both hold the port. `systemctl status dsh-web` says
whether the service already has it.

**`Permission denied (publickey)` on `git push` from the web UI or a long-lived pane.** The
guest has no key of its own; pushes go through `~/.ssh/agent.sock`, a stable symlink to the
forwarded agent socket (`modules/guest/ssh-agent-socket.nix`). It dangles when the
connection it pointed at closes, and any new `ssh permafrost` re-points it — open one and
retry. If a fresh session also has no key, the forwarding itself is off: check
`ssh agent@192.168.33.10 ssh-add -l` from the host.

**The VM will not start.** `sudo nix run .#permafrost` needs root, a free `192.168.33.10`,
and KVM. `nix run .#status` shows whether the guest is already running; `nix run .#gc`
reclaims disk from a guest directory that is gone.

---

## 13. Upstream is a preview

dsh is version `0.1.5-rc.2` and its README says plainly: *"THERE WILL BE
COMPATIBILITY-BREAKING CHANGES."*

The version is pinned by hash in `modules/_pkgs/dsh.nix`, so this guest is reproducible
and will keep working. But any bump to that pin can invalidate any config key described
here. If dsh stops loading its config after a bump, that is the first thing to suspect —
`--dump-config` names the row it choked on.
