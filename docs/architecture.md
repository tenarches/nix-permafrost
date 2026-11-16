# Architecture Deep Dive

Extended diagrams covering subsystems not shown in the [main README](../README.md). Start there for the system overview, security model, lifecycle, filesystem layout, and secret injection pipeline.

---

## Flake Input Graph

All inputs pin `nixpkgs.follows` to a single `nixpkgs` instance, eliminating version drift across the entire dependency tree. `import-tree` is not a package or a build dependency — it drives `flake.nix` itself, discovering every `.nix` file under `modules/` rather than requiring each to be listed.

```mermaid
graph LR
    NIXPKGS["nixpkgs<br/>(nixos-unstable)"]
    IT["import-tree"]

    FP["flake-parts"] -->|structures| FLAKE["flake.nix"]
    IT -->|"discovers modules/**/*.nix"| FLAKE
    NIXPKGS -->|follows| MVM["microvm.nix"]
    NIXPKGS -->|follows| LLM["llm-agents.nix"]
    NIXPKGS -->|follows| HM["home-manager"]
    NIXPKGS -->|follows| NV["nixvim"]
    NIXPKGS -->|follows| SOPS["sops-nix"]
    NIXPKGS -->|follows| DEV["devenv"]
    NIXPKGS -->|follows| PCH["pre-commit-hooks"]

    MVM -->|"VM runtime"| FLAKE
    LLM -->|"agent CLIs"| FLAKE
    MCP -->|"MCP tool pkgs"| FLAKE
    HM -->|"user env mgmt"| FLAKE
    NV -->|"editor config"| FLAKE
    SOPS -->|"secret decrypt"| FLAKE
    DEV -->|"dev shells"| FLAKE
    PCH -->|"code quality"| FLAKE
    NIXPKGS -->|"base packages"| FLAKE

    style NIXPKGS fill:#4361ee,stroke:#3a0ca3,color:#fff,stroke-width:3px
    style IT fill:#f77f00,stroke:#d62828,color:#fff,stroke-width:3px
    style FLAKE fill:#f72585,stroke:#b5179e,color:#fff,stroke-width:3px
    style MVM fill:#7209b7,stroke:#560bad,color:#fff
    style LLM fill:#7209b7,stroke:#560bad,color:#fff
    style MCP fill:#7209b7,stroke:#560bad,color:#fff
    style HM fill:#3a0ca3,stroke:#560bad,color:#fff
    style NV fill:#3a0ca3,stroke:#560bad,color:#fff
    style SOPS fill:#3a0ca3,stroke:#560bad,color:#fff
```

The whole of `flake.nix` outside `inputs` is one line:
`mkFlake { inherit inputs; } (inputs.import-tree ./modules)`. Nothing else is configured
there — every `perSystem`, every `nixosConfiguration`, every package is contributed by a
module file under `modules/`.

`crosvm` is built from an older source revision (470e07c) on the host's own nixpkgs,
deliberately, *not* an oversight: its vhost-user dialect still matches the
Spectrum-patched `cloud-hypervisor` that `permafrost.gui` needs (see
`modules/guest/launch-runner.nix` and `modules/_pkgs/crosvm-graphics.nix`).

---

## Module Composition

There is no central per-agent registry file for either launch path to loop over — naming
is the registry (see below). Every `.nix` file
under `modules/` (excluding paths containing a `/_` segment — see below) is a flake-parts
module contributing to `flake.modules.<class>.<name>`, a `lazyAttrsOf (lazyAttrsOf
deferredModule)` declared once in `modules/flake/modules.nix` by importing
`flake-parts.flakeModules.modules`. Every file's contribution merges into that namespace
rather than colliding, and `_class` is stamped on each entry so a `homeManager` module
cannot be imported into a NixOS configuration by accident.

