#!/bin/bash
# xray-setup.sh — standalone Xray VLESS + TCP + REALITY + Vision installer
#
# Design (same rules as the Hy2 / AnyTLS standalone packages):
#   - One job only: one Xray REALITY+Vision inbound, its own systemd service
#     (xray-reality) and its own directory (/usr/local/etc/xray-reality).
#     It never touches existing sing-box / Xray installs or their configs.
#   - Xray-core is pinned to a fixed version and the release zip is verified
#     against the official .dgst SHA2-256 before anything is installed.
#   - UUID / REALITY keypair / shortId are generated on first run, saved to
#     state.env (0600), and reused on re-runs — re-running never rotates
#     credentials, so already-imported clients keep working.
#   - Three dest modes:
#       external (default): dest = files.pythonhosted.org:443 (Fastly, not in
#         any known script default pool), SNI = files.pythonhosted.org
#       self: your own domain (Cloudflare DNS-only / grey cloud is fine).
#         A local fallback HTTPS site (127.0.0.1:10443, python3) serves your
#         domain's real certificate; dest = 127.0.0.1:10443, SNI = domain.
#       both: install BOTH inbounds in the same Xray process — external on
#         XRAY_PORT (default 443) and self on XRAY_SELF_PORT (default 8443),
#         sharing one UUID / keypair / shortId; two client links are printed.
#         (One REALITY inbound carries exactly one dest, so "combined" means
#         two inbounds side by side, like v2ray-agent's combined install.)
#   - Certificate handling (self/both): existing certs are auto-detected
#     (XRAY_CERT/XRAY_KEY, ~/.acme.sh incl. _ecc, /etc/letsencrypt). If none
#     is found, one is issued automatically (Let's Encrypt, standalone
#     HTTP-01, ECC) — including installing acme.sh itself first when it is
#     missing. Disable all of that with XRAY_AUTO_CERT=0. For acme.sh-managed
#     certs the script also registers --install-cert into its own config dir
#     with a reload hook, so renewals land in place and restart the fallback
#     site automatically.
#   - One-shot like v2ray-agent: missing tools (curl/unzip/python3) are
#     installed via apt-get when possible, and if ufw is active the listen
#     port(s) are allowed through it. Cloud-panel security groups are the
#     one thing no script can open for you.
#   - minClientVer defaults to 26.0.0 (strict): only current-generation
#     Xray-core clients are accepted. sing-box based clients (Karing etc.,
#     which report an old hardcoded version) are rejected — that is the
#     point: old-shaped ClientHellos are statistically rarer and easier to
#     profile. If you still need Karing/sing-box clients, run with
#     XRAY_MIN_CLIENT_VER=1.0.0 to let them back in (a camouflage tradeoff,
#     not a crypto one: authentication still requires the REALITY keys).
#     Note: on Xray 26.10.31, omitting the field entirely enforces nothing,
#     so strictness has to be an explicit version, not an empty value.
#   - Optional Hysteria2 inbound (XRAY_HY2=on, since v1.6), served by the
#     SAME Xray process using the core's official solution: protocol
#     "hysteria" (version 2) over QUIC/TLS, Salamander obfuscation via
#     finalmask (the official replacement for the old in-protocol obfs),
#     plus an HTTP/3 masquerade proxy. Auth + obfs passwords are generated
#     once and kept in state. (v1.6.1: re-runs restart the service
#     explicitly — `systemctl enable --now` does not restart a running
#     unit, which once left a stale pre-Hy2 config serving in memory.) Certificate: the install's domain cert when
#     one exists (self/both, or XRAY_DOMAIN given), else a self-signed
#     cert (SNI www.bing.com) whose link carries pinSHA256. Needs core
#     >= 26.3.27. NOTE for Xray 26.x raw-JSON configs: allowInsecure was
#     REMOVED — pinning is now "pinnedPeerCertSha256" (a hex string);
#     share links are unaffected (clients translate pinSHA256 for you).
#   - Optional subscription hosting (v1.7, self/both modes): the local
#     fallback site also serves two generated files under a random token
#     path in its webroot — clash.yaml (a full Mihomo config) and
#     v2ray.txt (base64 share links) — so OpenClash / Clash Verge /
#     v2rayN can subscribe by URL, v2ray-agent style. Manage it from
#     xr menu item 10, or enable it non-interactively with XRAY_SUB=on.
#     The token is generated once and kept in state (SUB_TOKEN); the
#     files are refreshed at the end of every install/re-run while a
#     token exists. A standalone AnyTLS install found on the same
#     machine is folded into both files automatically.
#   - Network tuning (v1.8, XRAY_NET_TUNE): writes
#     /etc/sysctl.d/99-xray-net-tune.conf — rmem/wmem caps raised to
#     32 MiB with tcp_rmem/tcp_wmem maxima aligned (the stock 208 KiB
#     caps starve long-RTT links: at 150 ms RTT one TCP stream needs
#     ~19 MB of window to fill 1 Gbps), BBR + fq, tcp_mtu_probing,
#     TCP Fast Open, no slow-start-after-idle, tw_reuse.
#     tcp_notsent_lowat is deliberately NOT touched (pinning it to the
#     max removes backpressure and hurts bulk throughput). On by
#     default; the choice is kept in state (NET_TUNE) and re-applied
#     on every re-run — XRAY_NET_TUNE=off, or xr menu item 11, removes
#     the file again. Manage later from the xr menu.
#     The cap itself is XRAY_NET_TUNE_BUF (MiB, default 32, v1.8.1),
#     also kept in state (NET_TUNE_BUF) — lower it on small-memory
#     boxes; the caps are ceilings, not allocations, so 32 MiB suits
#     anything from 200 Mbps up (BDP at 150 ms RTT is ~19 MB).
#   - VLESS listen port choice (v1.9.4): XRAY_PORT picks the main
#     inbound's TCP port (default 443); a fresh interactive install asks
#     443-or-custom, non-interactive runs keep 443. The chosen port is
#     kept in state (PORT) and re-runs without XRAY_PORT keep it — they
#     no longer fall back to 443. Re-running with XRAY_PORT=<new> (or
#     xr menu item 14) switches the port in place: credentials are
#     KEPT (only the port changes), config + share links + subscription
#     files are regenerated, and clients must be updated to the new
#     port (in self mode the subscription URL's port changes too).
#     In both mode XRAY_PORT is the external inbound and
#     XRAY_SELF_PORT the self inbound; if the self port would collide
#     with the chosen main port and was not set explicitly, it is
#     auto-shifted to the next free candidate from 8443 upward.
#     The fallback site stays on 127.0.0.1:10443 — picking 10443 (or
#     80, needed by acme.sh renewals) for VLESS in self/both mode is
#     refused. Hy2 is UDP: the same number as a TCP VLESS port is NOT
#     a conflict.
#   - Random VLESS port (v1.9.5): XRAY_PORT=random (both mode:
#     XRAY_SELF_PORT=random for the self inbound), the fresh-install
#     prompt's option 3, or "r" in xr menu item 14 draws a random
#     high port instead of 443/custom. "Reliable" here means: drawn
#     from 20000-32766 (high, but below Linux's default ephemeral
#     range 32768+, so it cannot clash with this machine's own
#     outbound connections), skipping well-known service ports in
#     that range, the fallback site (10443), acme's 80, the other
#     inbound's port, the current port being switched away from, and
#     the recorded Hy2 hop range; each draw is verified free with ss
#     and redrawn when occupied (100 tries, then it errors out and
#     changes nothing). The DRAWN NUMBER is what lands in state
#     (PORT/SELF_PORT) — the word "random" is never recorded, so
#     re-runs without the env keep the drawn port and never redraw;
#     asking for random again draws a fresh one. Credentials, links
#     and subscriptions follow the normal v1.9.4 switch path. NOTE
#     the tradeoff: REALITY on a random high port is more conspicuous
#     than on 443 (which looks like ordinary HTTPS) — random is for
#     when 443 is taken or blocked, and the cloud panel must allow
#     the drawn TCP port.
#   - Hy2 port hopping (v1.9, XRAY_HY2_HOP=on): the core's hysteria
#     inbound listens on ONE UDP port; hopping is done at the OS level —
#     iptables REDIRECT maps the whole hop range (a per-install
#     random 8192-port block by default since v1.9.1) onto the listen
#     port, the same trick the official
#     Hysteria2 server uses internally. A generated helper script owns
#     the rules and a oneshot systemd unit (xray-hy2-hop) re-applies
#     them at boot. Clients learn the range from the share link's mport
#     parameter and the subscription's ports/hop-interval fields; the
#     listen port itself always works, so clients that ignore hopping
#     still connect. The choice and range are kept in state
#     (HY2_HOP / HY2_HOP_PORTS / HY2_HOP_INTERVAL); xr menu item 12
#     toggles it. NOTE: the cloud panel must allow the WHOLE UDP range,
#     not just the listen port.
#
# Usage:
#   sudo bash xray-setup.sh                      # external dest mode
#   sudo XRAY_DEST_MODE=self XRAY_DOMAIN=node.example.com bash xray-setup.sh
#   sudo XRAY_DEST_MODE=both XRAY_DOMAIN=node.example.com bash xray-setup.sh
#   sudo bash xray-setup.sh --print-link         # re-print client link only
#   sudo bash xray-setup.sh --sub-url            # print subscription URLs
#   sudo bash xray-setup.sh --uninstall          # remove this package only
#
# Env knobs:
#   XRAY_VERSION       core version: a version number, or "latest" for the
#                      newest GitHub release (default: the version pinned by
#                      this script; once a core is installed, its version is
#                      recorded in state and re-runs keep it — no silent
#                      downgrade after a manual core upgrade)
#   XRAY_PORT          VLESS listen port          (default: whatever state
#                      recorded, else 443; fresh interactive installs ask
#                      443 / custom / random. "random" draws a free high
#                      port in 20000-32766 (see header) and records the
#                      drawn number in state. In both mode this is the
#                      external inbound's port. Re-running with a
#                      different value switches the port, credentials
#                      kept — xr menu item 14 does the same
#                      interactively, "r" there means random)
#   XRAY_SELF_PORT     self inbound port in both mode (default: whatever
#                      state recorded, else 8443, auto-shifted if it would
#                      collide with XRAY_PORT; "random" draws like
#                      XRAY_PORT=random)
#   XRAY_DEST_MODE     external | self | both     (default external)
#   XRAY_DEST_HOST     external dest host         (default files.pythonhosted.org)
#   XRAY_DOMAIN        your domain (self mode, required there)
#   XRAY_CERT/XRAY_KEY explicit cert paths (self mode; else auto-detected)
#   XRAY_AUTO_CERT     1 = auto-issue via acme.sh when no cert is found
#                      (default 1); 0 = error out instead
#   XRAY_FALLBACK      python | nginx — fallback site implementation for
#                      self/both (default python; the choice is remembered
#                      in state). nginx runs as a dedicated instance under
#                      the same xray-fallback unit; if the script installs
#                      nginx itself, it parks the distro nginx service
#                      (port 80 must stay free for acme.sh renewals).
#   XRAY_ADDR          host written into the client link (default: domain in
#                      self mode, else auto-detected public IPv4)
#   XRAY_MIN_CLIENT_VER default 26.0.0 (strict); 1.0.0 = allow sing-box
#                      clients (Karing); "" = omit the field (no check)
#   XRAY_HY2           on = also install the Hysteria2 inbound (default:
#                      whatever state recorded, else off)
#   XRAY_HY2_PORT      Hy2 UDP listen port        (default 8443)
#   XRAY_HY2_SNI       SNI for the self-signed Hy2 cert (default
#                      www.bing.com); ignored when a domain cert is used
#   XRAY_HY2_CERT/KEY  explicit Hy2 cert paths (default: domain cert if
#                      any, else a generated self-signed cert)
#   XRAY_HY2_HOP       on = Hy2 port hopping via iptables REDIRECT
#                      (default: whatever state recorded, else off)
#   XRAY_HY2_HOP_PORTS hop range "20000-30000", or "random" (v1.9.2:
#                      generate a FRESH random block on this run,
#                      replacing the recorded one; xr menu item 13).
#                      Default: whatever state recorded, else a
#                      random 8192-port block in 10000-32766 generated
#                      on first enable
#   XRAY_HY2_HOP_INTERVAL client hop interval in seconds (default:
#                      whatever state recorded, else 30)
#   XRAY_SUB           on = enable subscription hosting on this run
#                      (self/both modes; generates the token once, then
#                      state keeps it — manage later via xr menu item 10)
#   XRAY_NET_TUNE      on/off — kernel network tuning (BBR + fq +
#                      32 MiB socket buffers + friends, see header).
#                      Default: whatever state recorded, else on.
#                      off removes the sysctl file again; live values
#                      then stay until reboot or a manual sysctl reset.
#   XRAY_NET_TUNE_BUF  socket buffer cap in MiB (default: whatever
#                      state recorded, else 32; integer 4-1024). Sets
#                      rmem_max/wmem_max and the tcp_rmem/tcp_wmem
#                      maxima. A ceiling, not an allocation.

set -u

XRAY_VERSION="${XRAY_VERSION:-}"
PIN_VERSION="26.10.31"
SCRIPT_VERSION="1.9.5"
XRAY_PORT_ENV="${XRAY_PORT:-}"
XRAY_SELF_PORT_ENV="${XRAY_SELF_PORT:-}"
XRAY_PORT="${XRAY_PORT:-443}"
XRAY_SELF_PORT="${XRAY_SELF_PORT:-8443}"
XRAY_DEST_MODE="${XRAY_DEST_MODE:-external}"
XRAY_DEST_HOST="${XRAY_DEST_HOST:-files.pythonhosted.org}"
XRAY_DOMAIN="${XRAY_DOMAIN:-}"
XRAY_CERT="${XRAY_CERT:-}"
XRAY_KEY="${XRAY_KEY:-}"
XRAY_AUTO_CERT="${XRAY_AUTO_CERT:-1}"
XRAY_ADDR="${XRAY_ADDR:-}"
XRAY_MIN_CLIENT_VER="${XRAY_MIN_CLIENT_VER:-26.0.0}"
XRAY_FALLBACK="${XRAY_FALLBACK:-}"
XRAY_HY2="${XRAY_HY2:-}"
XRAY_HY2_PORT="${XRAY_HY2_PORT:-}"
XRAY_HY2_SNI="${XRAY_HY2_SNI:-}"
XRAY_HY2_CERT="${XRAY_HY2_CERT:-}"
XRAY_HY2_KEY="${XRAY_HY2_KEY:-}"
XRAY_HY2_HOP="${XRAY_HY2_HOP:-}"
XRAY_HY2_HOP_PORTS="${XRAY_HY2_HOP_PORTS:-}"
XRAY_HY2_HOP_INTERVAL="${XRAY_HY2_HOP_INTERVAL:-}"
XRAY_SUB="${XRAY_SUB:-}"
XRAY_NET_TUNE="${XRAY_NET_TUNE:-}"
XRAY_NET_TUNE_BUF="${XRAY_NET_TUNE_BUF:-}"
FALLBACK_PORT=10443

