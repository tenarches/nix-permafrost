# The JIT launcher: `nix run .#permafrost [run|start|stop|status]`.
#
# Everything the guest needs on the host is created at launch and reclaimed when
# the unit stops — the bridge, the NAT rules, the tap, one virtiofsd per share,
# the ssh keys harvested from the launching user's agent, and the ephemeral disk
# images. Nothing is left behind on a clean exit, a crash, or a SIGKILL.
#
# The launcher and the virtiofsd backends run as root. cloud-hypervisor runs as
# the unprivileged `microvm` user with no capabilities and no_new_privs, except
# with permafrost.gui on (see vmmExec).
{
  pkgs,
  nixos,
  sshConfig,
}:

let
  inherit (pkgs) lib;
  shareLib = import ../_lib/shares.nix;
  slotLib = import ../_lib/slots.nix;

  cfg = nixos.config.permafrost;
  inherit (cfg) identity;
  inherit (cfg) shares;
  slotCfg = cfg.slots;
  ws = slotCfg.workspaces;
  wsPath = lib.escapeShellArg ws.hostPath;
  readerGid = toString (slotLib.readerGid slotCfg);

  # The virtiofsd line is inside the single-quoted LAUNCH_COMMAND below, so
  # nothing that goes into it may hold a single quote.
  wsFlags = lib.escapeShellArgs (slotLib.virtiofsdArgs slotCfg);
  wsSocket = "$SOCKET_DIR/${slotLib.shareTag}.sock";
  wsLine =
    assert lib.assertMsg (
      !lib.hasInfix "'" "${wsFlags}${ws.hostPath}"
    ) "the workspaces flags or path hold a single quote";
    ''${pkgs.virtiofsd}/bin/virtiofsd --socket-path "${wsSocket}" --shared-dir "${ws.hostPath}" --sandbox namespace ${wsFlags} &'';

  # The host directories behind the workspaces share. The tree is made here, as
  # root, before the guest starts: slot n owns `<hostPath>/<slot>` as the host
  # id of the id map, and the reader group may enter it. Only these two levels
  # are touched, never what is inside.
  wsSetup = lib.concatStringsSep "\n" (
    [
      "safe_dir ${wsPath}"
      "${pkgs.coreutils}/bin/install -d -m 0750 -o 0 -g ${readerGid} ${wsPath}"
    ]
    ++ lib.concatMap (
      n:
      let
        dir = lib.escapeShellArg "${ws.hostPath}/${slotLib.name slotCfg n}";
      in
      [
        "safe_dir ${dir}"
        "${pkgs.coreutils}/bin/install -d -m 2750 -o ${toString (slotLib.hostUid slotCfg n)} -g ${readerGid} ${dir}"
        "${pkgs.coreutils}/bin/chmod 2750 ${dir}"
      ]
    ) (lib.range 1 slotCfg.count)
  );

  # Host-side home for this guest's ephemeral disk images. Must match stateDir in
  # modules/guest/base.nix, which keys it on the guest's name.
  stateDir = "/var/lib/permafrost/${identity.name}";

  inherit (nixos.config.microvm) declaredRunner;

  # The unprivileged account cloud-hypervisor runs as. The host provides it:
  # group `microvm`, which owns the sockets below, plus supplementary `kvm`
  # for /dev/kvm. microvm.nix's tap-up creates the tap owned by the same name.
  vmmUser = "microvm";

  # Every socket cloud-hypervisor connects to. The VMM opens them after its
  # privileges are dropped, so each one is handed to the vmmUser group.
  shareSockets = [
    "$SOCKET_DIR/ro-store.sock"
    "$SOCKET_DIR/ssh.sock"
    "$SOCKET_DIR/launch.sock"
  ]
  ++ lib.optional ws.enable wsSocket
  ++ map (s: "$SOCKET_DIR/${shareLib.tag s}.sock") shares;

  # With graphics on, microvm.nix's preStart starts crosvm against the
  # launching user's Wayland socket in their 0700 /run/user/<uid>, which only
  # root can reach, so the VMM keeps root on that path.
  vmmExec =
    if cfg.gui then
      "${declaredRunner}/bin/microvm-run"
    else
      "${pkgs.util-linux}/bin/setpriv --reuid=${vmmUser} --regid=${vmmUser} --init-groups --no-new-privs --inh-caps=-all --bounding-set=-all -- ${declaredRunner}/bin/microvm-run";