```mermaid
graph TD
    TREE["modules/ (import-tree)"]

    subgraph SKIPPED["Skipped by import-tree — non-module files"]
        LIB["modules/_lib/<br/>models.nix, shares.nix"]
        PKGS["modules/_pkgs/<br/>runner.nix, tools.nix,<br/>openclaude.nix, crosvm-graphics.nix"]
    end

    subgraph FLAKEINFRA["modules/flake/*.nix"]
        MODOPT["modules.nix<br/>declares flake.modules.*"]
        NPK["nixpkgs.nix<br/>overlays + perSystem pkgs"]
        SYS["systems.nix<br/>[ x86_64-linux ]"]
        DS["dev-shell.nix"]
        FMT["formatter.nix"]
        PC["pre-commit.nix"]
    end

    subgraph GUESTMOD["flake.modules.nixos.guest-*"]
        BASE["guest/base.nix<br/>hypervisor, volumes,<br/>user, packages"]
        IDENT["guest/identity.nix<br/>permafrost.identity, permafrost.gui"]
        SHARE["guest/shares.nix<br/>permafrost.shares option"]
        HOMEC["guest/home.nix<br/>wires homeManager.agent-*"]
        GFX["guest/graphics.nix<br/>wayland-proxy-virtwl"]
    end

    subgraph HARNESSMOD["flake.modules.nixos.harness-*"]
        CLAUDE["harness/claude.nix"]
        OC["harness/opencode.nix"]
        PI["harness/pi.nix"]
        CRUSH["harness/crush.nix"]
        DSH["harness/dsh.nix"]
        AG["harness/antigravity.nix"]
        MCP["harness/mcp.nix"]
        BR["harness/browser.nix"]
    end

    LIST["guest/module-list.nix<br/>flake.lib.guestModules =<br/>filter by 'guest-'/'harness-' prefix"]

    subgraph LAUNCH["Exactly one per path — outside the naming convention"]
        RUN["guest/launch-runner.nix<br/>flake.modules.nixos.launch-runner"]
        FLT["guest/launch-fleet.nix<br/>flake.modules.nixos.launch-fleet"]
    end

    subgraph OUTPUTS["Consumers"]
        GCFG["guest/configuration.nix<br/>nixosConfigurations.permafrost"]
        HCFG["host/configuration.nix<br/>nixosConfigurations.permafrost-host"]
        HFLEET["host/fleet.nix<br/>microvm.vms.permafrost"]
        PKGOUT["packages/runner.nix, packages/tools.nix<br/>permafrost, default, status, gc, ssh-config"]
    end

    TREE --> FLAKEINFRA
    TREE --> GUESTMOD
    TREE --> HARNESSMOD
    GUESTMOD --> LIST
    HARNESSMOD --> LIST
    LIST --> GCFG
    LIST --> HFLEET
    RUN --> GCFG
    FLT --> HFLEET
    GCFG --> PKGOUT
    HCFG --> HFLEET

    style TREE fill:#f72585,stroke:#b5179e,color:#fff,stroke-width:3px
    style SKIPPED fill:#d6282822,stroke:#d62828
    style LIST fill:#f77f00,stroke:#d62828,color:#fff,stroke-width:3px
    style GUESTMOD fill:#06d6a022,stroke:#06d6a0
    style HARNESSMOD fill:#4361ee22,stroke:#4361ee
    style LAUNCH fill:#7209b722,stroke:#7209b7
```

**The `_lib` / `_pkgs` convention.** `import-tree` skips any path containing a `/_` segment,
so `modules/_lib/` and `modules/_pkgs/` are where plain Nix files live — functions and
derivations imported directly by the modules that need them, rather than flake-parts
modules themselves. `modules/_lib/shares.nix` is the virtiofs tag-hashing function shared
by both launch paths and the runner script; `modules/_lib/models.nix` is the one inference
catalogue rendered into both pi's `models.json` and dsh's `llm-pi-ai` provider profile;
`modules/_pkgs/runner.nix` and `modules/_pkgs/tools.nix` build the actual packages
(`permafrost`, `status`, `gc`, `ssh-config`) consumed by `modules/packages/*.nix`.

**Naming is the registry.** `modules/guest/module-list.nix` computes
`flake.lib.guestModules` by filtering `config.flake.modules.nixos` for names starting with
`guest-` or `harness-` — there is no list to keep in sync by hand. Both launch paths
(`modules/guest/configuration.nix` for `nix run`, `modules/host/fleet.nix` for the
declarative unit) consume that one list plus their own `launch-*` module, which is what
keeps the guest identical however it is started. Adding a harness or a guest-wide concern is
adding a file; the failure mode of getting the prefix wrong is silence, not an error — a
misnamed module simply never reaches `guestModules`.