# Testing hooks (not needed on a real VPS):
#   XRAY_ROOT_PREFIX  prefix all install paths (dry local runs)
#   XRAY_BIN          use this xray binary instead of downloading
PREFIX="${XRAY_ROOT_PREFIX:-}"
BIN_DIR="${PREFIX}/usr/local/bin"
SETUP_PATH="${BIN_DIR}/xray-reality-setup"
SHORTCUT_PATH="${BIN_DIR}/xr"
RAW_URL="https://raw.githubusercontent.com/signyf/xray-reality-setup/main/xray-setup.sh"
CONF_DIR="${PREFIX}/usr/local/etc/xray-reality"
BIN="${XRAY_BIN:-${BIN_DIR}/xray}"
CONF="${CONF_DIR}/config.json"
STATE="${CONF_DIR}/state.env"
UNIT_DIR="${PREFIX}/etc/systemd/system"
SERVICE="xray-reality"
FALLBACK_SERVICE="xray-fallback"

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_root() {
  [ -n "$PREFIX" ] && return 0
  [ "$(id -u)" = "0" ] || die "run as root: sudo bash xray-setup.sh"
}

valid_port() { case "$1" in ''|*[!0-9]*) return 1;; *) [ "$1" -ge 1 ] && [ "$1" -le 65535 ];; esac; }

# Who (if anyone) is listening on TCP port $1? Prints the process name
# from ss -tlnp when available; empty when free or unknown.
tcp_port_owner() {
  command -v ss >/dev/null 2>&1 || return 0
  ss -tlnp 2>/dev/null | grep -E "[:.]$1[[:space:]]" | head -n 1 \
    | sed -n 's/.*users:(("\([^"]*\)".*/\1/p'
}
tcp_port_listening() {
  command -v ss >/dev/null 2>&1 || return 1
  ss -tln 2>/dev/null | grep -qE "[:.]$1[[:space:]]"
}
# Refuse a VLESS port that collides with our own plumbing.
# $1=port $2=label. Uses XRAY_DEST_MODE.
check_vless_port_reserved() {
  if [ "$XRAY_DEST_MODE" != "external" ]; then
    [ "$1" != "$FALLBACK_PORT" ] || die "$2 port $1 collides with the local fallback site (127.0.0.1:${FALLBACK_PORT}) — pick another port"
    [ "$1" != "80" ] || die "$2 port 80 must stay free for acme.sh certificate renewals (HTTP-01) in self/both mode — pick another port"
  fi
}

# ---- random VLESS port (v1.9.5) -------------------------------------
# Draw range: high ports, but below Linux's default ephemeral range
# (32768+), so a drawn listener cannot clash with this machine's own
# outbound connections. Well-known service ports inside the range are
# skipped, as are the fallback site, acme's 80, the recorded Hy2 hop
# range, and any ports the caller passes as exclusions (current port,
# the other inbound). Each draw is verified free via ss and redrawn
# when occupied. Only the drawn NUMBER is ever recorded in state.
RANDOM_PORT_LO=20000
RANDOM_PORT_HI=32766
RANDOM_PORT_KNOWN=" 20000 21025 25565 27015 27016 27017 27018 27019 27020 27021 27022 27023 27024 27025 27026 27027 27028 27029 27030 28015 30000 32400 "
is_random_spec() { case "$1" in random|Random|RANDOM) return 0;; *) return 1;; esac; }
hop_range_contains() { # port — is it inside the recorded Hy2 hop range?
  local range="${XRAY_HY2_HOP_PORTS:-}" lo hi
  case "$range" in *[!0-9-]*|"") range="${HY2_HOP_PORTS:-}";; esac
  case "$range" in *[!0-9-]*|"")
    if [ -f "$STATE" ]; then
      range="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${HY2_HOP_PORTS:-}" )"
    fi ;;
  esac
  case "$range" in *-*) ;; *) return 1;; esac
  lo="${range%%-*}"; hi="${range##*-}"
  valid_port "$lo" && valid_port "$hi" || return 1
  [ "$1" -ge "$lo" ] && [ "$1" -le "$hi" ]
}
pick_random_port() { # [excluded-port ...] — prints a free random port
  local tries=0 cand seed ex skip
  while [ "$tries" -lt 100 ]; do
    tries=$((tries + 1))
    seed="$(od -An -tu4 -N4 /dev/urandom 2>/dev/null | tr -d ' ')"
    case "$seed" in ''|*[!0-9]*) seed=$((RANDOM * 32768 + RANDOM));; esac
    cand=$(( RANDOM_PORT_LO + seed % (RANDOM_PORT_HI - RANDOM_PORT_LO + 1) ))
    case "$RANDOM_PORT_KNOWN" in *" $cand "*) continue;; esac
    [ "$cand" != "$FALLBACK_PORT" ] && [ "$cand" != "80" ] || continue
    skip=0
    for ex in "$@"; do
      [ -n "$ex" ] && [ "$cand" = "$ex" ] && { skip=1; break; }
    done
    [ "$skip" = "1" ] && continue
    hop_range_contains "$cand" && continue
    tcp_port_listening "$cand" && continue
    printf '%s' "$cand"
    return 0
  done
  return 1
}
say_random_port() { # label port
  say "$1: drew random TCP port $2 (range ${RANDOM_PORT_LO}-${RANDOM_PORT_HI}, verified free; the number is recorded in state, re-runs keep it)."
  say "NOTE: a random high port is more conspicuous than 443 (which looks like ordinary HTTPS) — random suits 443 being taken/blocked. Allow TCP $2 in the cloud panel/firewall."
}

# ---------------------------------------------------------------- state ----
load_state() { [ -f "$STATE" ] && . "$STATE" || true; }

save_state() {
  umask 077
  cat > "$STATE" <<EOF
UUID=${UUID}
PRIVATE_KEY=${PRIVATE_KEY}
PUBLIC_KEY=${PUBLIC_KEY}
SHORT_ID=${SHORT_ID}
PORT=${PORT_SAVED}
MODE=${MODE_SAVED}
SNI=${SNI_SAVED}
LINK_HOST=${LINK_HOST_SAVED}
SELF_PORT=${SELF_PORT_SAVED:-}
SELF_SNI=${SELF_SNI_SAVED:-}
FALLBACK=${FALLBACK_KIND:-python}
CORE_VERSION=${XRAY_VERSION:-}
HY2=${HY2:-off}
HY2_PORT=${HY2_PORT:-}
HY2_AUTH=${HY2_AUTH:-}
HY2_OBFS=${HY2_OBFS:-}
HY2_SNI=${HY2_SNI:-}
HY2_CERT_MODE=${HY2_CERT_MODE:-}
HY2_PIN=${HY2_PIN:-}
HY2_HOP=${HY2_HOP:-off}
HY2_HOP_PORTS=${HY2_HOP_PORTS:-}
HY2_HOP_INTERVAL=${HY2_HOP_INTERVAL:-30}
SUB_TOKEN=${SUB_TOKEN:-}
NET_TUNE=${NET_TUNE:-off}
NET_TUNE_BUF=${NET_TUNE_BUF:-32}
EOF
  chmod 600 "$STATE"
}

gen_credentials() {
  UUID="$("$BIN" uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)"
  local kp priv pub
  kp="$("$BIN" x25519)" || die "xray x25519 failed"
  priv="$(printf '%s\n' "$kp" | sed -n 's/^PrivateKey: //p')"
  pub="$(printf '%s\n' "$kp" | sed -n 's/^Password (PublicKey): //p')"
  [ -n "$priv" ] && [ -n "$pub" ] || die "cannot parse xray x25519 output: $kp"
  PRIVATE_KEY="$priv"; PUBLIC_KEY="$pub"
  if command -v openssl >/dev/null 2>&1; then
    SHORT_ID="$(openssl rand -hex 8)"
  else
    SHORT_ID="$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
  fi
}

# ---------------------------------------------------------------- deps -----
ensure_deps() {
  local missing=""
  command -v curl >/dev/null 2>&1 || missing="$missing curl"
  command -v unzip >/dev/null 2>&1 || missing="$missing unzip"
  if [ "$XRAY_DEST_MODE" != "external" ]; then
    if [ "$FALLBACK_KIND" = "nginx" ]; then
      command -v nginx >/dev/null 2>&1 || missing="$missing nginx"
    else
      command -v python3 >/dev/null 2>&1 || missing="$missing python3"
    fi
  fi
  # openssl: Hy2 self-signed cert generation + pin computation
  [ "${HY2_ON:-0}" = "1" ] && { command -v openssl >/dev/null 2>&1 || missing="$missing openssl"; }
  # iptables: Hy2 port hopping REDIRECT rules
  [ "${HY2_HOP_ON:-0}" = "1" ] && { command -v iptables >/dev/null 2>&1 || missing="$missing iptables"; }
  [ -z "$missing" ] && return 0
  [ -n "$PREFIX" ] && die "missing tools:$missing (dry run: install them first)"
  if command -v apt-get >/dev/null 2>&1; then
    say "Installing missing tools:$missing"
    apt-get install -y $missing >/dev/null 2>&1 \
      || { apt-get update -qq && apt-get install -y $missing >/dev/null 2>&1; } \
      || die "failed to install:$missing"
  else
    die "missing tools:$missing — install them first"
  fi
  case " $missing " in
    *" nginx "*)
      # A freshly installed distro nginx auto-starts on :80. We run our own
      # dedicated instance instead, and acme.sh standalone renewals need :80
      # free — park the distro service.
      if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now nginx >/dev/null 2>&1 || true
        say "Parked the distro nginx service (dedicated fallback instance is used; port 80 stays free for cert renewals)."
      fi ;;
  esac
}

open_firewall() { # port/proto... — only when ufw exists and is active
  [ -n "$PREFIX" ] && return 0
  command -v ufw >/dev/null 2>&1 || return 0
  ufw status 2>/dev/null | grep -qi '^Status: active' || return 0
  local p
  for p in "$@"; do
    ufw allow "$p" >/dev/null 2>&1 && say "ufw: allowed $p (it was active)."
  done
}

rand_hex() { # bytes — random hex (openssl preferred, /dev/urandom fallback)
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex "$1";
  else od -An -tx1 -N"$1" /dev/urandom | tr -d ' \n'; fi
}

# ------------------------------------------------------------- download ----
arch_asset() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "Xray-linux-64.zip" ;;
    aarch64|arm64) echo "Xray-linux-arm64-v8a.zip" ;;
    armv7l)        echo "Xray-linux-arm32-v7a.zip" ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
}

fetch() { # url dest
  if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 -o "$2" "$1";
  elif command -v wget >/dev/null 2>&1; then wget -q -O "$2" "$1";
  else die "need curl or wget to download Xray-core"; fi
}

resolve_core_version() {
  # Priority: explicit XRAY_VERSION env (a version number, or "latest")
  # > the version recorded in state (re-runs must never silently downgrade
  # a core the user upgraded) > this script's pinned version.
  if [ -z "$XRAY_VERSION" ] && [ -f "$STATE" ]; then
    XRAY_VERSION="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${CORE_VERSION:-}" )"
  fi
  if [ "$XRAY_VERSION" = "latest" ]; then
    local tag
    tag="$(curl -fsSL --max-time 20 https://api.github.com/repos/XTLS/Xray-core/releases/latest 2>/dev/null \
           | sed -n 's/.*"tag_name":[[:space:]]*"v\?\([0-9.]*\)".*/\1/p' | head -n1)"
    [ -n "$tag" ] || die "could not query the latest Xray-core release from GitHub — check the network, or pass an explicit XRAY_VERSION"
    say "Latest Xray-core release on GitHub: $tag"
    XRAY_VERSION="$tag"
  fi
  XRAY_VERSION="${XRAY_VERSION:-$PIN_VERSION}"
  case "$XRAY_VERSION" in ''|*[!0-9.]*) die "invalid core version: $XRAY_VERSION";; esac
}

install_xray() {
  if [ -x "$BIN" ] && [ -z "${XRAY_BIN:-}" ]; then
    local cur
    cur="$("$BIN" version 2>/dev/null | sed -n 's/^Xray \([0-9.]*\).*/\1/p')"
    if [ "$cur" = "$XRAY_VERSION" ]; then
      say "Xray $XRAY_VERSION already installed at $BIN — skipping download."
      return 0
    fi
    say "Replacing Xray ${cur:-unknown} at $BIN with $XRAY_VERSION."
  fi
  [ -n "${XRAY_BIN:-}" ] && { say "Using provided xray binary: $BIN"; return 0; }

  local asset tmp expected actual
  asset="$(arch_asset)"
  tmp="$(mktemp -d)"
  say "Downloading Xray-core v$XRAY_VERSION ($asset) from GitHub (XTLS)..."
  fetch "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${asset}" "$tmp/xray.zip" \
    || die "download failed: $asset"
  fetch "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${asset}.dgst" "$tmp/xray.dgst" \
    || die "download failed: ${asset}.dgst"
  expected="$(sed -n 's/^SHA2-256= //p' "$tmp/xray.dgst" | tr -d ' \r')"
  actual="$(sha256sum "$tmp/xray.zip" | awk '{print $1}')"
  [ -n "$expected" ] || die "no SHA2-256 line in official .dgst file"
  [ "$expected" = "$actual" ] || die "SHA256 mismatch! expected $expected got $actual — aborting."
  say "SHA256 verified against official .dgst: $actual"

  mkdir -p "$BIN_DIR"
  if command -v unzip >/dev/null 2>&1; then
    unzip -o -q "$tmp/xray.zip" xray -d "$tmp/unz"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extract("xray", sys.argv[2])' "$tmp/xray.zip" "$tmp/unz"
  else
    die "need unzip or python3 to extract Xray-core"
  fi
  install -m 0755 "$tmp/unz/xray" "$BIN"
  rm -rf "$tmp"
  "$BIN" version >/dev/null || die "installed xray binary does not run"
  say "Installed: $("$BIN" version | head -n1)"
}