in

pkgs.writeShellScriptBin identity.name ''
  set -e
  COMMAND="''${1:-run}"
  [ $# -gt 0 ] && shift

  # 1. Environment Detection
  if [ -n "$SUDO_USER" ]; then
    REAL_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
  else
    REAL_HOME=$(getent passwd "$USER" | cut -d: -f6)
  fi

  HOST_XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/1000}"
  HOST_WAYLAND_DISPLAY="''${WAYLAND_DISPLAY:-wayland-0}"
  if [ ! -S "$HOST_XDG_RUNTIME_DIR/$HOST_WAYLAND_DISPLAY" ]; then
    PROBED_SOCKET=$(ls $HOST_XDG_RUNTIME_DIR/wayland-* 2>/dev/null | head -n1)
    [ -S "$PROBED_SOCKET" ] && HOST_WAYLAND_DISPLAY=$(basename "$PROBED_SOCKET")
  fi

  ${lib.optionalString cfg.gui ''
    # Fail fast rather than hang. microvm.nix's preStart backgrounds
    #   crosvm device gpu --wayland-sock $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY
    # and then spins in `while ! [ -S gpu.sock ]`, so with no compositor to
    # attach to crosvm exits and that loop never terminates.
    if [ ! -S "$HOST_XDG_RUNTIME_DIR/$HOST_WAYLAND_DISPLAY" ]; then
      echo "Error: permafrost.gui is on but no Wayland compositor was found." >&2
      echo "  Looked for: $HOST_XDG_RUNTIME_DIR/$HOST_WAYLAND_DISPLAY" >&2
      echo "  Launch from a graphical session, and use 'sudo -E' so that" >&2
      echo "  XDG_RUNTIME_DIR and WAYLAND_DISPLAY survive into the runner." >&2
      echo "  For a headless host, set permafrost.gui = false in modules/guest/identity.nix." >&2
      exit 1
    fi
    echo "Warning: permafrost.gui is on, so cloud-hypervisor runs as root, not as microvm." >&2
    echo "  crosvm needs the Wayland socket in the launching user's /run/user/<uid>." >&2
  ''}

  # 2. Lifecycle & Path Configuration
  # We use Systemd RuntimeDirectory for "pure" automatic cleanup of all sockets/pids
  RUNTIME_NAME="microvm-${identity.name}"
  SOCKET_DIR="/run/$RUNTIME_NAME"
  UNIT_NAME="microvm-${identity.name}"
  STATE_DIR="${stateDir}"
  BRIDGE="microbr"
  GATEWAY_IP="${identity.gateway}"
  TAP_ID="microvm-${identity.tapId}"

  # 3. JIT Credential Collection
  # We collect keys BEFORE the systemd-run isolation block
  # We use a shared directory pattern recommended by microvm.nix
  SSH_KEYS_DIR="$SOCKET_DIR/ssh-keys"
  mkdir -p "$SSH_KEYS_DIR"
  chmod 755 "$SSH_KEYS_DIR"

  if [ -n "$SUDO_USER" ] && [ -z "$SSH_AUTH_SOCK" ]; then
    # Try to find the user's agent if they forgot sudo -E. The list is
    # ordered by preference and matched exactly rather than by glob:
    # permafrost-agent.sock sits in the same directory and holds the
    # agentic key, so a wildcard could enrol that key for interactive
    # login — and for root — inverting the isolation the two-agent split
    # exists to provide. Only the personal agent belongs here.
    USER_RUNTIME_DIR="/run/user/$(id -u "$SUDO_USER")"
    for CANDIDATE in \
      ssh-tpm-agent.sock \
      gnupg/S.gpg-agent.ssh \
      ssh-agent.socket \
      keyring/ssh; do
      if [ -S "$USER_RUNTIME_DIR/$CANDIDATE" ]; then
        export SSH_AUTH_SOCK="$USER_RUNTIME_DIR/$CANDIDATE"
        echo "Auto-detected SSH agent for $SUDO_USER at $SSH_AUTH_SOCK"
        break
      fi
    done
  fi

  # Whichever agent we ended up with — probed or inherited through
  # sudo -E — decides who can log in, because authorized_keys is just
  # its public halves. The permafrost agent holds only the agentic key,
  # which is not enrolled for interactive login.
  case "$SSH_AUTH_SOCK" in
    */permafrost-agent.sock)
      echo "Warning: SSH_AUTH_SOCK points at the permafrost agent." >&2
      echo "  Only the agentic key will be enrolled in authorized_keys, so your" >&2
      echo "  interactive login will likely be rejected. Launch from a session on" >&2
      echo "  the personal agent (ssh-tpm-agent.sock) instead." >&2
      ;;
  esac

  # For the agent user only. Enrolling these for root as well used to be the
  # convenience path, and it was also a way back to root from inside the
  # guest: the forwarded agent can reach sshd on localhost, so a bare key in
  # root's authorized_keys made `ssh root@localhost` an escalation. Root now
  # authenticates by certificate instead — see modules/guest/ssh-ca.nix — and
  # a certificate is not something the guest can mint for itself.
  if [ -n "$SSH_AUTH_SOCK" ]; then
    ssh-add -L > "$SSH_KEYS_DIR/agent" 2>/dev/null || true
  fi
  if [ -n "$AGENT_PUBKEYS" ]; then
    echo "$AGENT_PUBKEYS" >> "$SSH_KEYS_DIR/agent"
  fi
  chmod 644 "$SSH_KEYS_DIR"/* || true

  # 3b. Host-side client config
  #
  # Installed here rather than left to the operator: it is derived from the
  # same configuration the guest is built from, so writing it at launch is what
  # keeps the two from drifting, and the launching user's uid resolves the
  # agent socket path without anyone having to set a variable.
  #
  # A pre-existing file that we did not write is moved aside, once, rather
  # than clobbered.
  if [ -n "$SUDO_USER" ]; then
    SSH_CONF="$REAL_HOME/.ssh/config.d/13-permafrost.conf"
    SUDO_GROUP=$(id -gn "$SUDO_USER")
    ${pkgs.coreutils}/bin/install -d -o "$SUDO_USER" -g "$SUDO_GROUP" -m 700 \
      "$REAL_HOME/.ssh" "$REAL_HOME/.ssh/config.d"

    SKIP_SSH_CONF=""
    if [ -e "$SSH_CONF" ] && ! ${pkgs.gnugrep}/bin/grep -qF "Managed by nix-permafrost" "$SSH_CONF"; then
      if [ -e "$SSH_CONF.bak" ]; then
        # Backed up once already, so this is a later hand-edit. Losing it
        # silently is worse than leaving the config stale.
        echo "Warning: $SSH_CONF is hand-edited and $SSH_CONF.bak already exists." >&2
        echo "  Leaving both untouched. Delete or restore one of them to let" >&2
        echo "  permafrost manage this file again." >&2
        SKIP_SSH_CONF=1
      else
        ${pkgs.coreutils}/bin/mv "$SSH_CONF" "$SSH_CONF.bak"
        echo "Kept your existing ssh config as $SSH_CONF.bak; permafrost now manages $SSH_CONF." >&2
      fi
    fi

    NEW_CONF=$(${sshConfig}/bin/permafrost-ssh-config "/run/user/$(id -u "$SUDO_USER")")
    if [ -z "$SKIP_SSH_CONF" ] && [ "$NEW_CONF" != "$(${pkgs.coreutils}/bin/cat "$SSH_CONF" 2>/dev/null)" ]; then
      printf '%s\n' "$NEW_CONF" > "$SSH_CONF"
      ${pkgs.coreutils}/bin/chown "$SUDO_USER:$SUDO_GROUP" "$SSH_CONF"
      chmod 600 "$SSH_CONF"
      echo "Updated $SSH_CONF from the guest's configuration."
    fi
  fi

  # 3c. JIT tailnet auth key for the guest.
  #
  # Optional and never fatal. The guest always carries the tailscale unit and
  # decides at boot whether it applies: a key here means it joins the tailnet
  # and serves the web UI there, an empty directory means it stays off the
  # tailnet and the UI is reachable through `ssh -L` as before.
  #
  # Minted here rather than in the guest on purpose. The guest runs coding
  # agents with their sandboxes off; an OAuth client secret in it would let
  # anything running there mint tagged nodes for as long as the secret is
  # valid. Minting on the host means the guest receives one key that is
  # single-use, ephemeral, pre-authorised and expires in minutes — by the time
  # anything in the guest could read it, it has been spent, and the guest never
  # talks to the Tailscale API at all.
  #
  # The OAuth client is read with secretspec as the *launching user*, not root:
  # the runner is under sudo, and the user's keyring or password manager is
  # theirs. Overridable without a rebuild, because the tag and tailnet are
  # policy that lives in the admin console rather than here.
  TS_TAG="''${TS_TAG:-tag:permafrost-guest}"
  TS_TAILNET="''${TS_TAILNET:--}"
  TS_KEY_TTL="''${TS_KEY_TTL:-300}"
  LAUNCH_DIR="$SOCKET_DIR/launch"

  read_secret() {
    if [ -z "$SUDO_USER" ]; then
      ${pkgs.secretspec}/bin/secretspec get -f ${../../secretspec.toml} --reason "$2" "$1" 2>/dev/null
      return
    fi
    USER_UID=$(id -u "$SUDO_USER")
    ${pkgs.sudo}/bin/sudo -u "$SUDO_USER" -H \
      env XDG_RUNTIME_DIR="/run/user/$USER_UID" \
          DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$USER_UID/bus" \
      ${pkgs.secretspec}/bin/secretspec get -f ${../../secretspec.toml} --reason "$2" "$1" 2>/dev/null
  }

  issue_tailnet_key() {
    TS_CLIENT_ID=$(read_secret TS_OAUTH_CLIENT_ID "mint a single-use tailnet auth key for the guest launch") || TS_CLIENT_ID=""
    TS_CLIENT_SECRET=$(read_secret TS_OAUTH_CLIENT_SECRET "mint a single-use tailnet auth key for the guest launch") || TS_CLIENT_SECRET=""

    if [ -z "$TS_CLIENT_ID" ] || [ -z "$TS_CLIENT_SECRET" ]; then
      echo "No Tailscale OAuth client found; the guest will stay off the tailnet." >&2
      echo "  Store them in pass as tailscale/sandbox_client_id and" >&2
      echo "  tailscale/sandbox_client_secret, and unlock your GPG key first." >&2
      return 0
    fi

    # Secrets go to curl on stdin (--config), never argv, so nothing shows in
    # `ps`.
    TOKEN_RESPONSE=$(printf '%s\n' \
      "data-urlencode = \"client_id=$TS_CLIENT_ID\"" \
      "data-urlencode = \"client_secret=$TS_CLIENT_SECRET\"" \
      'data-urlencode = "grant_type=client_credentials"' |
      ${pkgs.curl}/bin/curl -sS --max-time 15 --config - https://api.tailscale.com/api/v2/oauth/token
    ) || {
      echo "Tailscale API unreachable; the guest will stay off the tailnet." >&2
      return 0
    }

    TS_TOKEN=$(echo "$TOKEN_RESPONSE" | ${pkgs.jq}/bin/jq -r '.access_token // empty')
    if [ -z "$TS_TOKEN" ]; then
      echo "Tailscale refused the OAuth client; the guest will stay off the tailnet." >&2
      echo "  $(echo "$TOKEN_RESPONSE" | ${pkgs.jq}/bin/jq -rc '.message // .error // .' 2>/dev/null)" >&2
      return 0
    fi

    KEY_REQUEST=$(${pkgs.jq}/bin/jq -n --arg tag "$TS_TAG" --argjson ttl "$TS_KEY_TTL" '{
      capabilities: { devices: { create: {
        reusable: false, ephemeral: true, preauthorized: true, tags: [$tag]
      } } },
      expirySeconds: $ttl
    }')
    KEY_RESPONSE=$(printf 'header = "Authorization: Bearer %s"\n' "$TS_TOKEN" |
      ${pkgs.curl}/bin/curl -sS --max-time 15 --config - \
        -H "Content-Type: application/json" -d "$KEY_REQUEST" \
        "https://api.tailscale.com/api/v2/tailnet/$TS_TAILNET/keys"
    ) || {
      echo "Tailscale API unreachable; the guest will stay off the tailnet." >&2
      return 0
    }

    TS_KEY=$(echo "$KEY_RESPONSE" | ${pkgs.jq}/bin/jq -r '.key // empty')
    if [ -z "$TS_KEY" ]; then
      echo "Tailscale refused to mint an auth key; the guest will stay off the tailnet." >&2
      echo "  $(echo "$KEY_RESPONSE" | ${pkgs.jq}/bin/jq -rc '.message // .' 2>/dev/null)" >&2
      echo "  Check the OAuth client owns $TS_TAG and has the auth_keys scope." >&2
      return 0
    fi

    # One name per launching host, so guests started on different hosts do not
    # contend for the bare name and each keeps a stable URL. Every guest shares
    # the same OS hostname by design; this is the only thing that differs.
    NODE_NAME="${identity.name}-$(${pkgs.coreutils}/bin/tr 'A-Z._' 'a-z--' < /proc/sys/kernel/hostname | ${pkgs.coreutils}/bin/tr -cd 'a-z0-9-')"

    printf '%s' "$TS_KEY" > "$LAUNCH_DIR/authkey"
    printf '%s' "$NODE_NAME" > "$LAUNCH_DIR/hostname"
    chmod 0600 "$LAUNCH_DIR/authkey" "$LAUNCH_DIR/hostname"
    echo "Minted a single-use tailnet auth key for $NODE_NAME ($TS_TAG, valid $TS_KEY_TTL s)."
  }

  # 3d. The dsh browser-session secret.
  #
  # dsh signs the cookie that keeps a browser logged in with a secret it keeps
  # in ~/.dsh/.credentials.yaml, and the guest's home is a fresh volume every
  # boot, so without help a new secret is minted each launch and every browser
  # has to redeem a new launch token. Supplying the same secret each time lets
  # the cookie outlive the guest (dsh's cookie lifetime, 30 days by default).
  #
  # Optional and never fatal: with no entry, dsh mints its own as before.
  # Validated here because dsh rejects a malformed record at startup, and a
  # web UI that will not start is a worse failure than one that logs you out.
  # The secret must decode from base64url to exactly 32 bytes; 43 characters
  # carry 258 bits, so the last one must have its two spare bits clear, which
  # limits it to the 16 characters below. `basenc --base64url | tr -d =` on 32
  # random bytes always produces one.
  deliver_session_secret() {
    SESSION_SECRET=$(read_secret DSH_SESSION_SECRET "seed the dsh browser-session secret for the guest launch") || SESSION_SECRET=""

    if [ -z "$SESSION_SECRET" ]; then
      echo "No dsh session secret found; browsers will need a new launch token every boot." >&2
      echo "  Store one in pass as dsh/session_secret:" >&2
      echo "  head -c 32 /dev/urandom | basenc --base64url | tr -d '=' | pass insert -m dsh/session_secret" >&2
      return 0
    fi

    if ! printf '%s' "$SESSION_SECRET" | ${pkgs.gnugrep}/bin/grep -qE '^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$'; then
      echo "dsh/session_secret is not 43 base64url characters encoding 32 bytes; ignoring it." >&2
      return 0
    fi

    printf '%s' "$SESSION_SECRET" > "$LAUNCH_DIR/session_secret"
    chmod 0600 "$LAUNCH_DIR/session_secret"
    echo "Seeded the dsh browser-session secret; cookies will survive a relaunch."
  }

  # 3e. Directories of the workspaces share.
  #
  ${slotLib.safeDir pkgs.coreutils}

  case "$COMMAND" in
    status)
      if systemctl is-active --quiet "$UNIT_NAME"; then
        echo "Status: RUNNING"
        echo "IP:     ${identity.ip}"
        echo "CID:    ${toString identity.vsockCid}"
        echo "Runtime: $SOCKET_DIR"
      else
        echo "Status: STOPPED"
      fi
      exit 0
      ;;
    stop)
      echo "Stopping $UNIT_NAME..."
      systemctl stop "$UNIT_NAME"
      exit 0
      ;;
    run|start)
      if ! getent passwd ${vmmUser} >/dev/null; then
        echo "Error: the host has no '${vmmUser}' user, which cloud-hypervisor runs as." >&2
        echo "  Declare a system user '${vmmUser}' with primary group '${vmmUser}' and" >&2
        echo "  supplementary group 'kvm' in the host's NixOS configuration." >&2
        exit 1
      fi

      # Take the lock before the is-active check, otherwise two concurrent
      # launches can both pass the check and then race the preStart wipe of
      # the disk images. The fd is held for the life of the script.
      ${pkgs.coreutils}/bin/mkdir -p "$STATE_DIR"
      exec 9>"$STATE_DIR/.lock"
      if ! ${pkgs.util-linux}/bin/flock -n 9; then
        echo "Error: another launch of ${identity.name} is already in progress."
        exit 1
      fi
      if systemctl is-active --quiet "$UNIT_NAME"; then
        echo "Error: $UNIT_NAME is already running."
        exit 1
      fi
      # microvm-run creates and wipes the disk images here as the VMM user.
      ${pkgs.coreutils}/bin/chown ${vmmUser}:${vmmUser} "$STATE_DIR"

      # Always created, even when minting does not happen: the share is
      # declared unconditionally in the guest, so the directory behind it has
      # to exist. Empty is how the guest learns to stay off the tailnet.
      mkdir -p "$LAUNCH_DIR"
      chmod 700 "$LAUNCH_DIR"
      issue_tailnet_key
      deliver_session_secret
      ${lib.optionalString ws.enable wsSetup}
      ;;
    *)
      echo "Usage: $0 {run|start|stop|status}"
      exit 1
      ;;
  esac

  echo "Initializing Pure Sandbox Lifecycle for ${identity.name}..."
  echo "Runtime Directory: $SOCKET_DIR"

  # 3. JIT Networking Setup
  if ! ip link show "$BRIDGE" >/dev/null 2>&1; then
    ip link add name "$BRIDGE" type bridge
    ip addr add "$GATEWAY_IP/24" dev "$BRIDGE"
    ip link set "$BRIDGE" up
  fi

  ${pkgs.procps}/bin/sysctl -w net.ipv4.ip_forward=1 >/dev/null
  EXT_IF=$(ip route | grep default | awk '{print $5}' | head -n1)

  # Idempotent NAT — check-then-add, and rules are never removed on cleanup, so
  # a second launch neither duplicates them nor tears down a live one.
  if [ -n "$EXT_IF" ]; then
    ${pkgs.iptables}/bin/iptables -t nat -C POSTROUTING -s 192.168.33.0/24 -o "$EXT_IF" -j MASQUERADE 2>/dev/null || \
      ${pkgs.iptables}/bin/iptables -t nat -A POSTROUTING -s 192.168.33.0/24 -o "$EXT_IF" -j MASQUERADE
    ${pkgs.iptables}/bin/iptables -C FORWARD -i "$BRIDGE" -j ACCEPT 2>/dev/null || \
      ${pkgs.iptables}/bin/iptables -A FORWARD -i "$BRIDGE" -j ACCEPT
    ${pkgs.iptables}/bin/iptables -C FORWARD -o "$BRIDGE" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
      ${pkgs.iptables}/bin/iptables -A FORWARD -o "$BRIDGE" -m state --state RELATED,ESTABLISHED -j ACCEPT
  fi

  # NOTE: image cleanup is NOT done here. A shell trap only fires in "run" mode
  # and never on SIGKILL or host power loss. It is an ExecStopPost property on
  # the unit instead (see RUN_ARGS), which systemd runs whenever the unit stops.

  # The tap is created before launch, owned by the VMM user, so cloud-hypervisor
  # opens it without CAP_NET_ADMIN. microvm.nix's tap-up sets the flags the
  # hypervisor expects (vnet_hdr, multi_queue) and brings the link up; the unit
  # deletes the tap with tap-down when it stops.
  ${declaredRunner}/bin/tap-up
  ip link set "$TAP_ID" master "$BRIDGE"

  # 4. Process Launch Wrapper
  # We wrap everything in a systemd-run service to ensure RuntimeDirectory cleanup works
  # regardless of how the script or VM exits.

  LAUNCH_COMMAND='
    # Start virtiofsd backends
    ${pkgs.virtiofsd}/bin/virtiofsd --socket-path "'$SOCKET_DIR'/ro-store.sock" --shared-dir /nix/store --sandbox namespace &
    ${pkgs.virtiofsd}/bin/virtiofsd --socket-path "'$SOCKET_DIR'/ssh.sock" --shared-dir "'$SSH_KEYS_DIR'" --sandbox namespace &
    ${pkgs.virtiofsd}/bin/virtiofsd --socket-path "'$SOCKET_DIR'/launch.sock" --shared-dir "'$LAUNCH_DIR'" --sandbox namespace &
    ${lib.optionalString ws.enable wsLine}

    ${lib.concatMapStringsSep "\n" (s: ''
      ${pkgs.coreutils}/bin/mkdir -p "$REAL_HOME/${s.host}"
      ${pkgs.virtiofsd}/bin/virtiofsd --socket-path "$SOCKET_DIR/${shareLib.tag s}.sock" --shared-dir "$REAL_HOME/${s.host}" --sandbox namespace &
    '') shares}

    # Wait for backend readiness
    echo "Waiting for virtiofsd backends..."
    while [ ! -S "$SOCKET_DIR/ro-store.sock" ]; do ${pkgs.coreutils}/bin/sleep 0.1; done
    while [ ! -S "$SOCKET_DIR/ssh.sock" ]; do ${pkgs.coreutils}/bin/sleep 0.1; done
    while [ ! -S "$SOCKET_DIR/launch.sock" ]; do ${pkgs.coreutils}/bin/sleep 0.1; done
    ${lib.optionalString ws.enable ''while [ ! -S "${wsSocket}" ]; do ${pkgs.coreutils}/bin/sleep 0.1; done''}
    ${lib.concatMapStringsSep "\n" (
      s: ''while [ ! -S "$SOCKET_DIR/${shareLib.tag s}.sock" ]; do ${pkgs.coreutils}/bin/sleep 0.1; done''
    ) shares}

    # Hand the sockets and the runtime directory to the VMM group. The
    # hypervisor creates its API and vsock sockets in the runtime directory.
    # launch/ stays 0700 root, so the VMM cannot read the secrets in it.
    ${pkgs.coreutils}/bin/chgrp ${vmmUser} ${lib.concatMapStringsSep " " (s: ''"${s}"'') shareSockets}
    ${pkgs.coreutils}/bin/chmod 0660 ${lib.concatMapStringsSep " " (s: ''"${s}"'') shareSockets}
    ${pkgs.coreutils}/bin/chgrp ${vmmUser} "$SOCKET_DIR"
    ${pkgs.coreutils}/bin/chmod 0770 "$SOCKET_DIR"

    # Final VM Launch, as the VMM user unless graphics are on (see vmmExec).
    #
    # No socket flags here: microvm.nix bakes them into microvm-run and that
    # script never forwards "$@" — it sets `runtime_args=` and leaves it
    # empty — so anything passed is silently dropped. The baked paths are
    # relative (`--api-socket permafrost.sock`, `--vsock ...socket=notify.vsock`),
    # which is why the unit sets WorkingDirectory below. Without it they
    # resolved against / and littered the host filesystem root.
    ${vmmExec}
  '

  RUN_ARGS=(
    --unit="$UNIT_NAME"
    --collect
    --service-type=exec
    --property="RuntimeDirectory=$RUNTIME_NAME"
    --property="RuntimeDirectoryPreserve=no"
    # microvm-run's baked socket paths are relative, so this is what decides
    # where they land. Pointing it at the RuntimeDirectory means they are
    # reclaimed with it rather than accumulating at /.
    --property="WorkingDirectory=$SOCKET_DIR"
    --property="Environment=PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
        pkgs.util-linux
        pkgs.openssh
      ]
    }"
    --property="Environment=REAL_HOME=$REAL_HOME"
    --property="Environment=HOST_XDG_RUNTIME_DIR=$HOST_XDG_RUNTIME_DIR"
    --property="Environment=HOST_WAYLAND_DISPLAY=$HOST_WAYLAND_DISPLAY"
    # microvm.nix's cloud-hypervisor preStart runs
    #   crosvm device gpu --wayland-sock $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY
    # verbatim, so it needs those exact names, not the HOST_* copies. The
    # unit runs as root, which can traverse the invoking user's 0700
    # /run/user/<uid>.
    --property="Environment=XDG_RUNTIME_DIR=$HOST_XDG_RUNTIME_DIR"
    --property="Environment=WAYLAND_DISPLAY=$HOST_WAYLAND_DISPLAY"
    --property="Environment=SOCKET_DIR=$SOCKET_DIR"
    --property="Environment=RUNTIME_NAME=$RUNTIME_NAME"
    --property="Environment=SSH_KEYS_DIR=$SSH_KEYS_DIR"
    --property="Environment=LAUNCH_DIR=$LAUNCH_DIR"
    --property="Environment=AGENT_PUBKEYS=$AGENT_PUBKEYS"
    --description="Permafrost VM: ${identity.name}"
    # Reclaim the ephemeral disk images whenever the unit stops — clean exit,
    # crash, or SIGKILL — in both run and start modes. preStart also wipes on
    # the next boot, so a host power loss leaves at most one stale image set,
    # reclaimed on the next launch or by `nix run .#gc`.
    --property="ExecStopPost=${pkgs.coreutils}/bin/rm -rf $STATE_DIR"
    --property="ExecStopPost=-${declaredRunner}/bin/tap-down"
    # Confinement for every process of the unit. The virtiofsd backends keep
    # root, so the options that would break them stay off: ProtectHome (the
    # home shares), PrivateDevices (/dev/kvm, /dev/net/tun), RestrictNamespaces
    # (virtiofsd --sandbox namespace), and any option that sets a device
    # allow-list. RestrictSUIDSGID also stops a guest from creating setuid
    # files on the host through a share.
    --property="NoNewPrivileges=yes"
    --property="PrivateTmp=yes"
    --property="ProtectSystem=full"
    --property="ProtectKernelModules=yes"
    --property="ProtectKernelLogs=yes"
    --property="ProtectControlGroups=yes"
    --property="RestrictSUIDSGID=yes"
    --property="LockPersonality=yes"
    --property="RestrictRealtime=yes"
    # Ask the guest to shut down instead of cutting its power. microvm.nix
    # ships this client: it PUTs vm.power-button on the hypervisor API socket
    # and then waits on $MAINPID, which systemd sets for ExecStop. The guest
    # has the matching ACPI button (PNP0C0C) and logind's default
    # HandlePowerKey=poweroff turns it into a real shutdown.
    #
    # Bounded rather than left at systemd's 90s default: if the guest ignores
    # the button, the normal SIGTERM/SIGKILL escalation still ends it, and
    # there is no reason to wait a minute and a half to find that out.
    --property="ExecStop=${declaredRunner}/bin/microvm-shutdown"
    --property="TimeoutStopSec=45s"
  )

  if [ "$COMMAND" = "run" ]; then
    systemd-run --pty --wait "''${RUN_ARGS[@]}" ${pkgs.bash}/bin/bash -c "$LAUNCH_COMMAND"
  else
    systemd-run "''${RUN_ARGS[@]}" ${pkgs.bash}/bin/bash -c "$LAUNCH_COMMAND"
    echo "${identity.name} started in background (unit: $UNIT_NAME)."
  fi
''