**Two nixosConfigurations, not one.** `flake.nixosConfigurations.permafrost` is the guest
itself, built from `guestModules ++ [ nixpkgs, launch-runner ]` so `nix flake check`
evaluates it and the runner script can read its merged share list back out rather than being
handed a copy. `flake.nixosConfigurations.permafrost-host` is a thin configuration — bridge,
secrets, the fleet unit — that exists to hold those concerns and give `nix flake check`
something to evaluate them against; it is not a real workstation configuration. The two
machines needed different hostnames because they share the same `microbr` bridge, hence
`permafrost-host` rather than `permafrost` for the host.

---

## Network Architecture

One guest, one address. `cloud-hypervisor` does not support user-mode SLIRP, which is why
`sudo` is required — the host must create and configure the tap device.

The runner creates the tap before launch with microvm.nix's `tap-up`, owned by the
unprivileged `microvm` user, and attaches it to `microbr`. cloud-hypervisor then runs as
`microvm` (primary group `microvm`, supplementary `kvm`) under `setpriv` with no
capabilities and `no_new_privs`. The virtiofsd sockets and the runtime directory belong to
group `microvm`; `launch/`, which holds the tailnet key and the dsh secret, stays root-only.
The launcher and the virtiofsd backends keep root. With `permafrost.gui = true` the VMM
keeps root as well, because crosvm needs the launching user's Wayland socket. The host
must declare the `microvm` user; the runner stops with an error when it is missing.

```mermaid
graph TB
    INET["Internet"]

    subgraph HOST["Host (permafrost-host)"]
        EXT["External NIC<br/>(wlp4s0)"]
        IPTABLES["iptables NAT<br/>MASQUERADE<br/>192.168.33.0/24"]
        FWD["ip_forward = 1"]
        BRIDGE["microbr<br/>192.168.33.1/24"]

        EXT --- IPTABLES --- FWD --- BRIDGE
    end

    INET <-->|"routed traffic"| EXT

    TAP["tap: microvm-pf<br/>owner microvm<br/>tap-up / tap-down"]
    CHV["cloud-hypervisor<br/>(user microvm, groups microvm + kvm)"]
    TAP --- CHV

    subgraph GUEST["Guest VM"]
        VM["permafrost<br/>192.168.33.10/24<br/>gw .33.1<br/>vsock CID 10"]
    end

    BRIDGE --- TAP
    CHV --> VM

    DNS["10.0.7.15, 10.0.7.16<br/>(internal resolvers, no public fallback —<br/>see guest/identity.nix)"]
    VM -.->|resolv| DNS

    style HOST fill:#0f3460,stroke:#16213e,color:#fff
    style BRIDGE fill:#4361ee,stroke:#3a0ca3,color:#fff,stroke-width:3px
    style GUEST fill:#1a1a2e22,stroke:#e94560
    style INET fill:#06d6a0,color:#000,stroke-width:3px
```

The runner attaches its tap to `microbr` itself with `ip link set <tap> master microbr`. On a
fleet host the bridge network (`modules/host/bridge.nix`) matches `matchConfig.Name =
"microvm*"` to attach a tap to `microbr`. The `microvm-` prefix is not optional:
`guest/identity.nix`'s `tapId` option and `guest/base.nix`'s `microvm.interfaces` construct
the tap as `microvm-${tapId}` for both launch paths, so a tap named anything else would be
created and then never bridged in.

### Network access inside the guest

The guest filters what its factory slots send, not what arrives. One nftables table, `inet
permafrost` (`modules/guest/network-egress.nix`), has a chain in the output hook. The chain holds
three jumps and no other rule, chosen by the owner of the socket:

```mermaid
graph LR
    OUT["packet leaves the guest"] --> E["chain egress<br/>policy accept"]
    E -->|"uid in slot_uids"| C["confined<br/>reply, resolvers, local,<br/>internal list, profile, reject"]
    E -->|"gid nixbld"| B["builders<br/>no LAN, public ports of the<br/>narrowest profile"]
    E -->|"uid netctl"| N["netctl_only<br/>internal list only"]
    E -->|"anyone else"| A["accept"]
    C -->|"uid in uids_P"| P["profile_P<br/>LAN hosts and ports,<br/>public ports"]
```