# ---------------------------------------------------------------- cert -----
find_cert() { # domain -> echoes "cert key" or nothing
  local d="$1" base
  if [ -n "$XRAY_CERT" ] && [ -n "$XRAY_KEY" ]; then
    [ -f "$XRAY_CERT" ] && [ -f "$XRAY_KEY" ] && { echo "$XRAY_CERT $XRAY_KEY"; return 0; }
    die "XRAY_CERT/XRAY_KEY given but file missing: $XRAY_CERT / $XRAY_KEY"
  fi
  for base in "${HOME:-/root}/.acme.sh/${d}_ecc" "${HOME:-/root}/.acme.sh/${d}" \
              "/etc/letsencrypt/live/${d}"; do
    if [ -f "$base/fullchain.pem" ] && [ -f "$base/privkey.pem" ]; then
      echo "$base/fullchain.pem $base/privkey.pem"; return 0
    fi
    if [ -f "$base/fullchain.cer" ] && [ -f "$base/${d}.key" ]; then
      echo "$base/fullchain.cer $base/${d}.key"; return 0
    fi
  done
  return 1
}

install_acme() { # installs acme.sh (official installer) if missing
  local acme="${HOME:-/root}/.acme.sh/acme.sh" tmp
  [ -x "$acme" ] && return 0
  say "acme.sh not found — installing it (official installer from get.acme.sh)..."
  tmp="$(mktemp -d)"
  if ! curl -fsSL https://get.acme.sh -o "${tmp}/acme-install.sh"; then
    rm -rf "$tmp"; warn "cannot download the acme.sh installer"; return 1
  fi
  ( cd "$tmp" && sh acme-install.sh >/dev/null 2>&1 ) || { rm -rf "$tmp"; warn "acme.sh installer failed"; return 1; }
  rm -rf "$tmp"
  [ -x "$acme" ] || { warn "acme.sh still missing after install"; return 1; }
  say "acme.sh installed."
}

issue_cert() { # domain — issue via acme.sh standalone (Let's Encrypt, ECC)
  local acme="${HOME:-/root}/.acme.sh/acme.sh"
  install_acme || { warn "cannot auto-issue without acme.sh"; return 1; }
  if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE '[:.]80[[:space:]]'; then
    warn "port 80 is already in use — acme.sh standalone needs it for the HTTP-01 challenge"
    return 1
  fi
  say "No certificate found for $1 — issuing one with acme.sh (Let's Encrypt, standalone)..."
  "$acme" --issue -d "$1" --standalone --server letsencrypt --keylength ec-384
}

# ------------------------------------------------------------- fallback ----
nginx_ver() { nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1; }
ver_ge() { [ -n "$1" ] && [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

write_fallback_nginx() { # cert key domain
  local cert="$1" key="$2" domain="$3" nbin hver h2line listen_h2=""
  nbin="$(command -v nginx || true)"
  [ -n "$nbin" ] || die "XRAY_FALLBACK=nginx but nginx was not found (ensure_deps should have installed it)"
  mkdir -p "${CONF_DIR}/nginx/logs" "${CONF_DIR}/nginx/tmp"
  hver="$(nginx_ver)"
  if ver_ge "$hver" "1.25.1"; then h2line="        http2 on;"; else h2line=""; listen_h2=" http2"; fi
  cat > "${CONF_DIR}/nginx.conf" <<EOF
# Dedicated fallback instance for xray-reality — NOT the distro nginx service.
pid ${CONF_DIR}/nginx/nginx.pid;
error_log ${CONF_DIR}/nginx/logs/error.log warn;
worker_processes 1;
events { worker_connections 256; }
http {
    access_log off;
    types {
        text/html html htm;
        text/css css;
        application/javascript js;
        image/png png;
        image/jpeg jpg jpeg;
        image/gif gif;
        image/svg+xml svg;
        image/x-icon ico;
        font/woff2 woff2;
    }
    client_body_temp_path ${CONF_DIR}/nginx/tmp/body;
    proxy_temp_path ${CONF_DIR}/nginx/tmp/proxy;
    fastcgi_temp_path ${CONF_DIR}/nginx/tmp/fastcgi;
    uwsgi_temp_path ${CONF_DIR}/nginx/tmp/uwsgi;
    scgi_temp_path ${CONF_DIR}/nginx/tmp/scgi;
    server {
        listen 127.0.0.1:${FALLBACK_PORT} ssl${listen_h2};
${h2line}
        server_name ${domain};
        ssl_certificate ${cert};
        ssl_certificate_key ${key};
        ssl_protocols TLSv1.2 TLSv1.3;
        root ${CONF_DIR}/webroot;
        index index.html;
        location / { try_files \$uri \$uri/ =404; }
    }
}
EOF
  "$nbin" -t -q -c "${CONF_DIR}/nginx.conf" -p "${CONF_DIR}/nginx" \
    || die "generated nginx fallback config failed 'nginx -t' — see above"
  # nginx workers run unprivileged (default nobody): they need traverse on
  # the config dir and read on the webroot. The installer runs under
  # umask 077, so without this the site answers 404 (stat permission
  # denied). Files inside keep their own perms — state.env and the
  # private key stay 600; only directory traversal + webroot read open up.
  chmod 755 "$CONF_DIR" "${CONF_DIR}/webroot" "${CONF_DIR}/nginx" "${CONF_DIR}/nginx/logs" "${CONF_DIR}/nginx/tmp"
  [ -f "${CONF_DIR}/webroot/index.html" ] && chmod 644 "${CONF_DIR}/webroot/index.html"
  FB_EXEC="${nbin} -c ${CONF_DIR}/nginx.conf -p ${CONF_DIR}/nginx -g \"daemon off;\""
}

write_fallback() { # cert key domain
  local cert="$1" key="$2" domain="$3"
  mkdir -p "${CONF_DIR}/webroot"
  if [ ! -f "${CONF_DIR}/webroot/index.html" ]; then
    cat > "${CONF_DIR}/webroot/index.html" <<HTML
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>${domain}</title></head>
<body><h1>Welcome to ${domain}</h1><p>This site is under construction.</p></body></html>
HTML
  fi
  if [ "$FALLBACK_KIND" = "nginx" ]; then
    write_fallback_nginx "$cert" "$key" "$domain"
    say "Fallback site: dedicated nginx instance (config ${CONF_DIR}/nginx.conf)."
  else
    command -v python3 >/dev/null 2>&1 || die "self mode needs python3 for the local fallback HTTPS site"
    FB_EXEC="/usr/bin/env python3 ${CONF_DIR}/fallback.py ${cert} ${key} ${CONF_DIR}/webroot ${FALLBACK_PORT}"
    cat > "${CONF_DIR}/fallback.py" <<'PY'
import ssl, sys, http.server, threading
cert, key, root, port = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
ctx.set_alpn_protocols(["h2", "http/1.1"])
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=root, **kw)
    def setup(self):
        # Wrap per-connection INSIDE the worker thread. Wrapping the listening
        # socket instead would run every TLS handshake serially in the accept
        # loop: bursts of REALITY handshakes (one per proxied connection) then
        # stall each other and clients time out intermittently.
        self.request = ctx.wrap_socket(self.request, server_side=True)
        super().setup()
    def log_message(self, *a):
        pass
class S(http.server.ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128
    def handle_error(self, request, client_address):
        pass
srv = S(("127.0.0.1", port), H)
srv.serve_forever()
PY
  fi
  cat > "${UNIT_DIR}/${FALLBACK_SERVICE}.service" <<EOF
[Unit]
Description=Xray REALITY fallback HTTPS site (self dest mode)
After=network.target

[Service]
Type=simple
ExecStart=${FB_EXEC}
Restart=on-failure
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  say "Fallback site unit written (${FALLBACK_SERVICE}, 127.0.0.1:${FALLBACK_PORT}, impl: ${FALLBACK_KIND})."
}

# --------------------------------------------------------------- config ----
MINLINE=""
if [ -n "$XRAY_MIN_CLIENT_VER" ]; then
  MINLINE="          \"minClientVer\": \"${XRAY_MIN_CLIENT_VER}\","
fi

inbound_json() { # port dest sni — prints one inbound object
  cat <<EOF
    {
      "listen": "0.0.0.0",
      "port": $1,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "${UUID}", "flow": "xtls-rprx-vision" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "$2",
          "xver": 0,
          "serverNames": [ "$3" ],
          "privateKey": "${PRIVATE_KEY}",
${MINLINE}
          "shortIds": [ "${SHORT_ID}" ]
        }
      },
      "sniffing": { "enabled": true, "destOverride": [ "http", "tls", "quic" ], "routeOnly": true }
    }
EOF
}

hy2_inbound_json() { # the core's official Hy2: protocol "hysteria" v2,
  # Salamander via finalmask, masquerade proxy for probe resistance
  cat <<EOF
    {
      "tag": "hy2-in",
      "listen": "0.0.0.0",
      "port": ${HY2_PORT},
      "protocol": "hysteria",
      "settings": {
        "version": 2,
        "users": [ { "auth": "${HY2_AUTH}", "level": 0 } ]
      },
      "streamSettings": {
        "network": "hysteria",
        "security": "tls",
        "tlsSettings": {
          "alpn": [ "h3" ],
          "certificates": [ { "certificateFile": "${HY2_CERT_FILE}", "keyFile": "${HY2_KEY_FILE}" } ]
        },
        "hysteriaSettings": {
          "version": 2,
          "masquerade": { "type": "proxy", "url": "https://www.bing.com", "rewriteHost": true }
        },
        "finalmask": {
          "udp": [ { "type": "salamander", "settings": { "password": "${HY2_OBFS}" } } ]
        }
      },
      "sniffing": { "enabled": true, "destOverride": [ "http", "tls", "quic" ], "routeOnly": true }
    }
EOF
}

write_config() {
  local inbounds=""
  case "$XRAY_DEST_MODE" in
    external)
      inbounds="$(inbound_json "$XRAY_PORT" "${XRAY_DEST_HOST}:443" "$XRAY_DEST_HOST")" ;;
    self)
      inbounds="$(inbound_json "$XRAY_PORT" "127.0.0.1:${FALLBACK_PORT}" "$XRAY_DOMAIN")" ;;
    both)
      inbounds="$(inbound_json "$XRAY_PORT" "${XRAY_DEST_HOST}:443" "$XRAY_DEST_HOST"),
$(inbound_json "$XRAY_SELF_PORT" "127.0.0.1:${FALLBACK_PORT}" "$XRAY_DOMAIN")" ;;
  esac
  if [ "${HY2:-off}" = "on" ]; then
    inbounds="${inbounds},
$(hy2_inbound_json)"
  fi
  mkdir -p "$CONF_DIR"
  # NOTE: the temp name must end in .json — xray detects the config format
  # from the file extension and refuses ".tmp".
  cat > "${CONF_DIR}/.config.tmp.json" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
${inbounds}
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF
  "$BIN" run -test -config "${CONF_DIR}/.config.tmp.json" >/dev/null 2>&1 \
    || { "$BIN" run -test -config "${CONF_DIR}/.config.tmp.json"; die "generated config failed xray run -test"; }
  if [ -f "$CONF" ]; then
    cp -a "$CONF" "${CONF}.bak.$(date +%Y%m%d%H%M%S)"
  fi
  mv "${CONF_DIR}/.config.tmp.json" "$CONF"
  chmod 600 "$CONF"
  say "Config written and validated: $CONF"
}

write_service() {
  mkdir -p "$UNIT_DIR" "${UNIT_DIR}/${SERVICE}.service.d"
  cat > "${UNIT_DIR}/${SERVICE}.service" <<EOF
[Unit]
Description=Xray VLESS REALITY Vision (standalone)
After=network.target
Wants=network.target

[Service]
Type=simple
ExecStart=${BIN} run -config ${CONF}
Restart=on-failure
RestartSec=3
LimitNOFILE=1000000
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  # Same memory cap as the fleet tuning (2026-11-05): Xray is a Go binary.
  cat > "${UNIT_DIR}/${SERVICE}.service.d/memlimit.conf" <<'EOF'
[Service]
Environment=GOMEMLIMIT=80MiB
Environment=GOGC=50
EOF
  say "Service unit written: ${SERVICE}"
}

public_ipv4() {
  local ip=""
  ip="$(curl -4 -fsS --max-time 8 https://ipinfo.io/ip 2>/dev/null || true)"
  case "$ip" in *[!0-9.]*|'') ip="$(curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null || true)";; esac
  case "$ip" in *[!0-9.]*|'') echo "";; *) echo "$ip";; esac
}

make_link() { # host port sni tag
  echo "vless://${UUID}@$1:$2?encryption=none&security=reality&sni=$3&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&spx=%2F&type=tcp&flow=xtls-rprx-vision#$4"
}

make_hy2_link() { # host — pin only for non-domain certs (domain certs
  # renew, a baked-in pin would break the link at the first renewal);
  # mport carries the hop range when port hopping is on
  local pin="" hop=""
  [ -n "${HY2_PIN:-}" ] && pin="&pinSHA256=${HY2_PIN}"
  if [ "${HY2_HOP:-off}" = "on" ] && [ -n "${HY2_HOP_PORTS:-}" ]; then hop="&mport=${HY2_HOP_PORTS}"; fi
  echo "hysteria2://${HY2_AUTH}@$1:${HY2_PORT}/?sni=${HY2_SNI}&obfs=salamander&obfs-password=${HY2_OBFS}${hop}${pin}#xray-hy2"
}

print_link() {
  local links="" info_blocks=""
  case "$MODE_SAVED" in
    external)
      local l1; l1="$(make_link "$LINK_HOST_SAVED" "$PORT_SAVED" "$SNI_SAVED" "xray-reality")"
      links="$l1"
      info_blocks="Address      : ${LINK_HOST_SAVED}
Port         : ${PORT_SAVED}
SNI / dest   : ${SNI_SAVED} (external)

Share link:
${l1}" ;;
    self)
      local l2; l2="$(make_link "$LINK_HOST_SAVED" "$PORT_SAVED" "$SNI_SAVED" "xray-reality")"
      links="$l2"
      info_blocks="Address      : ${LINK_HOST_SAVED}
Port         : ${PORT_SAVED}
SNI / dest   : ${SNI_SAVED} (self, local fallback)

Share link:
${l2}" ;;
    both)
      local lb1 lb2
      lb1="$(make_link "$LINK_HOST_SAVED" "$PORT_SAVED" "$SNI_SAVED" "xray-reality-external")"
      lb2="$(make_link "$SELF_SNI_SAVED" "$SELF_PORT_SAVED" "$SELF_SNI_SAVED" "xray-reality-self")"
      links="${lb1}
${lb2}"
      info_blocks="[external inbound]
Address      : ${LINK_HOST_SAVED}
Port         : ${PORT_SAVED}
SNI / dest   : ${SNI_SAVED} (external)
Share link:
${lb1}

[self inbound]
Address      : ${SELF_SNI_SAVED}
Port         : ${SELF_PORT_SAVED}
SNI / dest   : ${SELF_SNI_SAVED} (self, local fallback)
Share link:
${lb2}" ;;
  esac
  local hy2_block=""
  if [ "${HY2:-off}" = "on" ]; then
    local hhost="$LINK_HOST_SAVED" hlink
    [ "${HY2_CERT_MODE:-}" = "domain" ] && hhost="$HY2_SNI"
    hlink="$(make_hy2_link "$hhost")"
    links="${links}
${hlink}"
    local hop_line=""
    if [ "${HY2_HOP:-off}" = "on" ] && [ -n "${HY2_HOP_PORTS:-}" ]; then
      hop_line="
Port hopping : UDP ${HY2_HOP_PORTS} -> ${HY2_PORT} (iptables REDIRECT; client hop interval ${HY2_HOP_INTERVAL:-30}s)"
    fi
    hy2_block="
[Hysteria2 inbound — same Xray process, official finalmask solution]
Address      : ${hhost}
Port         : UDP ${HY2_PORT}${hop_line}
SNI          : ${HY2_SNI} (cert: ${HY2_CERT_MODE})
Obfuscation  : salamander (finalmask)
Share link:
${hlink}
"
  fi
  cat > "${CONF_DIR}/client-info.txt" <<EOF
Xray VLESS + TCP + REALITY + Vision (standalone)
================================================
Mode         : ${MODE_SAVED}
UUID         : ${UUID}
Flow         : xtls-rprx-vision
Security     : reality
Fingerprint  : chrome
Public key   : ${PUBLIC_KEY}
Short ID     : ${SHORT_ID}
minClientVer : ${XRAY_MIN_CLIENT_VER:-(omitted / no version check)}

${info_blocks}
${hy2_block}
Notes:
- Import the link(s) into v2rayN / v2rayNG (Xray core) as-is.
- minClientVer default 26.0.0 rejects sing-box based clients (Karing);
  re-run with XRAY_MIN_CLIENT_VER=1.0.0 on the server if you need them.
- Hy2 links need an Xray-core client (v2rayN / v2rayNG). With a
  self-signed or custom cert the link's pinSHA256 does the verification;
  sing-box-core clients would need the full cert PEM instead
  (self-signed cert: ${CONF_DIR}/hy2-cert.pem when present).
- When the Hy2 block above shows port hopping, the link carries
  mport=<range>: the cloud panel / security group must allow the
  WHOLE UDP range, not just the listen port. Clients that ignore
  mport still connect on the main port.
- Xray 26.x freedom blocks private-IP targets by default for these
  inbounds — the node cannot be used to reach LAN/private addresses.
- The link(s) contain full credentials. Do not post them publicly.
EOF
  chmod 600 "${CONF_DIR}/client-info.txt"
  say ""
  say "================ client link(s) ================"
  say "$links"
  say "================================================"
  say "Saved to ${CONF_DIR}/client-info.txt (0600)."
}

# ------------------------------------------------------------ net tune -----
# Kernel network tuning (v1.8): BBR + fq and socket buffers sized for
# long-RTT links. The stock rmem_max/wmem_max of 212992 (208 KiB) cap a
# single TCP stream at ~11 Mbps on a 150 ms path; the BDP for 1 Gbps at
# 150 ms is ~19 MB, so the caps go to 32 MiB and the tcp_rmem/tcp_wmem
# maxima are aligned with them (auto-tuning otherwise stops at the old
# ceiling). tcp_notsent_lowat is deliberately left at the kernel
# default. The file is named 99- so it loads last inside sysctl.d;
# /etc/sysctl.conf is applied after sysctl.d by systemd-sysctl, so
# conflicting lines there are reported instead of silently overridden.
TUNE_FILE="${PREFIX}/etc/sysctl.d/99-xray-net-tune.conf"
TUNE_MODLOAD="${PREFIX}/etc/modules-load.d/tcp_bbr.conf"

write_net_tune() {
  mkdir -p "$(dirname "$TUNE_FILE")"
  cat > "$TUNE_FILE" <<EOF
# Managed by xray-setup.sh (network tuning) - regenerate via the installer
# or xr menu item 11; manual edits are overwritten on re-runs.
net.core.rmem_max = ${TUNE_BUF_BYTES}
net.core.wmem_max = ${TUNE_BUF_BYTES}
net.ipv4.tcp_rmem = 4096 87380 ${TUNE_BUF_BYTES}
net.ipv4.tcp_wmem = 4096 65536 ${TUNE_BUF_BYTES}
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_tw_reuse = 1
EOF
}

apply_net_tune() {
  write_net_tune
  if [ -n "$PREFIX" ]; then
    say "Network tuning file written: $TUNE_FILE (dry run: not applied live)."
    return 0
  fi
  # BBR must be loadable; on OpenVZ/LXC kernels the module may not exist.
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    modprobe tcp_bbr 2>/dev/null || true
    mkdir -p "$(dirname "$TUNE_MODLOAD")"
    printf 'tcp_bbr\n' > "$TUNE_MODLOAD"
  fi
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    warn "BBR is not available on this kernel (container?) - tuning file written, but the congestion control stays unchanged."
  fi
  if grep -qE '^[[:space:]]*net\.(core|ipv4)\.' /etc/sysctl.conf 2>/dev/null; then
    warn "/etc/sysctl.conf has net.core/net.ipv4 lines - it is applied AFTER sysctl.d and may override the tuning:"
    grep -E '^[[:space:]]*net\.(core|ipv4)\.' /etc/sysctl.conf 2>/dev/null | sed 's/^/    /' >&2
  fi
  sysctl -p "$TUNE_FILE" >/dev/null 2>&1 || warn "sysctl could not apply every value in $TUNE_FILE - check: sysctl -p $TUNE_FILE"
  # default_qdisc only shapes interfaces created later; switch the live
  # default-route interface now so no reboot is needed.
  if command -v ip >/dev/null 2>&1 && command -v tc >/dev/null 2>&1; then
    local iface
    iface="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
    if [ -n "$iface" ]; then tc qdisc replace dev "$iface" root fq 2>/dev/null || true; fi
  fi
  say "Network tuning on: congestion=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null), rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null), wmem_max=$(sysctl -n net.core.wmem_max 2>/dev/null)."
}

remove_net_tune() {
  if [ -f "$TUNE_FILE" ] || [ -f "$TUNE_MODLOAD" ]; then
    rm -f "$TUNE_FILE" "$TUNE_MODLOAD"
    say "Network tuning off: removed $TUNE_FILE (live values stay until reboot or a manual sysctl reset)."
  fi
}

# -------------------------------------------------------- Hy2 hopping ------
# Port hopping (v1.9): Xray's hysteria inbound listens on ONE UDP port;
# hopping is done at the OS level — iptables REDIRECT maps the whole hop
# range onto the listen port (the same trick the official Hysteria2
# server uses internally). A small generated helper script owns the
# rules (it embeds the range and target port, so removing with the OLD
# helper always removes the OLD rules), and a oneshot systemd unit
# re-applies them at boot. Clients learn the range via the share link's
# mport parameter / the subscription's ports + hop-interval fields; the
# listen port itself always works, so clients that ignore hopping still
# connect. NOTE: the cloud panel must allow the WHOLE UDP range.
HOP_SERVICE="xray-hy2-hop"
HOP_UNIT="${UNIT_DIR}/${HOP_SERVICE}.service"
HOP_HELPER="${CONF_DIR}/hop-rules.sh"

hop_range_colon() { printf '%s' "${HY2_HOP_PORTS:-}" | tr '-' ':'; }

write_hop_helper() {
  mkdir -p "$CONF_DIR"
  cat > "$HOP_HELPER" <<EOF
#!/bin/sh
# Managed by xray-setup.sh (Hy2 port hopping) - regenerated on every
# install/re-run; manual edits are overwritten.
PORTS="$(hop_range_colon)"
TARGET="${HY2_PORT}"
add_one() {
  "\$1" -t nat -C PREROUTING -p udp --dport "\$PORTS" -j REDIRECT --to-ports "\$TARGET" 2>/dev/null \\
    || "\$1" -t nat -A PREROUTING -p udp --dport "\$PORTS" -j REDIRECT --to-ports "\$TARGET"
}
del_one() {
  while "\$1" -t nat -C PREROUTING -p udp --dport "\$PORTS" -j REDIRECT --to-ports "\$TARGET" 2>/dev/null; do
    "\$1" -t nat -D PREROUTING -p udp --dport "\$PORTS" -j REDIRECT --to-ports "\$TARGET" || break
  done
}
case "\${1:-}" in
  apply)
    command -v iptables >/dev/null 2>&1 && add_one iptables
    command -v ip6tables >/dev/null 2>&1 && { add_one ip6tables || true; }
    ;;
  remove)
    command -v iptables >/dev/null 2>&1 && del_one iptables
    command -v ip6tables >/dev/null 2>&1 && { del_one ip6tables || true; }
    ;;
  *) echo "usage: \$0 apply|remove" >&2; exit 2 ;;
esac
EOF
  chmod 755 "$HOP_HELPER"
}

write_hop_unit() {
  mkdir -p "$UNIT_DIR"
  cat > "$HOP_UNIT" <<EOF
[Unit]
Description=Hy2 port hopping REDIRECT rules (UDP ${HY2_HOP_PORTS} -> ${HY2_PORT})
After=network.target
Before=${SERVICE}.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${HOP_HELPER} apply
ExecStop=${HOP_HELPER} remove

[Install]
WantedBy=multi-user.target
EOF
}

apply_hy2_hop() {
  # Remove the previous ruleset first, using the OLD helper (it embeds
  # the old range/target — after regeneration that information is gone).
  if [ -z "$PREFIX" ] && [ -f "$HOP_HELPER" ]; then
    "$HOP_HELPER" remove >/dev/null 2>&1 || true
  fi
  write_hop_helper
  write_hop_unit
  if [ -n "$PREFIX" ]; then
    say "Hy2 port hopping: UDP ${HY2_HOP_PORTS} -> ${HY2_PORT} (dry run: helper + unit written, rules not applied)."
    return 0
  fi
  systemctl daemon-reload
  systemctl enable "$HOP_SERVICE" >/dev/null 2>&1 || true
  systemctl restart "$HOP_SERVICE" >/dev/null 2>&1 \
    || "$HOP_HELPER" apply
  say "Hy2 port hopping on: UDP ${HY2_HOP_PORTS} -> ${HY2_PORT} (iptables REDIRECT, ${HOP_SERVICE} re-applies at boot). Allow the whole range in the cloud panel."
}

remove_hy2_hop() {
  [ -f "$HOP_UNIT" ] || [ -f "$HOP_HELPER" ] || return 0
  if [ -z "$PREFIX" ]; then
    [ -f "$HOP_HELPER" ] && "$HOP_HELPER" remove >/dev/null 2>&1 || true
    systemctl disable --now "$HOP_SERVICE" >/dev/null 2>&1 || true
  fi
  rm -f "$HOP_UNIT" "$HOP_HELPER"
  [ -z "$PREFIX" ] && systemctl daemon-reload 2>/dev/null || true
  say "Hy2 port hopping off: REDIRECT rules and ${HOP_SERVICE} unit removed."
}

# ---------------------------------------------------------- subscription ----
# Subscription hosting (v1.7, self/both modes): the local fallback site
# serves two generated files under a random token path in its webroot —
#   https://<domain>[:port]/<token>/clash.yaml   full Mihomo config
#   https://<domain>[:port]/<token>/v2ray.txt    base64 share links
# so OpenClash / Clash Verge / v2rayN can subscribe by URL, v2ray-agent
# style. The token is generated once and kept in state (SUB_TOKEN); the
# files are refreshed at the end of every install/re-run while a token
# exists, and from xr menu item 10. A subscription URL carries the full
# node credentials — treat it exactly like the client links. External
# mode has no local fallback site, so there is nothing to serve from.
# Callers set the *_SAVED vars first (prep_print_vars, or the install
# flow's own assignments) — same contract as print_link.

sub_base_url() { # URL prefix the fallback site is reachable at ("" if none)
  local h="" p=""
  case "$MODE_SAVED" in
    self) h="$SNI_SAVED"; p="$PORT_SAVED" ;;
    both) h="$SELF_SNI_SAVED"; p="$SELF_PORT_SAVED" ;;
    *) printf ''; return 0 ;;
  esac
  [ -n "$h" ] && [ -n "$p" ] || { printf ''; return 0; }
  if [ "$p" = "443" ]; then printf 'https://%s' "$h"; else printf 'https://%s:%s' "$h" "$p"; fi
}

ANYTLS_PW=""; ANYTLS_PORT=""; ANYTLS_HOST=""
anytls_probe() { # when a standalone AnyTLS install (the sing-box package)
  # exists on this machine, fill ANYTLS_* from its config and return 0.
  # Host = this install's own domain (fleet machines share one domain).
  ANYTLS_PW=""; ANYTLS_PORT=""; ANYTLS_HOST=""
  local cfg="${PREFIX}/usr/local/etc/anytls/config.json" pw port host=""
  [ -f "$cfg" ] || return 1
  case "$MODE_SAVED" in
    self) host="$SNI_SAVED" ;;
    both) host="$SELF_SNI_SAVED" ;;
    *) return 1 ;;
  esac
  [ -n "$host" ] || return 1
  pw="$(grep -o '"password"[[:space:]]*:[[:space:]]*"[^"]*"' "$cfg" 2>/dev/null | head -n 1 | sed 's/^.*"password"[[:space:]]*:[[:space:]]*"//; s/"$//')"
  port="$(grep -o '"listen_port"[[:space:]]*:[[:space:]]*[0-9][0-9]*' "$cfg" 2>/dev/null | head -n 1 | grep -o '[0-9][0-9]*$')"
  [ -n "$pw" ] && [ -n "$port" ] || return 1
  ANYTLS_PW="$pw"; ANYTLS_PORT="$port"; ANYTLS_HOST="$host"
}

all_share_links() { # every client link, one per line
  case "$MODE_SAVED" in
    external|self) make_link "$LINK_HOST_SAVED" "$PORT_SAVED" "$SNI_SAVED" "xray-reality" ;;
    both)
      make_link "$LINK_HOST_SAVED" "$PORT_SAVED" "$SNI_SAVED" "xray-reality-external"
      make_link "$SELF_SNI_SAVED" "$SELF_PORT_SAVED" "$SELF_SNI_SAVED" "xray-reality-self" ;;
  esac
  if [ "${HY2:-off}" = "on" ]; then
    local hhost="$LINK_HOST_SAVED"
    [ "${HY2_CERT_MODE:-}" = "domain" ] && hhost="$HY2_SNI"
    make_hy2_link "$hhost"
  fi
  if anytls_probe; then
    printf 'anytls://%s@%s:%s/?sni=%s#anytls\n' "$ANYTLS_PW" "$ANYTLS_HOST" "$ANYTLS_PORT" "$ANYTLS_HOST"
  fi
}