A slot is in the uid set of exactly one profile. The helper of `netctl`
(`modules/guest/netctl.nix`) is reached over ssh as the login `netctl`, through a forced command
and a unix socket that only that group can open. It moves the uid of a slot from one set to
another in one nft transaction and then closes the open TCP connections of that slot. The profiles are
kept in the kernel sets and recorded in `/run`, so a reboot puts every slot back in the default profile, and a
reload of nftables does not (`permafrost-netctl-restore.service` applies them again). The rules, the
options and the protocol are in the [reference](reference.md#network-access).

---

## Guest Storage Architecture

Every writable path in the guest is a sparse disk image on the host, destroyed and recreated
on every boot. Only `/` remains RAM-backed. All six volumes are declared in one place,
`modules/guest/base.nix`.

| # | Image | Mount | Filesystem | Size | Device |
|---|---|---|---|---|---|
| 0 | `rw-store.img` | `/nix/.rw-store` | ext4 | 50 GiB | `/dev/vda` |
| 1 | `home.img` | `/home/agent` | btrfs + `compress=zstd:1` | 50 GiB | `/dev/vdb` |
| 2 | `tmp.img` | `/tmp` | ext4 | 16 GiB | `/dev/vdc` |
| 3 | `swap.img` | *(raw)* | — | 8 GiB | `/dev/vdd` |
| 4 | `adurable-home.img` | `/home/adurable` | btrfs + `compress=zstd:1` | 32 GiB | `/dev/vde` |
| 5 | `slots-home.img` | `/home/slots` | btrfs + `compress=zstd:1` | 128 GiB | `/dev/vdf` |

`storeOnDisk` is `false` (the Nix store is a virtiofs share), so `withDriveLetters` applies
no offset and letters follow list order. The swap letter is **derived** via microvm.nix's own
`withDriveLetters` helper, matching on `mountPoint == null`, so it survives reordering.

`adurable-home.img` is last so the letters of the volumes before it do not move. It is the
home of the `adurable` account (see [Guest accounts](reference.md#guest-accounts)). It is a
disk volume and not a share: `preStart` and `ExecStopPost` already remove every `*.img` in
the state directory, so it needs no code of its own in the runner, and nothing `adurable`
writes reaches the host.

`slots-home.img` is also last. It holds the homes of all factory slot accounts (see
[Slot accounts](reference.md#slot-accounts)), one volume for all of them: sixteen volumes would
use sixteen drive letters, sixteen `mkfs` on every boot and sixteen disks in `microvm-run`. The
cost is that one slot that fills it starves the others. The size is the option
`permafrost.slots.homeVolumeSizeMiB` and the mount point is `permafrost.slots.homeRoot`. Like
`adurable-home.img` it is a disk volume and not a share, and the runner has no code for it.

The one thing of a slot that is not on that volume is its `workspaces` directory. It is a
directory of the host, `/var/lib/permafrost-workspaces/f-slotN`, shared by one virtiofs share
(`factory_ws`) and bind mounted into the home of the slot. It is the first place where a file of
the guest reaches the host disk and stays there after the guest stops. See
[Workspaces share](reference.md#workspaces-share) for the ids, the modes and the reader.

### Why this shape

**Why not tmpfs.** A tmpfs `/nix/.rw-store` (`size=20G`) plus a tmpfs `/home/agent`
(`size=8192M`) cap out at 32 GiB against an 8 GiB VM's RAM, with no swap — both caps
unreachable, so `nix run` exhausts memory and fails with ENOSPC well below either declared
limit. Disk-backed volumes carry no such ceiling. The overlay *lowerdir* (host `/nix/store`
over virtiofs) never touches guest RAM either way; it is only the *upperdir* that needs to
avoid tmpfs.

**Per-volume filesystems are deliberate, not uniform.**

- `/nix/.rw-store` is **ext4** because it is an overlayfs *upperdir*, where overlay semantics
  are best-tested and btrfs CoW is a poor fit.
- `/home/agent` is **btrfs + zstd** because the guest writes into a sparse host image with no
  TRIM passthrough: deleted files never return blocks, so the image only grows during a
  session. Compression roughly halves that growth on source trees, `node_modules` and build
  output. Mounts carry `discard` so freed blocks are punched back where the hypervisor
  supports it.
- `/tmp` is **separate** so root- and agent-owned temp files do not collide on a 0700 home,
  and so a runaway build fills `/tmp` rather than the workspace.

**Swap avoids an 8 GiB per-boot write.** `createVolumesScript` has no `swap` fsType, so the
volume is `autoCreate = false` and `microvm.preStart` creates it with `truncate` and writes
the header with `mkswap` **host-side**. `swapDevices[].size` is deliberately never set: on a
non-btrfs filesystem, `nixos/modules/config/swap.nix` would `dd if=/dev/zero` the whole 8 GiB
through virtio-blk on every boot. `randomEncryption` was considered and rejected — it was
only ever a way to reach `mkswap` without that `dd`, and it drags in a `dm_crypt` dependency.

### Measured boot cost

Measured on a ZFS-backed host with the exact nixpkgs builds:

| Step | Where | Measured |
|---|---|---|
| `truncate` a sparse image (any size) | host, `microvm-run` | 5 ms, 0 blocks allocated |
| `mkfs.ext4 -q` on a 20 G sparse image | host | 27 ms, 512 B allocated |
| `mkfs.btrfs -q` on a 20 G sparse image | host | 52 ms |
| `mkswap` on a sparse 4 GiB image | host, `preStart` | 7 ms, header only |
| *(rejected)* `dd` 4 GiB swapfile | guest, per boot | 540 ms host-side, worse in-guest |

Net: roughly **50 ms** added per boot, minus one virtiofsd spawn saved by dropping the
workspace share. Images are sparse, so a booted VM occupies under 1 MiB of host disk.

### Image lifecycle

Images live at `/var/lib/permafrost/permafrost/`, keyed on the guest's `hostName`
(`permafrost.identity.name`, `modules/guest/identity.nix`).

1. **`microvm.preStart`** wipes `*.img` before `createVolumesScript` recreates them. This
   runs on both launch paths (`nix run .#permafrost` and declarative `microvm.vms`), so
   nothing an agent writes crosses a boot.
2. **`ExecStopPost`** on the systemd unit removes the whole directory whenever the unit
   stops — clean exit, crash, or `SIGKILL` — in both `run` and `start` modes. A shell trap
   could not cover the same ground: `start` mode backgrounds the unit with no foreground
   shell to catch a signal, and a trap never fires on `SIGKILL` or power loss regardless.
3. **`flock`** is taken before the `systemctl is-active` check, which is otherwise TOCTOU
   racy: two concurrent launches could both pass it and race the `preStart` wipe.
4. **`nix run .#gc`** reclaims directories whose unit is not active. `preStart` bounds a live
   guest to one stale image set, but a guest *renamed or deleted from the module tree* leaves
   a directory nothing else will ever clean — the only unbounded source of orphans, since
   there is only one guest that could leave one behind.
5. **The workspaces directory is outside all of this.** `/var/lib/permafrost-workspaces` is not
   in the state directory, so `ExecStopPost` (`rm -rf` of the state directory) and
   `permafrost-gc` (which deletes every directory below `/var/lib/permafrost/` that has no
   active unit) never touch it. The runner makes the top two levels, as root, at each launch
   and never recurses into what a slot wrote.

### Discovery

`nix run .#status` prints the guest with its IP, vsock CID, tap device and live unit state.

```
GUEST         IP               CID   TAP                STATE
permafrost    192.168.33.10    10    microvm-pf         active
```

`machinectl` is not usable for this. microvm.nix's `lib/runner.nix` notes that NSS resolution
works for containers but not VMs, because machined's `GetAddresses` needs container namespaces
to enumerate IPs — it would list the VM without its address. The address is static in
`permafrost.identity`, so the row is read straight from the guest's own configuration.

---

## Overlay & Package Pipeline

`modules/flake/nixpkgs.nix` applies **no overlays**. The two it used to carry —
`overlays/python-mcp.nix`, which patched `fastmcp`, `fakeredis`, `pydocket` and `mcp-nixos`
into building, and `mcp-servers-nix.overlays.default`, which supplied the server
derivations — existed only so MCP servers could run inside the guest. No MCP server runs
there any more; `modules/harness/mcp.nix` declares the address of a LAN gateway instead.
Both overlays and the `mcp-servers-nix` input came out with them.

What the file still does is give every `perSystem` and the guest one shared `pkgs`
instance, configured once with `allowUnfree`, rather than paying for a second nixpkgs
evaluation on every `nix build`.

One overlay remains in the repo, `overlays/cloud-hypervisor-graphics.nix`, and it is not
applied here. It is applied conditionally — only when `permafrost.gui = true` — from
`modules/guest/launch-runner.nix`, since it pins `cloud-hypervisor` itself to a source build
and would otherwise force every launch to build it from scratch instead of taking nixpkgs's
cached binary.

---

## GUI Passthrough

The default transport is **waypipe over SSH**, which involves none of the machinery
below: `waypipe --no-gpu ssh -t agent@192.168.33.10 bash -l` proxies the Wayland protocol over the SSH
connection, needing only the binary on both ends. It is installed on the host
(`modules/host/bridge.nix`) and on the guest (`modules/guest/base.nix`), unconditionally.

What is *not* possible is sharing the host's Wayland socket over virtiofs: virtiofs
exports an `AF_UNIX` socket as an inode but has no socket proxying, so a guest
`connect()` on it can never reach the host listener.

The second path, `permafrost.gui = true` in `modules/guest/identity.nix` (off by default,
see `docs/usage.md` for why), uses virtio-gpu. microvm.nix's cloud-hypervisor
`preStart` runs `crosvm device gpu` on the
host — itself an ordinary Wayland client of the invoking session's compositor —
and hands the VM a vhost-user GPU device. In the guest, `wayland-proxy-virtwl`
(`modules/guest/graphics.nix`) runs as a systemd **user** service, allocating buffers from `/dev/dri/renderD128`
(provided by `virtio_gpu`, so no `/dev/dri` passthrough is needed) and serving
`/run/user/1000/wayland-1`. Being a user service, it is reachable from any later
session, which is what makes GUI-over-SSH work.

This requires a live compositor in the launching session, so GUI is only reachable through
the JIT runner (`nix run .#permafrost`), never through the declarative
`microvm.vms` path — `modules/guest/launch-fleet.nix` deliberately ignores
`permafrost.gui` because a system unit has no compositor to attach to. Rendering is Mesa llvmpipe; no hardware GPU is exposed.

```mermaid
graph LR
    subgraph HOST["Host"]
        COMP["Compositor<br/>$WAYLAND_DISPLAY"]
        CROSVM["crosvm device gpu<br/>(vhost-user, gpu.sock)"]
    end

    subgraph GUEST["permafrost, launched with gui = true"]
        VGPU["virtio_gpu<br/>/dev/dri/renderD128"]
        PROXY["wayland-proxy-virtwl<br/>(systemd user service)"]
        G_WL["/run/user/1000/<br/>wayland-1 + Xwayland :0"]
        ELECTRON["Electron App<br/>(Mesa llvmpipe)"]
        SSH["ssh session"]

        VGPU --> PROXY --> G_WL --> ELECTRON
        SSH --> ELECTRON
    end

    COMP --> CROSVM --> VGPU

    style HOST fill:#0f3460,color:#fff
    style GUEST fill:#533483,color:#fff
    style ELECTRON fill:#06d6a0,color:#000,stroke-width:2px
```

The diagram above is the opt-in `gui = true` path. The default is simpler: waypipe
carries the Wayland protocol over the SSH connection itself, so no virtio-gpu,
crosvm, or patched hypervisor is involved on either side.

---

## Dual Execution Modes

The same set of `flake.lib.guestModules` powers two different execution paths, so a guest is
identical however it was started — only the launch module and the shares it can populate
differ. **Runner mode** (`nix run .#permafrost`) is for a developer running the guest on any
NixOS machine. **Fleet mode** (`nixosConfigurations.permafrost-host`, `microvm.vms.permafrost`)
is for deploying a dedicated host that starts the guest as a persistent systemd service.

```mermaid
graph TD
    LIST["module-list.nix<br/>flake.lib.guestModules<br/>(guest-* and harness-* modules)"]

    subgraph RUNNERMODE["Runner Mode: nix run .#permafrost"]
        RUN["guest/launch-runner.nix<br/>flake.modules.nixos.launch-runner"]
        GCFG["guest/configuration.nix<br/>nixosConfigurations.permafrost"]
        SCRIPT["_pkgs/runner.nix<br/>writeShellScriptBin"]
        JIT["JIT bridge + NAT + virtiofsd<br/>+ ssh keys harvested from the agent"]
        SD_RUN["systemd-run transient unit<br/>(hardened; virtiofsd as root)"]
        CHV1["cloud-hypervisor<br/>(setpriv to microvm)"]
    end

    subgraph FLEETMODE["Fleet Mode: nixosConfigurations.permafrost-host"]
        FLT["guest/launch-fleet.nix<br/>flake.modules.nixos.launch-fleet"]
        HFLEET["host/fleet.nix<br/>microvm.vms.permafrost"]
        HOST_SVC["microvm-permafrost.service<br/>(persistent, no ssh-key harvest)"]
        CHV2["cloud-hypervisor<br/>(User=microvm)"]
    end

    LIST --> GCFG
    LIST --> HFLEET
    RUN --> GCFG --> SCRIPT --> JIT --> SD_RUN --> CHV1
    FLT --> HFLEET --> HOST_SVC --> CHV2

    style LIST fill:#f77f00,stroke:#d62828,color:#fff,stroke-width:3px
    style RUNNERMODE fill:#4361ee22,stroke:#4361ee
    style FLEETMODE fill:#7209b722,stroke:#7209b7
```

The two paths differ in exactly what each `launch-*` module contributes: `launch-runner.nix`
spins up a virtiofsd per share against sockets in a systemd `RuntimeDirectory` and,
runner-only, harvests ssh public keys from the launching user's agent into a share of their
own; `launch-fleet.nix` runs virtiofsd on the host itself and shares real host paths, with no
ssh-key share at all — a fleet-started guest is reachable only over the serial console unless
something else puts a key in `~agent/.ssh/authorized_keys`. `permafrost.gui` is silently
ignored by the fleet path for the reason given under GUI Passthrough above. The tap naming
described under Network Architecture applies to both paths identically, since both build
their tap from the same `permafrost.identity.tapId` option.

Both paths also carry the **workspaces share** of the factory slots, with the same tag
(`factory_ws`), the same mount point in the guest and the same virtiofsd flags (the id map of
`modules/_lib/slots.nix`), and only the host half differs:

```mermaid
graph LR
    SLOT["slot f-slotN<br/>uid 2000+N"] --> BIND["bind mount<br/>~/workspaces"]
    BIND --> MNT["/mnt/factory/workspaces<br/>(root 0700 parent)"]
    MNT -->|"virtiofs, uid map<br/>2000+N to 2000000000+N"| DIR["host directory<br/>/var/lib/permafrost-workspaces"]
    DIR -->|"read-only bind,<br/>nosymfollow"| VIEW["/srv/permafrost-workspaces<br/>(group reader)"]
    RUNNER["runner mode:<br/>install -d as root,<br/>safe_dir first"] -.-> DIR
    FLEET["fleet mode:<br/>tmpfiles rules of<br/>host/workspaces.nix"] -.-> DIR
```

In runner mode the script makes the directories as root before the guest starts and runs one more
virtiofsd; in fleet mode `host/workspaces.nix` makes them with `tmpfiles` and the share has
`posixAcl = false` and `extraArgs`, because virtiofsd refuses the map together with ACLs. The
directory is not in the state directory, so neither `ExecStopPost` nor `nix run .#gc` removes it.

The option `permafrost.host.autostart` (default `false`, `host/fleet.nix`) makes the host start
the fleet guest at boot. The fleet guest has no `launch` or `ssh_keys` share, so it cannot get a
tailnet key, a dsh secret or the keys of an agent: a host that starts the guest with the runner
does not use the option and needs a boot unit that starts the runner.