clash_yaml() { # a compact, complete Mihomo config carrying the same nodes
  local names=""
  printf '%s\n' "# Generated by xray-setup.sh (subscription) - regenerated on refresh; edits are lost."
  printf '%s\n' "mixed-port: 7890" "allow-lan: false" "mode: rule" "log-level: info" "ipv6: false" "proxies:"
  case "$MODE_SAVED" in
    external|self)
      printf '  - {name: "xray-reality", type: vless, server: %s, port: %s, uuid: %s, network: tcp, tls: true, flow: xtls-rprx-vision, servername: %s, client-fingerprint: chrome, reality-opts: {public-key: %s, short-id: %s, support-x25519mlkem768: true}}\n' "$LINK_HOST_SAVED" "$PORT_SAVED" "$UUID" "$SNI_SAVED" "$PUBLIC_KEY" "$SHORT_ID"
      names="xray-reality" ;;
    both)
      printf '  - {name: "xray-reality-external", type: vless, server: %s, port: %s, uuid: %s, network: tcp, tls: true, flow: xtls-rprx-vision, servername: %s, client-fingerprint: chrome, reality-opts: {public-key: %s, short-id: %s, support-x25519mlkem768: true}}\n' "$LINK_HOST_SAVED" "$PORT_SAVED" "$UUID" "$SNI_SAVED" "$PUBLIC_KEY" "$SHORT_ID"
      printf '  - {name: "xray-reality-self", type: vless, server: %s, port: %s, uuid: %s, network: tcp, tls: true, flow: xtls-rprx-vision, servername: %s, client-fingerprint: chrome, reality-opts: {public-key: %s, short-id: %s, support-x25519mlkem768: true}}\n' "$SELF_SNI_SAVED" "$SELF_PORT_SAVED" "$UUID" "$SELF_SNI_SAVED" "$PUBLIC_KEY" "$SHORT_ID"
      names="xray-reality-external, xray-reality-self" ;;
  esac
  if [ "${HY2:-off}" = "on" ]; then
    local hhost="$LINK_HOST_SAVED" skip="" hhop=""
    [ "${HY2_CERT_MODE:-}" = "domain" ] && hhost="$HY2_SNI"
    [ "${HY2_CERT_MODE:-}" = "domain" ] || skip=", skip-cert-verify: true"
    if [ "${HY2_HOP:-off}" = "on" ] && [ -n "${HY2_HOP_PORTS:-}" ]; then
      hhop=", ports: ${HY2_HOP_PORTS}, hop-interval: ${HY2_HOP_INTERVAL:-30}"
    fi
    printf '  - {name: "xray-hy2", type: hysteria2, server: %s, port: %s, password: %s, obfs: salamander, obfs-password: %s, sni: %s%s%s}\n' "$hhost" "$HY2_PORT" "$HY2_AUTH" "$HY2_OBFS" "$HY2_SNI" "$skip" "$hhop"
    names="${names}, xray-hy2"
  fi
  if anytls_probe; then
    printf '  - {name: "anytls", type: anytls, server: %s, port: %s, password: %s, client-fingerprint: chrome, sni: %s, udp: true}\n' "$ANYTLS_HOST" "$ANYTLS_PORT" "$ANYTLS_PW" "$ANYTLS_HOST"
    names="${names}, anytls"
  fi
  printf '%s\n' "proxy-groups:"
  printf '  - {name: PROXY, type: select, proxies: [auto, %s, DIRECT]}\n' "$names"
  printf '  - {name: auto, type: url-test, proxies: [%s], url: "https://www.gstatic.com/generate_204", interval: 300, tolerance: 50}\n' "$names"
  printf '%s\n' "rules:" "  - GEOIP,CN,DIRECT" "  - MATCH,PROXY"
}

write_subscription() { # (re)write clash.yaml + v2ray.txt for SUB_TOKEN
  [ -n "${SUB_TOKEN:-}" ] || { warn "no subscription token - nothing to write"; return 1; }
  local base; base="$(sub_base_url)"
  [ -n "$base" ] || { warn "subscription needs a local fallback site (self/both mode)"; return 1; }
  local dir="${CONF_DIR}/webroot/${SUB_TOKEN}"
  mkdir -p "$dir" || return 1
  # The fallback serves this tree (nginx worker / python): keep it
  # traversable and readable - the installer umask would make it 700/600.
  chmod 755 "${CONF_DIR}/webroot" "$dir"
  local links; links="$(all_share_links)"
  printf '%s\n' "$links" | base64 -w 0 > "${dir}/v2ray.txt" || return 1
  printf '\n' >> "${dir}/v2ray.txt"
  clash_yaml > "${dir}/clash.yaml" || return 1
  chmod 644 "${dir}/v2ray.txt" "${dir}/clash.yaml"
  say "clash : ${base}/${SUB_TOKEN}/clash.yaml"
  say "v2ray : ${base}/${SUB_TOKEN}/v2ray.txt"
}

persist_sub_token() { # write SUB_TOKEN into state.env in place (the full
  # save_state needs install-time vars, so out-of-install callers edit
  # just this one line)
  [ -f "$STATE" ] || return 0
  if grep -q '^SUB_TOKEN=' "$STATE" 2>/dev/null; then
    sed -i "s/^SUB_TOKEN=.*/SUB_TOKEN=${SUB_TOKEN:-}/" "$STATE"
  else
    printf 'SUB_TOKEN=%s\n' "${SUB_TOKEN:-}" >> "$STATE"
  fi
  chmod 600 "$STATE"
}

menu_subscription() {
  prep_print_vars
  if [ -z "$(sub_base_url)" ]; then
    say "subscription is served by the local fallback site - external mode has none."
    return 0
  fi
  local c base
  while true; do
    base="$(sub_base_url)"
    say ""
    say "-- subscription --"
    if [ -n "${SUB_TOKEN:-}" ]; then
      say "status : on"
      say "clash  : ${base}/${SUB_TOKEN}/clash.yaml"
      say "v2ray  : ${base}/${SUB_TOKEN}/v2ray.txt"
    else
      say "status : off"
    fi
    say "  1) generate / refresh files"
    say "  2) reset token (old URLs stop working)"
    say "  3) turn off (delete files)"
    say "  0) back"
    printf 'choice: '
    read -r c || return 0
    case "$c" in
      1) [ -n "${SUB_TOKEN:-}" ] || SUB_TOKEN="$(rand_hex 16)"
         if write_subscription; then persist_sub_token; say "subscription files updated."; fi ;;
      2) [ -n "${SUB_TOKEN:-}" ] && rm -rf "${CONF_DIR}/webroot/${SUB_TOKEN}"
         SUB_TOKEN="$(rand_hex 16)"
         if write_subscription; then persist_sub_token; say "token reset - re-subscribe clients with the new URLs."; fi ;;
      3) [ -n "${SUB_TOKEN:-}" ] && rm -rf "${CONF_DIR}/webroot/${SUB_TOKEN}"
         SUB_TOKEN=""; persist_sub_token; say "subscription off." ;;
      0) return 0 ;;
      *) say "invalid choice" ;;
    esac
  done
}

smoke_test() { # port sni
  local port="$1" sni="$2"
  command -v openssl >/dev/null 2>&1 || { warn "openssl not found, skipping smoke test"; return 0; }
  sleep 2
  local out
  out="$(echo | openssl s_client -connect "127.0.0.1:${port}" -servername "$sni" -tls1_3 2>/dev/null | grep -E 'subject=|Protocol' | head -n 3 || true)"
  if printf '%s' "$out" | grep -qi "$sni"; then
    say "Smoke test OK (port ${port}): unauthenticated handshake returns the dest certificate for ${sni}."
  else
    warn "smoke test could not confirm the dest certificate for ${sni} on port ${port} (dest reachability?)."
    warn "Check: journalctl -u ${SERVICE} -n 50"
  fi
}

# ------------------------------------------------------ shortcut / menu ----
install_shortcut() {
  # Install a stable copy of this script plus the `xr` shortcut command
  # (v2ray-agent's vasma pattern). cp+mv so re-running from the installed
  # copy replaces it atomically — bash keeps executing the old inode.
  mkdir -p "$BIN_DIR"
  if [ -f "${0:-}" ]; then
    cp -f "$0" "${SETUP_PATH}.new" && chmod 755 "${SETUP_PATH}.new" \
      && mv -f "${SETUP_PATH}.new" "$SETUP_PATH" \
      || warn "could not install the management copy at ${SETUP_PATH}"
  fi
  if cat > "$SHORTCUT_PATH" <<EOF
#!/usr/bin/env bash
exec bash "${SETUP_PATH}" --menu "\$@"
EOF
  then
    chmod 755 "$SHORTCUT_PATH"
    say "Management shortcut installed: run 'xr' anytime for the menu."
  else
    warn "could not write the shortcut command at ${SHORTCUT_PATH}"
  fi
}

prep_print_vars() {
  PORT_SAVED="${PORT:-$XRAY_PORT}"; MODE_SAVED="${MODE:-$XRAY_DEST_MODE}"
  SNI_SAVED="${SNI:-}"; LINK_HOST_SAVED="${LINK_HOST:-}"
  SELF_PORT_SAVED="${SELF_PORT:-}"; SELF_SNI_SAVED="${SELF_SNI:-}"
}

state_env_args() {
  # Print env assignments that reproduce the recorded install (for menu
  # actions that re-run the installer: upgrade, fallback switch).
  printf 'XRAY_DEST_MODE=%s\n' "${MODE:-external}"
  printf 'XRAY_PORT=%s\n' "${PORT:-443}"
  case "${MODE:-}" in
    self|both)
      printf 'XRAY_DOMAIN=%s\n' "${SNI:-}"
      printf 'XRAY_FALLBACK=%s\n' "${FALLBACK:-python}"
      [ "${MODE:-}" = "both" ] && printf 'XRAY_SELF_PORT=%s\n' "${SELF_PORT:-8443}"
      ;;
  esac
  if [ "${HY2:-off}" = "on" ]; then
    printf 'XRAY_HY2=on\n'
    printf 'XRAY_HY2_PORT=%s\n' "${HY2_PORT:-8443}"
    if [ "${HY2_HOP:-off}" = "on" ]; then
      printf 'XRAY_HY2_HOP=on\n'
      [ -n "${HY2_HOP_PORTS:-}" ] && printf 'XRAY_HY2_HOP_PORTS=%s\n' "${HY2_HOP_PORTS}"
      [ -n "${HY2_HOP_INTERVAL:-}" ] && printf 'XRAY_HY2_HOP_INTERVAL=%s\n' "${HY2_HOP_INTERVAL}"
    fi
    # external mode has no other place recording the Hy2 domain
    if [ "${MODE:-}" = "external" ] && [ "${HY2_CERT_MODE:-}" = "domain" ]; then
      printf 'XRAY_DOMAIN=%s\n' "${HY2_SNI:-}"
    fi
  fi
  [ -n "${NET_TUNE:-}" ] && printf 'XRAY_NET_TUNE=%s\n' "${NET_TUNE}"
  [ -n "${NET_TUNE_BUF:-}" ] && printf 'XRAY_NET_TUNE_BUF=%s\n' "${NET_TUNE_BUF}"
}

menu_rerun() { # extra-env... — replace this process with a fresh install run
  local self="$0"
  [ -f "$SETUP_PATH" ] && self="$SETUP_PATH"
  local assignments=()
  mapfile -t assignments < <(state_env_args)
  exec env "${assignments[@]}" "$@" bash "$self"
}

menu_status() {
  local st
  say "-- services --"
  st="$(systemctl is-active "$SERVICE" 2>/dev/null)"; say "xray-reality : ${st:-unknown}"
  if [ "${MODE:-}" != "external" ] && [ -n "${MODE:-}" ]; then
    st="$(systemctl is-active "$FALLBACK_SERVICE" 2>/dev/null)"; say "xray-fallback: ${st:-unknown} (impl: ${FALLBACK:-python})"
  fi
  say "-- listeners --"
  ss -tlnp 2>/dev/null | grep -E ":(${PORT:-443}|${SELF_PORT:-8443}|10443)[[:space:]]" || say "(no tcp matched)"
  if [ "${HY2:-off}" = "on" ]; then
    ss -ulnp 2>/dev/null | grep -E ":${HY2_PORT:-8443}[[:space:]]" || say "(hy2 udp ${HY2_PORT:-8443} not listening!)"
  fi
  if [ "${HY2_HOP:-off}" = "on" ]; then
    st="$(systemctl is-active "$HOP_SERVICE" 2>/dev/null)"; say "hy2-hop      : ${st:-unknown} (udp ${HY2_HOP_PORTS:-} -> ${HY2_PORT:-8443})"
  fi
  if [ -f "${CONF_DIR}/fullchain.pem" ] && command -v openssl >/dev/null 2>&1; then
    say "cert expires: $(openssl x509 -enddate -noout -in "${CONF_DIR}/fullchain.pem" 2>/dev/null | cut -d= -f2)"
  fi
}

menu_switch_port() {
  # Switch a VLESS inbound's TCP port in place (v1.9.4): validate and
  # occupancy-check here so a bad choice returns to the menu untouched,
  # then re-run the installer with the new port — credentials, Hy2 and
  # every other setting are carried over from state, and the share
  # links + subscription files are regenerated with the new port.
  local which="main" cur="${PORT:-443}" label="VLESS" newp owner yn
  if [ "${MODE:-}" = "both" ]; then
    say "both mode has two VLESS inbounds:"
    say "  1) external (current TCP ${PORT:-443})"
    say "  2) self     (current TCP ${SELF_PORT:-8443})"
    printf 'which inbound to move? [1/2, empty=cancel]: '
    read -r which || return 0
    case "$which" in
      1) which="main"; cur="${PORT:-443}"; label="external VLESS" ;;
      2) which="self"; cur="${SELF_PORT:-8443}"; label="self VLESS" ;;
      "") say "cancelled."; return 0 ;;
      *) say "invalid choice"; return 0 ;;
    esac
  fi
  local otherp=""
  if [ "${MODE:-}" = "both" ]; then
    otherp="${SELF_PORT:-8443}"; [ "$which" = "self" ] && otherp="${PORT:-443}"
  fi
  printf 'new TCP port for the %s inbound (current %s; number, or r = random high port, empty=cancel): ' "$label" "$cur"
  read -r newp || return 0
  [ -n "$newp" ] || { say "cancelled."; return 0; }
  if [ "$newp" = "r" ] || is_random_spec "$newp"; then
    newp="$(pick_random_port "$cur" "$otherp")" || {
      say "could not find a free random port after 100 tries — nothing changed."; return 0; }
    say_random_port "random ${label} port" "$newp"
  fi
  if ! valid_port "$newp"; then
    say "invalid port: $newp (integer 1-65535) — nothing changed."; return 0
  fi
  if [ "$newp" = "$cur" ]; then
    say "already on TCP $newp — nothing to do."; return 0
  fi
  # collisions with our own plumbing / the other inbound
  if [ "${MODE:-}" != "external" ] && [ "$newp" = "$FALLBACK_PORT" ]; then
    say "TCP $newp is the local fallback site (127.0.0.1:${FALLBACK_PORT}) — pick another port. Nothing changed."; return 0
  fi
  if [ "${MODE:-}" != "external" ] && [ "$newp" = "80" ]; then
    say "TCP 80 must stay free for acme.sh renewals — pick another port. Nothing changed."; return 0
  fi
  if [ "${MODE:-}" = "both" ]; then
    if [ "$newp" = "$otherp" ]; then
      say "TCP $newp is the other VLESS inbound's port — pick another port. Nothing changed."; return 0
    fi
  fi
  # occupancy: another process on the target port blocks the switch
  if [ -z "$PREFIX" ] && tcp_port_listening "$newp"; then
    owner="$(tcp_port_owner "$newp")"
    case "$owner" in
      xray) say "TCP $newp is already listened on by an xray process that is not this inbound — free it first. Nothing changed." ;;
      sshd) say "TCP $newp is occupied by sshd (SSH) — move sshd to another port first (keep a working SSH port!), or pick another VLESS port. Nothing changed." ;;
      "")   say "TCP $newp is already in use by something else — free it first or pick another port. Nothing changed." ;;
      *)    say "TCP $newp is already in use by '${owner}' — free it first or pick another port. Nothing changed." ;;
    esac
    return 0
  fi
  say "Switch ${label}: TCP ${cur} -> ${newp}. Credentials (UUID/keys) stay the same;"
  say "clients must change their port to ${newp} (re-import the new link, or refresh"
  say "the subscription). Remember to allow TCP ${newp} in the cloud panel/firewall."
  if [ "${MODE:-}" = "self" ] || { [ "${MODE:-}" = "both" ] && [ "$which" = "self" ]; }; then
    say "NOTE: the subscription URL is served on this inbound, so its port changes too — update the subscription URL in clients."
  fi
  printf 'proceed? [y/N] '; read -r yn || yn=""
  case "$yn" in y|Y) ;; *) say "cancelled."; return 0 ;; esac
  if [ "$which" = "self" ]; then
    say "Re-running with XRAY_SELF_PORT=${newp}..."
    menu_rerun "XRAY_SELF_PORT=${newp}"
  else
    say "Re-running with XRAY_PORT=${newp}..."
    menu_rerun "XRAY_PORT=${newp}"
  fi
}

show_menu() {
  need_root
  load_state
  [ -n "${UUID:-}" ] || die "no install found at $CONF_DIR — run the installer first"
  local choice other
  while true; do
    say ""
    say "===== xray-reality menu (script v${SCRIPT_VERSION}) ====="
    local hy2_disp="off"; [ "${HY2:-off}" = "on" ] && hy2_disp="on (udp ${HY2_PORT:-8443})"
    local hop_disp="off"; [ "${HY2_HOP:-off}" = "on" ] && hop_disp="on (udp ${HY2_HOP_PORTS:-} -> ${HY2_PORT:-8443})"
    local sub_disp="off"; [ -n "${SUB_TOKEN:-}" ] && sub_disp="on"
    local tune_disp="${NET_TUNE:-off}"
    say "mode: ${MODE:-?}   port: ${PORT:-?}   fallback: ${FALLBACK:-python}   hy2: ${hy2_disp}   hop: ${hop_disp}   sub: ${sub_disp}   tune: ${tune_disp}"
    say "  1) status"
    say "  2) show client link"
    say "  3) restart services"
    say "  4) recent logs"
    say "  5) upgrade script (download latest, re-run, credentials kept)"
    say "  6) upgrade Xray core to latest GitHub release"
    if [ "${MODE:-}" = "self" ] || [ "${MODE:-}" = "both" ]; then
      other="nginx"; [ "${FALLBACK:-python}" = "nginx" ] && other="python"
      say "  7) switch fallback to ${other}"
    fi
    local hy2_next="on"; [ "${HY2:-off}" = "on" ] && hy2_next="off"
    say "  8) turn Hysteria2 ${hy2_next}"
    say "  9) uninstall"
    say " 10) subscription (generate / show / reset)"
    local tune_next="off"; [ "${NET_TUNE:-off}" = "off" ] && tune_next="on"
    say " 11) turn network tuning ${tune_next}"
    local hop_next="on"; [ "${HY2_HOP:-off}" = "on" ] && hop_next="off"
    say " 12) turn Hy2 port hopping ${hop_next}"
    say " 13) regenerate Hy2 hop range (fresh random 8192)"
    say " 14) switch VLESS port, incl. random (current: TCP ${PORT:-443}$([ "${MODE:-}" = "both" ] && printf ' external + TCP %s self' "${SELF_PORT:-8443}"))"
    say "  0) exit"
    printf 'choice: '
    read -r choice || return 0
    case "$choice" in
      1) menu_status ;;
      2) prep_print_vars; print_link ;;
      3) systemctl restart "$FALLBACK_SERVICE" 2>/dev/null || true
         systemctl restart "$SERVICE" && say "restarted." ;;
      4) journalctl -u "$SERVICE" -n 25 --no-pager 2>/dev/null || say "journalctl unavailable" ;;
      5) say "Downloading latest script..."
         if curl -fsSL --retry 3 "$RAW_URL" -o "${SETUP_PATH}.new"; then
           chmod 755 "${SETUP_PATH}.new" && mv -f "${SETUP_PATH}.new" "$SETUP_PATH"
           say "Upgrading (re-running the new version with your saved settings)..."
           menu_rerun
         else
           say "download failed — staying on the current version."
         fi ;;
      6) say "Re-running with XRAY_VERSION=latest..."
         menu_rerun "XRAY_VERSION=latest" ;;
      7) [ "${MODE:-}" = "self" ] || [ "${MODE:-}" = "both" ] || { say "external mode has no fallback."; continue; }
         say "Re-running with XRAY_FALLBACK=${other}..."
         menu_rerun "XRAY_FALLBACK=${other}" ;;
      8) say "Re-running with XRAY_HY2=${hy2_next}..."
         menu_rerun "XRAY_HY2=${hy2_next}" ;;
      9) printf 'uninstall everything? [y/N] '; read -r yn || yn=""
         case "$yn" in y|Y) do_uninstall ;; *) say "cancelled." ;; esac ;;
      10) menu_subscription ;;
      11) say "Re-running with XRAY_NET_TUNE=${tune_next}..."
         menu_rerun "XRAY_NET_TUNE=${tune_next}" ;;
      12) if [ "${HY2:-off}" != "on" ]; then say "Hysteria2 is off - turn it on first (item 8)."; continue; fi
         say "Re-running with XRAY_HY2_HOP=${hop_next}..."
         menu_rerun "XRAY_HY2_HOP=${hop_next}" ;;
      13) if [ "${HY2:-off}" != "on" ]; then say "Hysteria2 is off - turn it on first (item 8)."; continue; fi
         if [ "${HY2_HOP:-off}" != "on" ]; then say "Port hopping is off - turn it on first (item 12)."; continue; fi
         say "Re-running with XRAY_HY2_HOP_PORTS=random (recorded range ${HY2_HOP_PORTS:-none} will be replaced)..."
         menu_rerun "XRAY_HY2_HOP_PORTS=random" ;;
      14) menu_switch_port ;;
      0) return 0 ;;
      *) say "invalid choice" ;;
    esac
  done
}

# ------------------------------------------------------------ uninstall ----
do_uninstall() {
  need_root
  if [ -z "$PREFIX" ]; then
    systemctl disable --now "$SERVICE" 2>/dev/null || true
    systemctl disable --now "$FALLBACK_SERVICE" 2>/dev/null || true
    # Stopping the hop unit runs its ExecStop, which removes the
    # REDIRECT rules; run the helper once more in case the unit was
    # already inactive (rules are entries in the live nat table).
    systemctl disable --now "$HOP_SERVICE" 2>/dev/null || true
    [ -f "$HOP_HELPER" ] && "$HOP_HELPER" remove >/dev/null 2>&1 || true
  fi
  rm -f "$SHORTCUT_PATH" "$SETUP_PATH"
  rm -f "${PREFIX}/etc/sysctl.d/99-xray-net-tune.conf" "${PREFIX}/etc/modules-load.d/tcp_bbr.conf"
  rm -f "${UNIT_DIR}/${SERVICE}.service" "${UNIT_DIR}/${FALLBACK_SERVICE}.service" "$HOP_UNIT"
  rm -rf "${UNIT_DIR}/${SERVICE}.service.d"
  rm -rf "$CONF_DIR"
  [ -z "${XRAY_BIN:-}" ] && rm -f "${BIN_DIR}/xray"
  [ -z "$PREFIX" ] && systemctl daemon-reload 2>/dev/null || true
  say "Removed ${SERVICE} (+ fallback if any), its config dir, the managed xray binary, the network tuning file (live sysctl values stay until reboot) and the Hy2 port-hopping rules/unit if any."
  say "Nothing else on this machine was touched."
  exit 0
}

# ----------------------------------------------------------------- main ----
case "${1:-}" in
  --uninstall) do_uninstall ;;
  --menu) show_menu; exit 0 ;;
  --print-link)
    load_state
    [ -n "${UUID:-}" ] || die "no state found at $STATE — run the installer first"
    prep_print_vars
    print_link
    exit 0 ;;
  --sub-url)
    load_state
    [ -n "${SUB_TOKEN:-}" ] || die "subscription is off - enable it via: xr -> 10"
    prep_print_vars
    sub_base="$(sub_base_url)"
    [ -n "$sub_base" ] || die "subscription needs a local fallback site (self/both mode)"
    say "${sub_base}/${SUB_TOKEN}/clash.yaml"
    say "${sub_base}/${SUB_TOKEN}/v2ray.txt"
    exit 0 ;;
esac

need_root
case "$XRAY_DEST_MODE" in external|self|both) ;; *) die "XRAY_DEST_MODE must be external, self or both";; esac
# ---- VLESS port resolution (v1.9.4, random added v1.9.5): explicit
# env wins; otherwise the port recorded in state (re-runs keep it —
# no silent fall back to 443, and a previously drawn random port is
# kept, never redrawn); otherwise a fresh install: interactive
# terminals are asked 443 / custom / random, non-interactive runs
# keep the old default 443. XRAY_PORT=random draws a fresh free high
# port on this run; only the drawn number is recorded in state.
OLD_PORT=""; OLD_SELF_PORT=""
if [ -f "$STATE" ]; then
  OLD_PORT="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${PORT:-}" )"
  OLD_SELF_PORT="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${SELF_PORT:-}" )"
fi
if [ -n "$XRAY_PORT_ENV" ]; then
  XRAY_PORT="$XRAY_PORT_ENV"
elif [ -n "$OLD_PORT" ]; then
  XRAY_PORT="$OLD_PORT"
elif [ -t 0 ] && [ -t 1 ]; then
  say "VLESS listen port:"
  say "  1) 443 (default, looks like ordinary HTTPS)"
  say "  2) custom port"
  say "  3) random high port (${RANDOM_PORT_LO}-${RANDOM_PORT_HI}, verified free; more conspicuous than 443)"
  printf 'choice [1]: '
  read -r _port_choice || _port_choice=""
  case "${_port_choice:-1}" in
    1|"") XRAY_PORT=443 ;;
    2) printf 'custom TCP port (1-65535): '
       read -r XRAY_PORT || XRAY_PORT=""
       valid_port "$XRAY_PORT" || die "invalid port: ${XRAY_PORT:-<empty>} (integer 1-65535) — nothing installed" ;;
    3) XRAY_PORT="random" ;;
    *) die "invalid choice: $_port_choice — nothing installed" ;;
  esac
else
  XRAY_PORT=443
fi
if is_random_spec "$XRAY_PORT"; then
  _self_excl=""
  valid_port "${XRAY_SELF_PORT_ENV:-}" && _self_excl="$XRAY_SELF_PORT_ENV"
  XRAY_PORT="$(pick_random_port "$OLD_PORT" "$OLD_SELF_PORT" "$_self_excl")" \
    || die "could not find a free random VLESS port after 100 tries — nothing was changed"
  say_random_port "VLESS port" "$XRAY_PORT"
fi
valid_port "$XRAY_PORT" || die "invalid XRAY_PORT: $XRAY_PORT (integer 1-65535, or 'random')"
check_vless_port_reserved "$XRAY_PORT" "VLESS"
if [ -n "$OLD_PORT" ] && [ "$OLD_PORT" != "$XRAY_PORT" ]; then
  say "VLESS port switch: TCP ${OLD_PORT} -> ${XRAY_PORT} (credentials kept; clients must update their port; allow TCP ${XRAY_PORT} in the cloud panel/firewall)."
fi
# Fallback implementation for self/both: env wins; otherwise whatever the
# previous run recorded in state; otherwise python.
FALLBACK_KIND="$XRAY_FALLBACK"
if [ -z "$FALLBACK_KIND" ] && [ -f "$STATE" ]; then
  FALLBACK_KIND="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${FALLBACK:-python}" )"
fi
FALLBACK_KIND="${FALLBACK_KIND:-python}"
case "$FALLBACK_KIND" in python|nginx) ;; *) die "XRAY_FALLBACK must be 'python' or 'nginx'";; esac
if [ "$XRAY_DEST_MODE" = "both" ]; then
  if [ -n "$XRAY_SELF_PORT_ENV" ]; then
    XRAY_SELF_PORT="$XRAY_SELF_PORT_ENV"
  elif [ -n "$OLD_SELF_PORT" ]; then
    XRAY_SELF_PORT="$OLD_SELF_PORT"
  else
    XRAY_SELF_PORT=8443
  fi
  if is_random_spec "$XRAY_SELF_PORT"; then
    XRAY_SELF_PORT="$(pick_random_port "$XRAY_PORT" "$OLD_SELF_PORT" "$OLD_PORT")" \
      || die "could not find a free random self VLESS port after 100 tries — nothing was changed"
    say_random_port "self VLESS port" "$XRAY_SELF_PORT"
  fi
  valid_port "$XRAY_SELF_PORT" || die "invalid XRAY_SELF_PORT: $XRAY_SELF_PORT (integer 1-65535, or 'random')"
  check_vless_port_reserved "$XRAY_SELF_PORT" "self VLESS"
  if [ "$XRAY_SELF_PORT" = "$XRAY_PORT" ]; then
    if [ -n "$XRAY_SELF_PORT_ENV" ]; then
      die "both mode needs XRAY_PORT != XRAY_SELF_PORT (both are $XRAY_PORT)"
    fi
    # The chosen main port landed on the self inbound's recorded/
    # default port: shift the self inbound to the next candidate
    # (8443 upward, skipping the main port and reserved ports).
    _cand=8443
    while [ "$_cand" = "$XRAY_PORT" ] || [ "$_cand" = "$FALLBACK_PORT" ] || [ "$_cand" = "80" ]; do
      _cand=$((_cand + 1))
    done
    say "both mode: main port TCP ${XRAY_PORT} collides with the self inbound — self inbound moved to TCP ${_cand} (set XRAY_SELF_PORT to choose explicitly)."
    XRAY_SELF_PORT="$_cand"
  fi
  if [ -n "$OLD_SELF_PORT" ] && [ "$OLD_SELF_PORT" != "$XRAY_SELF_PORT" ]; then
    say "self VLESS port switch: TCP ${OLD_SELF_PORT} -> ${XRAY_SELF_PORT} (credentials kept; clients and the subscription URL must update their port)."
  fi
fi

# ---- Hysteria2 (optional inbound): env wins, then state, else off.
if [ -z "$XRAY_HY2" ] && [ -f "$STATE" ]; then
  XRAY_HY2="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${HY2:-}" )"
fi
case "$XRAY_HY2" in on|1|yes) HY2_ON=1;; *) HY2_ON=0;; esac
if [ -z "$XRAY_HY2_PORT" ] && [ -f "$STATE" ]; then
  XRAY_HY2_PORT="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${HY2_PORT:-}" )"
fi
XRAY_HY2_PORT="${XRAY_HY2_PORT:-8443}"

# ---- Hy2 port hopping (v1.9): env wins, then state, else off. The
# recorded preference survives Hy2 itself being off (same pattern as
# HY2_PORT); HY2_HOP_ON is the effective flag (preference on AND Hy2 on).
if [ -z "$XRAY_HY2_HOP" ] && [ -f "$STATE" ]; then
  XRAY_HY2_HOP="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${HY2_HOP:-}" )"
fi
case "$XRAY_HY2_HOP" in on|1|yes) HY2_HOP="on";; *) HY2_HOP="off";; esac
if [ -z "$XRAY_HY2_HOP_PORTS" ] && [ -f "$STATE" ]; then
  XRAY_HY2_HOP_PORTS="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${HY2_HOP_PORTS:-}" )"
fi
HY2_HOP_PORTS="${XRAY_HY2_HOP_PORTS:-}"
# v1.9.2: XRAY_HY2_HOP_PORTS=random is a one-shot instruction (xr menu
# item 13): generate a FRESH random range on this run, replacing the
# recorded one. It is never a value that may land in state — resolve it
# to a flag plus the previously recorded range, and point
# XRAY_HY2_HOP_PORTS back at that recorded value so the post-load
# win-back cannot resurrect the literal word "random"; the generation
# block below overwrites both when hopping is effectively on.
HOP_RANDOMIZE=0; HOP_PREV_PORTS=""
if [ "$HY2_HOP_PORTS" = "random" ]; then
  HOP_RANDOMIZE=1
  HY2_HOP_PORTS=""
  if [ -f "$STATE" ]; then
    HY2_HOP_PORTS="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${HY2_HOP_PORTS:-}" )"
  fi
  HOP_PREV_PORTS="$HY2_HOP_PORTS"
  XRAY_HY2_HOP_PORTS="$HY2_HOP_PORTS"
fi
if [ -z "$XRAY_HY2_HOP_INTERVAL" ] && [ -f "$STATE" ]; then
  XRAY_HY2_HOP_INTERVAL="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${HY2_HOP_INTERVAL:-}" )"
fi
HY2_HOP_INTERVAL="${XRAY_HY2_HOP_INTERVAL:-30}"
case "$HY2_HOP_INTERVAL" in ''|*[!0-9]*) die "invalid XRAY_HY2_HOP_INTERVAL: $HY2_HOP_INTERVAL (seconds, integer)";; esac
[ "$HY2_HOP_INTERVAL" -ge 5 ] && [ "$HY2_HOP_INTERVAL" -le 3600 ] || die "XRAY_HY2_HOP_INTERVAL out of range: $HY2_HOP_INTERVAL (5-3600)"
HY2_HOP_ON=0
[ "$HY2_ON" = "1" ] && [ "$HY2_HOP" = "on" ] && HY2_HOP_ON=1
# v1.9.1: no range from env or state -> generate a per-install random
# 8192-port block on first enable (start 10000-24575, end <= 32766:
# below the default ephemeral range 32768+, so the REDIRECT cannot
# swallow replies to this machine's own outbound UDP). The generated
# value is written back through XRAY_HY2_HOP_PORTS so the post-load
# win-back keeps it, and save_state then persists it — re-runs and
# menu toggles reuse the same range, clients never see it change.
# v1.9.2: the same generation also runs when XRAY_HY2_HOP_PORTS=random
# was given (HOP_RANDOMIZE), replacing the recorded range on purpose.
if [ "$HOP_RANDOMIZE" = "1" ] && [ "$HY2_HOP_ON" != "1" ]; then
  warn "XRAY_HY2_HOP_PORTS=random ignored: Hy2 port hopping is not on (recorded range kept)."
fi
if [ "$HY2_HOP_ON" = "1" ] && { [ -z "$HY2_HOP_PORTS" ] || [ "$HOP_RANDOMIZE" = "1" ]; }; then
  HOP_SEED="$(od -An -tu2 -N2 /dev/urandom 2>/dev/null | tr -d ' ')"
  case "$HOP_SEED" in ''|*[!0-9]*) HOP_SEED=0;; esac
  HOP_GEN_LO=$(( 10000 + HOP_SEED % 14576 ))
  HY2_HOP_PORTS="${HOP_GEN_LO}-$((HOP_GEN_LO + 8191))"
  XRAY_HY2_HOP_PORTS="$HY2_HOP_PORTS"
  if [ "$HOP_RANDOMIZE" = "1" ] && [ -n "$HOP_PREV_PORTS" ]; then
    say "Hy2 port hopping: regenerated a random 8192-port range: UDP ${HY2_HOP_PORTS} (replaces ${HOP_PREV_PORTS}; kept in state - update the cloud panel range and re-import client links; subscriptions refresh automatically)."
  else
    say "Hy2 port hopping: generated a random 8192-port range for this install: UDP ${HY2_HOP_PORTS} (kept in state; set XRAY_HY2_HOP_PORTS to choose your own)."
  fi
fi
if [ "$HY2_HOP_ON" = "1" ]; then
  case "$HY2_HOP_PORTS" in *[!0-9-]*) die "invalid XRAY_HY2_HOP_PORTS: $HY2_HOP_PORTS (format: 20000-30000)";; esac
  [ "$(printf '%s' "$HY2_HOP_PORTS" | tr -cd '-' | wc -c)" = "1" ] || die "invalid XRAY_HY2_HOP_PORTS: $HY2_HOP_PORTS (format: 20000-30000)"
  HOP_LO="${HY2_HOP_PORTS%%-*}"; HOP_HI="${HY2_HOP_PORTS##*-}"
  valid_port "$HOP_LO" && valid_port "$HOP_HI" || die "invalid XRAY_HY2_HOP_PORTS: $HY2_HOP_PORTS"
  [ "$HOP_LO" -lt "$HOP_HI" ] || die "XRAY_HY2_HOP_PORTS must be an increasing range: $HY2_HOP_PORTS"
  [ $((HOP_HI - HOP_LO + 1)) -le 20000 ] || die "XRAY_HY2_HOP_PORTS range too wide (max 20000 ports): $HY2_HOP_PORTS"
  if [ "$HOP_LO" -le "$XRAY_HY2_PORT" ] && [ "$XRAY_HY2_PORT" -le "$HOP_HI" ]; then
    warn "hop range $HY2_HOP_PORTS includes the Hy2 listen port $XRAY_HY2_PORT - harmless (it redirects to itself), just noting it."
  fi
fi

# ---- Network tuning (v1.8): env wins, then state, else on.
if [ -z "$XRAY_NET_TUNE" ] && [ -f "$STATE" ]; then
  XRAY_NET_TUNE="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${NET_TUNE:-}" )"
fi
case "$XRAY_NET_TUNE" in off|0|no) NET_TUNE="off";; *) NET_TUNE="on";; esac
# Buffer cap in MiB: env wins, then state, else 32.
if [ -z "$XRAY_NET_TUNE_BUF" ] && [ -f "$STATE" ]; then
  XRAY_NET_TUNE_BUF="$( . "$STATE" >/dev/null 2>&1; printf '%s' "${NET_TUNE_BUF:-}" )"
fi
NET_TUNE_BUF="${XRAY_NET_TUNE_BUF:-32}"
case "$NET_TUNE_BUF" in ''|*[!0-9]*) die "invalid XRAY_NET_TUNE_BUF: $NET_TUNE_BUF (MiB, integer 4-1024)";; esac
[ "$NET_TUNE_BUF" -ge 4 ] && [ "$NET_TUNE_BUF" -le 1024 ] || die "XRAY_NET_TUNE_BUF out of range: $NET_TUNE_BUF (MiB, 4-1024)"
TUNE_BUF_BYTES=$((NET_TUNE_BUF * 1048576))
if [ "$HY2_ON" = "1" ]; then
  valid_port "$XRAY_HY2_PORT" || die "invalid XRAY_HY2_PORT: $XRAY_HY2_PORT"
  if [ -n "$XRAY_HY2_CERT" ] && [ ! -f "$XRAY_HY2_CERT" ]; then die "XRAY_HY2_CERT not found: $XRAY_HY2_CERT"; fi
  if [ -n "$XRAY_HY2_KEY" ] && [ ! -f "$XRAY_HY2_KEY" ]; then die "XRAY_HY2_KEY not found: $XRAY_HY2_KEY"; fi
  [ -z "$XRAY_HY2_CERT" ] || [ -n "$XRAY_HY2_KEY" ] || die "XRAY_HY2_CERT and XRAY_HY2_KEY must be given together"
  [ -z "$XRAY_HY2_KEY" ] || [ -n "$XRAY_HY2_CERT" ] || die "XRAY_HY2_CERT and XRAY_HY2_KEY must be given together"
fi

# Port occupancy: refuse to stomp on someone else's listener.
check_port_free() { # port [recorded-old-port] — refuse to stomp on
  # someone else's listener. Our own running service on its recorded
  # port is fine (re-run/switch-away); anything else on the target
  # port — sshd on 443 included — blocks BEFORE anything is changed.
  [ -n "$PREFIX" ] && return 0
  command -v ss >/dev/null 2>&1 || return 0
  tcp_port_listening "$1" || return 0
  local owner; owner="$(tcp_port_owner "$1")"
  if [ "$owner" = "xray" ] && [ -n "${2:-}" ] && [ "$1" = "$2" ] \
     && systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
    return 0
  fi
  if [ -z "$owner" ] && [ -n "${2:-}" ] && [ "$1" = "$2" ] \
     && systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
    return 0
  fi
  case "$owner" in
    sshd) die "TCP port $1 is occupied by sshd (SSH) — move sshd to another port first (keep a working SSH port!), or pick another VLESS port (XRAY_PORT=<port>, XRAY_PORT=random / xr menu item 14). Nothing was changed." ;;
    xray) die "TCP port $1 is already listened on by another xray process (not this install's recorded port) — free it first or pick another VLESS port. Nothing was changed." ;;
    "")   die "TCP port $1 is already in use by something else — free it first or pick another VLESS port (XRAY_PORT=<port>, XRAY_PORT=random / xr menu item 14). Nothing was changed." ;;
    *)    die "TCP port $1 is already in use by '${owner}' — free it first or pick another VLESS port (XRAY_PORT=<port>, XRAY_PORT=random / xr menu item 14). Nothing was changed." ;;
  esac
}
check_udp_port_free() {
  if [ -z "$PREFIX" ] && command -v ss >/dev/null 2>&1; then
    if ss -uln 2>/dev/null | grep -qE "[:.]$1[[:space:]]"; then
      if ! systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        die "UDP port $1 is already in use by something else — change XRAY_HY2_PORT or free it first (a sing-box Hy2 on the same UDP port conflicts: Xray and sing-box cannot share it)"
      fi
    fi
  fi
}
check_port_free "$XRAY_PORT" "$OLD_PORT"
[ "$XRAY_DEST_MODE" = "both" ] && check_port_free "$XRAY_SELF_PORT" "$OLD_SELF_PORT"
[ "$HY2_ON" = "1" ] && check_udp_port_free "$XRAY_HY2_PORT"

ensure_deps
resolve_core_version
# Hysteria2 (transport + protocol) exists in Xray-core since v26.3.27.
if [ "$HY2_ON" = "1" ] && ! ver_ge "$XRAY_VERSION" "26.3.27"; then
  die "XRAY_HY2=on needs Xray-core >= 26.3.27 (resolved: $XRAY_VERSION) — re-run with XRAY_VERSION=latest or a newer pinned version"
fi
install_xray
mkdir -p "$CONF_DIR" "$UNIT_DIR"

# ---- network tuning: applied on every run so the recorded choice
# survives core upgrades and menu re-runs (never silently reverted).
if [ "$NET_TUNE" = "on" ]; then apply_net_tune; else remove_net_tune; fi

# ---- resolve mode parameters
SELF_PORT_SAVED=""; SELF_SNI_SAVED=""
if [ "$XRAY_DEST_MODE" != "external" ]; then
  [ -n "$XRAY_DOMAIN" ] || die "self/both mode needs XRAY_DOMAIN=<your domain, DNS pointing to this server>"
  CERT_SRC=""
  if certpair="$(find_cert "$XRAY_DOMAIN")"; then
    :
  elif [ "$XRAY_AUTO_CERT" = "1" ] && issue_cert "$XRAY_DOMAIN" && certpair="$(find_cert "$XRAY_DOMAIN")"; then
    say "Certificate issued for $XRAY_DOMAIN."
  else
    die "no certificate found for $XRAY_DOMAIN (checked XRAY_CERT, ~/.acme.sh incl. _ecc, /etc/letsencrypt) and auto-issue is unavailable or failed. Issue one manually, e.g. acme.sh --issue -d $XRAY_DOMAIN --standalone, or pass XRAY_CERT/XRAY_KEY."
  fi
  CERT_FILE="${certpair%% *}"; KEY_FILE="${certpair##* }"
  case "$CERT_FILE" in "${HOME:-/root}/.acme.sh/"*) CERT_SRC="acme";; esac
  if [ "$CERT_SRC" = "acme" ]; then
    # Copy the acme.sh-managed cert into our own dir and register a reload
    # hook, so automatic renewals land here and restart the fallback site.
    local_ecc=""
    case "$CERT_FILE" in *"_ecc/"*) local_ecc="--ecc";; esac
    mkdir -p "$CONF_DIR"
    # When Hy2 is on it serves this same cert from the Xray process, so a
    # renewal must restart xray-reality as well as the fallback site.
    RELOAD_UNITS="$FALLBACK_SERVICE"
    [ "$HY2_ON" = "1" ] && RELOAD_UNITS="${FALLBACK_SERVICE} ${SERVICE}"
    if "${HOME:-/root}/.acme.sh/acme.sh" --install-cert -d "$XRAY_DOMAIN" $local_ecc \
         --fullchain-file "${CONF_DIR}/fullchain.pem" --key-file "${CONF_DIR}/privkey.pem" \
         --reloadcmd "systemctl restart ${RELOAD_UNITS}" >/dev/null 2>&1; then
      CERT_FILE="${CONF_DIR}/fullchain.pem"; KEY_FILE="${CONF_DIR}/privkey.pem"
      say "acme.sh renewal hook registered (renewed cert -> ${CONF_DIR}, restarts ${RELOAD_UNITS})."
    else
      warn "acme.sh --install-cert failed; using the cert in place — renewals will need a manual ${FALLBACK_SERVICE} restart."
    fi
  fi
  say "Self inbound: $XRAY_DOMAIN with cert $CERT_FILE"
  # Sanity: DNS should point at this machine (warning only — proxies/VPN mgmt exist).
  dns_ip="$(getent hosts "$XRAY_DOMAIN" 2>/dev/null | awk 'NR==1{print $1}')"
  my_ip="$(public_ipv4)"
  if [ -n "$dns_ip" ] && [ -n "$my_ip" ] && [ "$dns_ip" != "$my_ip" ]; then
    warn "$XRAY_DOMAIN resolves to $dns_ip but this server's public IP looks like $my_ip"
  fi
fi
# external mode + Hy2 + an explicit domain: Hy2 still wants a real cert —
# resolve one the same way (acme copies land in CONF_DIR; renewal restarts
# the main service, which is the process serving Hy2).
HY2_DOMAIN_CERT_FILE=""; HY2_DOMAIN_KEY_FILE=""
if [ "$XRAY_DEST_MODE" = "external" ] && [ "$HY2_ON" = "1" ] && [ -n "$XRAY_DOMAIN" ] && [ -z "$XRAY_HY2_CERT" ]; then
  if hcertpair="$(find_cert "$XRAY_DOMAIN")"; then
    :
  elif [ "$XRAY_AUTO_CERT" = "1" ] && issue_cert "$XRAY_DOMAIN" && hcertpair="$(find_cert "$XRAY_DOMAIN")"; then
    say "Certificate issued for $XRAY_DOMAIN (for Hy2)."
  else
    die "no certificate found for $XRAY_DOMAIN (for Hy2) and auto-issue is unavailable or failed — or drop XRAY_DOMAIN to use a self-signed Hy2 cert instead"
  fi
  HY2_DOMAIN_CERT_FILE="${hcertpair%% *}"; HY2_DOMAIN_KEY_FILE="${hcertpair##* }"
  case "$HY2_DOMAIN_CERT_FILE" in
    "${HOME:-/root}/.acme.sh/"*)
      h_ecc=""; case "$HY2_DOMAIN_CERT_FILE" in *"_ecc/"*) h_ecc="--ecc";; esac
      if "${HOME:-/root}/.acme.sh/acme.sh" --install-cert -d "$XRAY_DOMAIN" $h_ecc \
           --fullchain-file "${CONF_DIR}/fullchain.pem" --key-file "${CONF_DIR}/privkey.pem" \
           --reloadcmd "systemctl restart ${SERVICE}" >/dev/null 2>&1; then
        HY2_DOMAIN_CERT_FILE="${CONF_DIR}/fullchain.pem"; HY2_DOMAIN_KEY_FILE="${CONF_DIR}/privkey.pem"
        say "acme.sh renewal hook registered for the Hy2 cert (restarts ${SERVICE})."
      else
        warn "acme.sh --install-cert failed for the Hy2 cert; using it in place — renewals will need a manual ${SERVICE} restart."
      fi ;;
  esac
fi
case "$XRAY_DEST_MODE" in
  external)
    SNI="$XRAY_DEST_HOST"
    LINK_HOST="${XRAY_ADDR:-$(public_ipv4)}" ;;
  self)
    SNI="$XRAY_DOMAIN"
    LINK_HOST="${XRAY_ADDR:-$XRAY_DOMAIN}" ;;
  both)
    SNI="$XRAY_DEST_HOST"
    LINK_HOST="${XRAY_ADDR:-$(public_ipv4)}"
    SELF_PORT_SAVED="$XRAY_SELF_PORT"; SELF_SNI_SAVED="$XRAY_DOMAIN" ;;
esac
[ -n "$LINK_HOST" ] || { LINK_HOST="YOUR_SERVER_IP"; warn "could not auto-detect public IPv4 — replace YOUR_SERVER_IP in the client link, or re-run with XRAY_ADDR=<ip>"; }

# ---- credentials: reuse state when mode & snis still match the
# request. Port changes alone KEEP the credentials (v1.9.4) — switching
# 443 -> another port must not invalidate every imported client.
load_state
# load_state just sourced state.env: an explicit XRAY_NET_TUNE env must
# win over the recorded NET_TUNE (the resolution above already applied
# it; this keeps save_state from writing the old value back).
case "${XRAY_NET_TUNE}" in off|0|no) NET_TUNE="off";; on|1|yes) NET_TUNE="on";; esac
[ -n "${XRAY_NET_TUNE_BUF:-}" ] && NET_TUNE_BUF="$XRAY_NET_TUNE_BUF"
# Same for the hop settings: load_state just overwrote them with the
# recorded values; explicit env (already resolved above) must win back.
case "${XRAY_HY2_HOP}" in on|1|yes) HY2_HOP="on";; off|0|no) HY2_HOP="off";; esac
[ -n "${XRAY_HY2_HOP_PORTS:-}" ] && HY2_HOP_PORTS="$XRAY_HY2_HOP_PORTS"
[ -n "${XRAY_HY2_HOP_INTERVAL:-}" ] && HY2_HOP_INTERVAL="$XRAY_HY2_HOP_INTERVAL"
HY2_HOP_ON=0
[ "$HY2_ON" = "1" ] && [ "${HY2_HOP:-off}" = "on" ] && HY2_HOP_ON=1
if [ -n "${UUID:-}" ] && [ -n "${PRIVATE_KEY:-}" ] \
   && [ "${MODE:-}" = "$XRAY_DEST_MODE" ] && [ "${SNI:-}" = "$SNI" ] \
   && [ "${SELF_SNI:-}" = "$SELF_SNI_SAVED" ]; then
  say "Reusing existing credentials from state (UUID / keys / shortId unchanged)."
else
  [ -n "${UUID:-}" ] && say "Parameters changed — generating fresh credentials."
  gen_credentials
fi

# ---- Hysteria2: credentials + certificate (state-persistent).
# When Hy2 is off, whatever state recorded (auth/obfs/port) is written back
# untouched, so turning it back on later restores the same client link.
HY2="off"; HY2_CERT_FILE=""; HY2_KEY_FILE=""
# (HY2_CERT_MODE / HY2_PIN keep whatever load_state read: they describe the
# stored setup even while Hy2 is off, and menu re-runs rely on them.)
if [ "$HY2_ON" = "1" ]; then
  HY2="on"
  HY2_PORT="$XRAY_HY2_PORT"
  # HY2_AUTH / HY2_OBFS arrive from state via load_state; generate once.
  [ -n "${HY2_AUTH:-}" ] || HY2_AUTH="$(rand_hex 16)"
  [ -n "${HY2_OBFS:-}" ] || HY2_OBFS="$(rand_hex 16)"
  if [ -n "$XRAY_HY2_CERT" ]; then
    HY2_CERT_MODE="custom"; HY2_CERT_FILE="$XRAY_HY2_CERT"; HY2_KEY_FILE="$XRAY_HY2_KEY"
    HY2_SNI="${XRAY_HY2_SNI:-${XRAY_DOMAIN:-www.bing.com}}"
  elif [ "$XRAY_DEST_MODE" != "external" ]; then
    HY2_CERT_MODE="domain"; HY2_CERT_FILE="$CERT_FILE"; HY2_KEY_FILE="$KEY_FILE"
    HY2_SNI="$XRAY_DOMAIN"
  elif [ -n "$HY2_DOMAIN_CERT_FILE" ]; then
    HY2_CERT_MODE="domain"; HY2_CERT_FILE="$HY2_DOMAIN_CERT_FILE"; HY2_KEY_FILE="$HY2_DOMAIN_KEY_FILE"
    HY2_SNI="$XRAY_DOMAIN"
  else
    HY2_CERT_MODE="selfsigned"
    HY2_SNI="${XRAY_HY2_SNI:-www.bing.com}"
    HY2_CERT_FILE="${CONF_DIR}/hy2-cert.pem"; HY2_KEY_FILE="${CONF_DIR}/hy2-key.pem"
    if [ ! -f "$HY2_CERT_FILE" ] || [ ! -f "$HY2_KEY_FILE" ]; then
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout "$HY2_KEY_FILE" -out "$HY2_CERT_FILE" -days 3650 \
        -subj "/CN=${HY2_SNI}" -addext "subjectAltName=DNS:${HY2_SNI}" 2>/dev/null \
        || die "failed to generate the self-signed Hy2 certificate"
      chmod 600 "$HY2_KEY_FILE"; chmod 644 "$HY2_CERT_FILE"
      say "Hy2: generated a self-signed certificate (SNI ${HY2_SNI})."
    fi
  fi
  if [ "$HY2_CERT_MODE" != "domain" ]; then
    # Pin = SHA-256 of the leaf certificate (DER) in hex: what Xray-core
    # clients verify as pinnedPeerCertSha256; links carry it as pinSHA256.
    HY2_PIN="$(openssl x509 -in "$HY2_CERT_FILE" -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
    [ -n "$HY2_PIN" ] || die "could not compute the Hy2 certificate pin from $HY2_CERT_FILE"
  fi
  say "Hy2 inbound: UDP ${HY2_PORT}, SNI ${HY2_SNI}, cert mode ${HY2_CERT_MODE}."
fi

PORT_SAVED="$XRAY_PORT"; MODE_SAVED="$XRAY_DEST_MODE"; SNI_SAVED="$SNI"; LINK_HOST_SAVED="$LINK_HOST"
save_state

if [ "$XRAY_DEST_MODE" != "external" ]; then
  write_fallback "$CERT_FILE" "$KEY_FILE" "$XRAY_DOMAIN"
fi
write_config
write_service

if [ -z "$PREFIX" ]; then
  systemctl daemon-reload
  # `enable --now` does NOT restart an already-running unit: on a re-run the
  # old process would keep serving the OLD config from memory (v1.6.1 fix —
  # this bit for real: Hy2 config written to disk, service "active", but no
  # UDP listener and every client at -1). Always restart explicitly.
  if [ "$XRAY_DEST_MODE" != "external" ]; then
    systemctl enable "$FALLBACK_SERVICE" >/dev/null 2>&1 || true
    systemctl restart "$FALLBACK_SERVICE"
  fi
  systemctl enable "$SERVICE" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE"
  systemctl is-active --quiet "$SERVICE" || { journalctl -u "$SERVICE" -n 30 --no-pager; die "service failed to start"; }
  say "Service ${SERVICE} is running."
  if [ "$HY2_ON" = "1" ] && command -v ss >/dev/null 2>&1; then
    sleep 1
    ss -uln 2>/dev/null | grep -qE "[:.]${XRAY_HY2_PORT}[[:space:]]" \
      || warn "Hy2 is enabled but nothing is listening on UDP ${XRAY_HY2_PORT} — check: journalctl -u ${SERVICE} -n 30"
  fi
  fw_args=("${XRAY_PORT}/tcp")
  [ "$XRAY_DEST_MODE" = "both" ] && fw_args+=("${XRAY_SELF_PORT}/tcp")
  [ "$HY2_ON" = "1" ] && fw_args+=("${XRAY_HY2_PORT}/udp")
  [ "$HY2_HOP_ON" = "1" ] && fw_args+=("$(hop_range_colon)/udp")
  open_firewall "${fw_args[@]}"
else
  say "Dry local run (prefix set): systemd steps skipped."
fi

# ---- Hy2 port hopping: (re)apply the REDIRECT ruleset, or make sure a
# previous one is fully gone (Hy2 off, or hopping turned off).
if [ "$HY2_HOP_ON" = "1" ]; then apply_hy2_hop; else remove_hy2_hop; fi

if [ -z "$PREFIX" ]; then
  case "$XRAY_DEST_MODE" in
    external) smoke_test "$XRAY_PORT" "$XRAY_DEST_HOST" ;;
    self)     smoke_test "$XRAY_PORT" "$XRAY_DOMAIN" ;;
    both)     smoke_test "$XRAY_PORT" "$XRAY_DEST_HOST"; smoke_test "$XRAY_SELF_PORT" "$XRAY_DOMAIN" ;;
  esac
fi
print_link
# Subscription: XRAY_SUB=on enables hosting on this run (token generated
# once, then kept in state); while a token exists the hosted files are
# refreshed so node changes (Hy2 toggle, port changes) reach subscribers.
if [ "${XRAY_SUB:-}" = "on" ] && [ -z "${SUB_TOKEN:-}" ]; then
  SUB_TOKEN="$(rand_hex 16)"
  persist_sub_token
fi
if [ -n "${SUB_TOKEN:-}" ]; then
  say ""
  say "-- subscription (URLs carry full credentials - keep them private) --"
  write_subscription || warn "subscription files could not be written (see above)"
fi
install_shortcut
say ""
hy2_done=""; [ "$HY2_ON" = "1" ] && hy2_done=" and UDP ${XRAY_HY2_PORT} (Hysteria2)"
[ "$HY2_HOP_ON" = "1" ] && hy2_done="${hy2_done} + UDP ${HY2_HOP_PORTS} (Hy2 port hopping)"
if [ "$XRAY_DEST_MODE" = "both" ]; then
  say "Done. Firewall/cloud panel: allow TCP ${XRAY_PORT} and TCP ${XRAY_SELF_PORT}${hy2_done} inbound if this is a fresh box."
else
  say "Done. Firewall/cloud panel: allow TCP ${XRAY_PORT}${hy2_done} inbound if this is a fresh box."
fi
