#!/usr/bin/env bash
# Discover IPv4 devices on a directly connected LAN and send Wake-on-LAN.
# Linux dependencies: bash 4.4+, iproute2, nmap, python3; sudo (optional).
# Optional name discovery: avahi-resolve-address and nmblookup.
# Support accidental invocation with sh, even on systems where sh is dash.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -euo pipefail
export LC_ALL=C
umask 077

usage() {
  cat <<'EOF'
Usage: wol-lan.sh [-i INTERFACE] [--dry-run] [--no-names] [--plain] [--install-optional] [--terminal]
  -i, --interface IFACE  Scan the specified network interface.
                         Without -i, show an interactive interface menu.
  --dry-run             Show which packets would be sent, without sending.
  --no-names            Skip new hostname lookups; keep cached names.
  --plain               Use the numbered menu instead of the arrow-key menu.
  --install-optional    Also offer missing mDNS and NetBIOS lookup tools.
  --terminal            Open a new graphical terminal window.
  -h, --help             Show this help.

Run as your normal user. Missing required tools trigger an install prompt.
If sudo is available, it is used for ARP discovery and approved installs.
Previously discovered MACs are cached per network.
EOF
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
# A desktop file manager usually starts executables with no controlling TTY
# and /dev/null (or a closed descriptor) as stdin. Leave redirected/piped
# terminal use alone. The explicit option is useful for custom launchers.
launch_terminal() {
  local script_path terminal wrapper
  local -a candidates=() command_line=()
  script_path=$(readlink -f -- "$0") || die 'Could not resolve script path.'
  wrapper='
    export WOL_LAN_IN_TERMINAL=1
    bash "$@"
    result=$?
    if ((result != 0)); then printf "\nScript exited with status %s.\n" "$result"; fi
    printf "\nPress Enter to close this terminal..."
    IFS= read -r _ || true
    exit 0
  '
  command_line=(bash -c "$wrapper" wol-lan "$script_path" "$@")

  # Prefer the desktop's configured default when available, then KDE/GNOME
  # and other common terminal emulators. Arguments are passed as an array.
  candidates=(xdg-terminal-exec)
  case "${XDG_CURRENT_DESKTOP:-}:${DESKTOP_SESSION:-}" in
    *KDE*|*kde*|*plasma*) candidates+=(konsole) ;;
    *GNOME*|*gnome*) candidates+=(gnome-terminal kgx) ;;
    *XFCE*|*xfce*) candidates+=(xfce4-terminal) ;;
    *MATE*|*mate*) candidates+=(mate-terminal) ;;
  esac
  candidates+=(konsole gnome-terminal kgx xfce4-terminal mate-terminal
               x-terminal-emulator xterm alacritty kitty foot wezterm ghostty)
  for terminal in "${candidates[@]}"; do
    command -v "$terminal" >/dev/null 2>&1 || continue
    case "$terminal" in
      xdg-terminal-exec) "$terminal" "${command_line[@]}" && return 0 ;;
      gnome-terminal|kgx) "$terminal" -- "${command_line[@]}" && return 0 ;;
      xfce4-terminal|mate-terminal) "$terminal" -x "${command_line[@]}" && return 0 ;;
      kitty|foot) "$terminal" "${command_line[@]}" && return 0 ;;
      wezterm) "$terminal" start -- "${command_line[@]}" && return 0 ;;
      *) "$terminal" -e "${command_line[@]}" && return 0 ;;
    esac
  done
  die 'No working graphical terminal found. Open a terminal and run: bash wol-lan.sh'
}

# Explicit --terminal is consumed here, so the child does not relaunch.
force_terminal=0
declare -a launch_args=()
for arg in "$@"; do
  if [[ $arg == --terminal ]]; then
    force_terminal=1
  else
    launch_args+=("$arg")
  fi
done
set -- "${launch_args[@]}"
if [[ ${WOL_LAN_IN_TERMINAL:-0} != 1 ]] &&
   { ((force_terminal)) ||
     { [[ ! -t 0 && ! -t 1 && ! -t 2 ]] &&
       [[ -n ${DISPLAY:-} || -n ${WAYLAND_DISPLAY:-} ]] &&
       [[ /proc/self/fd/0 -ef /dev/null || ! -e /proc/self/fd/0 ]]; }; }; then
  launch_terminal "$@"
  exit 0
fi

original_args=("$@")
iface=''
dry_run=0
no_names=0
plain=0
install_optional=0
while (($#)); do
  case "$1" in
    -i|--interface) (($# >= 2)) || die 'Missing interface name.'; iface=$2; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    --no-names) no_names=1; shift ;;
    --plain) plain=1; shift ;;
    --install-optional) install_optional=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done
# Only print anything if tools are missing. Check iproute2 functionality,
# since a BusyBox ip command may exist without JSON output support.
declare -a required_missing=() optional_missing=()
check_dependencies() {
  required_missing=()
  optional_missing=()
  if ! command -v ip >/dev/null 2>&1 || ! ip -j -4 addr show >/dev/null 2>&1; then
    required_missing+=(ip)
  fi
  command -v nmap >/dev/null 2>&1 || required_missing+=(nmap)
  if ! command -v python3 >/dev/null 2>&1 ||
     ! python3 -I -c 'import sys, ipaddress, json, socket, concurrent.futures; assert sys.version_info >= (3, 7)' >/dev/null 2>&1; then
    required_missing+=(python3)
  fi
  if ((install_optional)); then
    command -v avahi-resolve-address >/dev/null 2>&1 || optional_missing+=(avahi-resolve-address)
    command -v nmblookup >/dev/null 2>&1 || optional_missing+=(nmblookup)
  fi
}

install_dependencies() {
  check_dependencies
  (( ${#required_missing[@]} || ${#optional_missing[@]} )) || return 0

  local os_id='' os_like='' manager='' tool package answer quoted
  local -a installer=() packages=() privilege=() missing=()
  # Prefer the distro's native package manager if several are installed.
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    os_id=${ID:-}
    os_like=${ID_LIKE:-}
  fi
  if [[ -e /run/ostree-booted ]] && command -v rpm-ostree >/dev/null 2>&1; then
    manager=rpm-ostree
  else
    case " $os_id $os_like " in
      *" nixos "*) manager=nix-shell ;;
      *" guix "*) manager=guix ;;
      *" alpine "*) manager=apk ;;
      *" arch "*) manager=pacman ;;
      *" opensuse "*|*" suse "*|*" opensuse-tumbleweed "*|*" opensuse-leap "*) manager=zypper ;;
      *" fedora "*|*" rhel "*|*" centos "*) manager=dnf ;;
      *" debian "*|*" ubuntu "*) manager=apt ;;
      *" void "*) manager=xbps-install ;;
      *" gentoo "*) manager=emerge ;;
      *" solus "*) manager=eopkg ;;
      *" slackware "*) manager=slackpkg ;;
    esac
  fi
  if [[ -z $manager ]] || ! command -v "$manager" >/dev/null 2>&1; then
    manager=''
    for tool in apt apt-get dnf dnf5 yum pacman zypper apk xbps-install emerge eopkg slackpkg rpm-ostree nix-shell guix; do
      if command -v "$tool" >/dev/null 2>&1; then manager=$tool; break; fi
    done
  fi

  if (( ${#required_missing[@]} )); then
    printf 'Missing required tools: %s\n' "${required_missing[*]}"
  fi
  if (( ${#optional_missing[@]} )); then
    printf 'Missing optional hostname tools: %s\n' "${optional_missing[*]}"
  fi
  if [[ -z $manager ]]; then
    printf 'No supported package manager found. Install the listed tools manually.\n' >&2
    if (( ${#required_missing[@]} )); then return 1; else return 0; fi
  fi

  missing=("${required_missing[@]}" "${optional_missing[@]}")
  for tool in "${missing[@]}"; do
    case "$tool" in
      ip)
        case "$manager" in
          dnf|dnf5|yum|rpm-ostree) package=iproute ;;
          emerge) package=sys-apps/iproute2 ;;
          guix) package=iproute ;;
          *) package=iproute2 ;;
        esac ;;
      nmap)
        case "$manager" in emerge) package=net-analyzer/nmap ;; *) package=nmap ;; esac ;;
      python3)
        case "$manager" in
          pacman) package=python ;;
          emerge) package=dev-lang/python ;;
          guix) package=python ;;
          *) package=python3 ;;
        esac ;;
      avahi-resolve-address)
        case "$manager" in
          apt|apt-get|zypper) package=avahi-utils ;;
          dnf|dnf5|yum|rpm-ostree|apk) package=avahi-tools ;;
          emerge) package=net-dns/avahi ;;
          pacman|nix-shell|guix) package=avahi ;;
          *) package=avahi ;; # Package availability varies on these systems.
        esac ;;
      nmblookup)
        case "$manager" in
          apt|apt-get) package=samba-common-bin ;;
          dnf|dnf5|yum|rpm-ostree|zypper|apk) package=samba-client ;;
          pacman) package=smbclient ;;
          emerge) package=net-fs/samba ;;
          *) package=samba ;;
        esac ;;
      *) continue ;;
    esac
    # Avoid duplicate packages in the install command.
    local exists=0 existing
    for existing in "${packages[@]}"; do
      if [[ $existing == "$package" ]]; then exists=1; break; fi
    done
    ((exists)) || packages+=("$package")
  done

  case "$manager" in
    apt|apt-get) installer=("$manager" install) ;;
    dnf|dnf5|yum) installer=("$manager" install) ;;
    pacman) installer=(pacman -S --needed) ;; # Never perform a partial database refresh.
    zypper) installer=(zypper install) ;;
    apk) installer=(apk add) ;;
    xbps-install) installer=(xbps-install) ;;
    emerge) installer=(emerge --ask) ;;
    eopkg) installer=(eopkg install) ;;
    slackpkg) installer=(slackpkg install) ;;
    rpm-ostree) installer=(rpm-ostree install) ;;
    guix) installer=(guix install) ;;
    nix-shell)
      if [[ ${WOL_LAN_NIX_SHELL:-0} == 1 ]]; then
        printf 'The temporary Nix environment did not provide all requested tools.\n' >&2
        if (( ${#required_missing[@]} )); then return 1; else return 0; fi
      fi
      # NixOS: use a temporary shell instead of modifying system configuration.
      printf -v quoted '%q ' bash "$0" "${original_args[@]}"
      installer=(nix-shell -p "${packages[@]}" --run "export WOL_LAN_NIX_SHELL=1; exec $quoted")
      packages=()
      ;;
  esac

  if [[ $manager != nix-shell && $manager != guix && $manager != rpm-ostree ]] && (( EUID != 0 )); then
    if command -v sudo >/dev/null 2>&1; then
      privilege=(sudo)
    elif command -v doas >/dev/null 2>&1; then
      privilege=(doas)
    else
      printf 'Administrator privileges required. Run this as root, then restart the script:\n  ' >&2
      printf '%q ' "${installer[@]}" "${packages[@]}" >&2
      printf '\n' >&2
      if (( ${#required_missing[@]} )); then return 1; else return 0; fi
    fi
  fi

  printf 'Install using %s? [y/N] ' "$manager"
  read -r answer || answer=''
  if [[ ! $answer =~ ^[yY]([eE][sS])?$ ]]; then
    if (( ${#required_missing[@]} )); then return 1; else return 0; fi
  fi
  if [[ $manager == nix-shell ]]; then
    exec "${installer[@]}"
  fi
  if ! "${privilege[@]}" "${installer[@]}" "${packages[@]}"; then
    printf 'Installation failed. Check the package manager output above.\n' >&2
  fi
  hash -r
  if [[ $manager == guix && -d $HOME/.guix-profile/bin ]]; then
    export PATH="$HOME/.guix-profile/bin:$PATH"
  fi
  check_dependencies
  if (( ${#required_missing[@]} )); then
    if [[ $manager == rpm-ostree ]]; then
      printf 'Layered packages may require a reboot before they become available.\n' >&2
    fi
    printf 'Still missing required tools: %s\n' "${required_missing[*]}" >&2
    return 1
  fi
  if (( ${#optional_missing[@]} )); then
    printf 'Optional tools still missing: %s; continuing.\n' "${optional_missing[*]}" >&2
  fi
}
install_dependencies || die 'Required dependencies are unavailable; cannot scan.'

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Show all interfaces, but only allow selection of an active IPv4 broadcast LAN.
# A route lookup is local; it sends no traffic to the lookup address.
if [[ -z $iface ]]; then
  default_iface=$(ip -j -4 route get 1.1.1.1 2>/dev/null | python3 -I -c '
import json,sys
try: print(json.load(sys.stdin)[0]["dev"])
except (ValueError, IndexError, KeyError): sys.exit(1)
') || default_iface=''
  ip -j -4 addr show > "$tmp/interfaces.json" || die 'Could not enumerate interfaces.'
  python3 -I - "$tmp/interfaces.json" <<'PYIF' > "$tmp/interfaces.tsv"
import ipaddress, json, sys
for dev in json.load(open(sys.argv[1])):
    name = dev["ifname"]
    flags = dev.get("flags", [])
    candidates = [a for a in dev.get("addr_info", [])
                  if a.get("family") == "inet" and a.get("scope") == "global"]
    all_ipv4 = [a for a in dev.get("addr_info", []) if a.get("family") == "inet"]
    ips = [f'{a["local"]}/{a["prefixlen"]}' for a in all_ipv4]
    primary = candidates[0] if candidates else (all_ipv4[0] if all_ipv4 else None)
    subnet = str(ipaddress.IPv4Interface(f'{primary["local"]}/{primary["prefixlen"]}').network) if primary else "-"
    if "LOOPBACK" in flags:
        status = "Loopback"
    elif "UP" not in flags or dev.get("operstate") in ("DOWN", "LOWERLAYERDOWN", "NOTPRESENT"):
        status = "Down"
    elif not candidates:
        status = "No LAN IPv4"
    elif "BROADCAST" not in flags or candidates[0]["prefixlen"] >= 31:
        status = "No broadcast"
    else:
        status = "Available"
    print("\t".join([name, ", ".join(ips) or "-", subnet, status]))
PYIF
  declare -a ifaces=() if_status=()
  default_index=''
  first_available=''
  printf '\nAvailable network interfaces\n'
  printf '%-4s %-18s %-35s %-19s %s\n' '#' 'INTERFACE' 'IPv4 ADDRESS(ES)' 'SUBNET' 'STATUS'
  printf '%s\n' '---------------------------------------------------------------------------------------------'
  while IFS=$'\t' read -r if_name if_ips if_net if_state; do
    ifaces+=("$if_name")
    if_status+=("$if_state")
    number=${#ifaces[@]}
    marker=''
    if [[ $if_state == Available ]]; then
      if [[ -z $first_available ]]; then first_available=$number; fi
      if [[ $if_name == "$default_iface" ]]; then
        default_index=$number
        marker=' (default route)'
      fi
    elif [[ $if_name == "$default_iface" ]]; then
      marker=' (default route; unavailable)'
    fi
    printf '%-4s %-18s %-35s %-19s %s%s\n' "$number" "$if_name" "$if_ips" "$if_net" "$if_state" "$marker"
  done < "$tmp/interfaces.tsv"

  [[ -n $first_available ]] || die 'No active IPv4 broadcast interfaces found.'
  if [[ -z $default_index ]]; then
    default_index=$first_available
    printf '\nNo usable default-route interface; interface %s is suggested.\n' "$default_index"
  fi
  while true; do
    printf '\nSelect an interface [%s], or q to quit: ' "$default_index"
    read -r choice || exit 0
    [[ $choice == q || $choice == Q ]] && exit 0
    choice=${choice:-$default_index}
    if [[ ! $choice =~ ^[1-9][0-9]{0,5}$ ]] || ((choice > ${#ifaces[@]})); then
      printf 'Invalid selection.\n' >&2
      continue
    fi
    idx=$((choice - 1))
    if [[ ${if_status[idx]} != Available ]]; then
      printf 'Interface %s cannot be scanned (%s).\n' "${ifaces[idx]}" "${if_status[idx]}" >&2
      continue
    fi
    iface=${ifaces[idx]}
    break
  done
fi

ip -j -4 addr show dev "$iface" > "$tmp/addr.json" || die "Unknown interface: $iface"
ip -j -4 route show default dev "$iface" > "$tmp/routes.json"
# Determine the directly connected subnet and directed broadcast address.
network_info=$(python3 -I - "$tmp/addr.json" "$tmp/routes.json" <<'PY'
import ipaddress, json, sys
try:
    dev = json.load(open(sys.argv[1]))[0]
    routes = json.load(open(sys.argv[2]))
    addresses = [a for a in dev.get("addr_info", [])
                 if a.get("family") == "inet" and a.get("scope") == "global"]
    if not addresses:
        raise ValueError("No usable IPv4 address on interface")
    preferred = next((r.get("prefsrc") for r in routes if r.get("prefsrc")), None)
    a = next((a for a in addresses if a["local"] == preferred), addresses[0])
    ip = ipaddress.IPv4Interface(f'{a["local"]}/{a["prefixlen"]}')
    net = ip.network
    if net.prefixlen >= 31 or "BROADCAST" not in dev.get("flags", []):
        raise ValueError("Interface does not have an IPv4 broadcast LAN")
    gateway = next((r.get("gateway") for r in routes if r.get("gateway")), "-")
    print(ip.ip, net, net.broadcast_address, net.num_addresses, gateway)
except (ValueError, KeyError, IndexError) as exc:
    sys.exit(str(exc))
PY
) || die 'Could not determine LAN configuration.'
read -r local_ip subnet broadcast count gateway <<< "$network_info"

printf '\nInterface: %s  |  Local IP: %s\nNetwork:   %s  |  Broadcast: %s\n\n' \
  "$iface" "$local_ip" "$subnet" "$broadcast"
if ((count > 4096)); then
  printf 'This network contains %s IPv4 addresses. Scan it? [y/N] ' "$count"
  read -r answer || exit 0
  [[ $answer =~ ^[yY]([eE][sS])?$ ]] || exit 0
fi

# Root can discover devices via ARP even if their firewalls block ping.
scan=(nmap -sn -n -PR -e "$iface")
if (( EUID != 0 )); then
  if command -v sudo >/dev/null && sudo -v; then
    scan=(sudo "${scan[@]}")
  elif command -v doas >/dev/null && doas true; then
    scan=(doas "${scan[@]}")
  else
    printf 'Running without elevated privileges; discovery may miss devices or MAC addresses.\n' >&2
    scan=(nmap -sn -n -e "$iface")
  fi
fi

# Keep Nmap XML intact but display only scan progress, not every host report.
printf 'Scanning %s...\n' "$subnet"
: > "$tmp/scan.xml"
if ! "${scan[@]}" -v --stats-every 1s -oX "$tmp/scan.xml" "$subnet" | python3 -I -u -c '
import re, sys
tty = sys.stdout.isatty()
for line in sys.stdin:
    match = re.search(r"Timing: About ([0-9.]+)% done", line)
    if match:
        pct = min(100, float(match.group(1)))
        bar = "#" * int(pct/5) + "-" * (20-int(pct/5))
        msg = f"Scan [{bar}] {pct:5.1f}%"
        eta = re.search(r"\(([^)]*remaining)\)", line)
        if eta:
            msg += "  " + eta.group(1)
        if tty:
            print("\r" + msg + " " * 12, end="", flush=True)
        else:
            print(msg, flush=True)
    elif line.startswith("Nmap done:"):
        match = re.search(r"\((\d+) hosts? up\).*?in ([0-9.]+) seconds", line)
        if tty:
            print("\r" + " " * 70 + "\r", end="")
        print(f"Scan complete: {match.group(1)} online ({match.group(2)} s)" if match else line.strip(), flush=True)
if tty:
    print()
'; then
  printf 'Scan incomplete; recovering available results.\n' >&2
fi
ip -j -4 neigh show dev "$iface" > "$tmp/neigh.json" || printf '[]\n' > "$tmp/neigh.json"

# Cache is keyed by interface, subnet and gateway (including gateway MAC
# when known). This reduces accidental reuse on a different LAN.
cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/wol-lan"
mkdir -p -- "$cache_dir"
python3 -I - "$tmp" "$cache_dir" "$iface" "$subnet" "$gateway" "$local_ip" "$no_names" <<'PY'
import hashlib, ipaddress, json, os, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor, as_completed
import xml.etree.ElementTree as ET
from pathlib import Path

tmp, cache_dir = map(Path, sys.argv[1:3])
iface, subnet, gateway, local_ip, no_names = sys.argv[3:]
network = ipaddress.ip_network(subnet)
mac_re = re.compile(r"^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$", re.I)

def valid_mac(mac):
    return bool(mac_re.fullmatch(mac)) and not (int(mac[:2], 16) & 1) and mac != "00:00:00:00:00:00"

def clean_name(name):
    return "".join(c for c in name if c.isprintable()).strip()[:100] or "-"

def read_json(path, default):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return default

neighbors = {}
for n in read_json(tmp / "neigh.json", []):
    mac = str(n.get("lladdr", "")).lower()
    if valid_mac(mac):
        neighbors[n.get("dst")] = mac

# Recover complete hosts even if Nmap was interrupted and XML is truncated.
scanned_hosts = []
try:
    for _, element in ET.iterparse(tmp / "scan.xml", events=("end",)):
        if element.tag == "host":
            scanned_hosts.append(element)
except (OSError, ET.ParseError) as exc:
    print(f"Warning: incomplete scan XML; recovered {len(scanned_hosts)} complete host records ({exc}).",
          file=sys.stderr)

gateway_mac = neighbors.get(gateway, "")
for h in scanned_hosts:
    addresses = {a.get("addrtype"): a.get("addr", "") for a in h.findall("address")}
    candidate = addresses.get("mac", "").lower()
    if addresses.get("ipv4") == gateway and valid_mac(candidate):
        gateway_mac = candidate
        break
# One cache file per gateway MAC, so two LANs with the same addressing do not
# overwrite each other. Without a known gateway MAC, use the address-only key.
def cache_path(*parts):
    return cache_dir / (hashlib.sha256("|".join(parts).encode()).hexdigest()[:24] + ".json")

legacy_file = cache_path(iface, subnet, gateway)
cache_file = cache_path(iface, subnet, gateway, gateway_mac) if gateway_mac else legacy_file
stored = read_json(cache_file, {})
if gateway_mac and not cache_file.exists():
    # Reuse a cache written by the earlier version only if it is for this gateway.
    legacy = read_json(legacy_file, {})
    if isinstance(legacy, dict) and legacy.get("gateway_mac") == gateway_mac:
        stored = legacy
if not isinstance(stored, dict):
    stored = {}
old_gateway_mac = stored.get("gateway_mac", "")
old = stored.get("devices", {})
if not isinstance(old, dict):
    old = {}

records = {}
for mac, record in old.items():
    if not valid_mac(mac) or not isinstance(record, dict):
        continue
    try:
        ip = str(ipaddress.IPv4Address(record["ip"]))
        if ipaddress.ip_address(ip) in network and ip != local_ip:
            records[mac] = {"ip": ip, "name": clean_name(str(record.get("name", "-"))),
                            "vendor": clean_name(str(record.get("vendor", "-"))),
                            "status": "cached"}
    except (ValueError, KeyError):
        continue

unknown = []
seen = {}  # MAC -> addresses that answered in this scan
for h in scanned_hosts:
    if h.find("status") is None or h.find("status").get("state") != "up":
        continue
    addr = {a.get("addrtype"): a for a in h.findall("address")}
    if "ipv4" not in addr:
        continue
    ip = str(ipaddress.IPv4Address(addr["ipv4"].get("addr")))
    if ip == local_ip or ipaddress.ip_address(ip) not in network:
        continue
    mac_node = addr.get("mac")
    mac = (mac_node.get("addr", "") if mac_node is not None else "").lower()
    if not valid_mac(mac):
        mac = neighbors.get(ip, "")
    host = h.find("hostnames/hostname")
    name = clean_name(host.get("name", "-") if host is not None else "-")
    vendor = clean_name(mac_node.get("vendor", "-") if mac_node is not None else "-")
    if valid_mac(mac):
        seen.setdefault(mac, []).append(ip)
        prev = records.get(mac, {})
        records[mac] = {"ip": ip, "name": name if name != "-" else prev.get("name", "-"),
                        "vendor": vendor if vendor != "-" else prev.get("vendor", "-"),
                        "status": "online"}
    else:
        unknown.append({"ip": ip, "name": name, "vendor": vendor, "status": "no MAC"})

shared = {mac: addrs for mac, addrs in seen.items() if len(addrs) > 1}
for mac, addrs in shared.items():
    print(f"Warning: {mac} answered for {', '.join(addrs)} (proxy ARP, repeater or multi-IP host); "
          f"only {addrs[-1]} is listed.", file=sys.stderr)
if shared:
    (tmp / "warnings").touch()

# Separate all name lookups from Nmap so slow DNS cannot block discovery.
# Each command is limited to two seconds, with 24 devices looked up in parallel.
getent = shutil.which("getent")
avahi = shutil.which("avahi-resolve-address")
nmblookup = shutil.which("nmblookup")

def lookup_name(record):
    if record["name"] != "-" or record["status"] == "cached":
        return
    ip = record["ip"]
    if getent:
        try:
            p = subprocess.run([getent, "hosts", ip], capture_output=True, text=True, errors="replace", timeout=2)
            if p.returncode == 0:
                for line in p.stdout.splitlines():
                    fields = line.split()
                    if len(fields) >= 2 and fields[0] == ip and fields[1] != ip:
                        record["name"] = clean_name(fields[1])
                        if record["name"] != "-":
                            return
        except (OSError, subprocess.TimeoutExpired):
            pass
    if avahi:
        try:
            p = subprocess.run([avahi, "-4", ip], capture_output=True, text=True, errors="replace", timeout=2)
            if p.returncode == 0:
                fields = p.stdout.strip().split(None, 1)
                if len(fields) == 2 and fields[0] == ip:
                    record["name"] = clean_name(fields[1])
                    if record["name"] != "-":
                        return
        except (OSError, subprocess.TimeoutExpired):
            pass
    if nmblookup:
        try:
            p = subprocess.run([nmblookup, "-A", ip], capture_output=True, text=True, errors="replace", timeout=2)
            if p.returncode == 0:
                for line in p.stdout.splitlines():
                    # <00> UNIQUE is normally the workstation's NetBIOS name.
                    m = re.match(r"^\s*(.+?)\s+<00>\s+-?\s*.*\bACTIVE\b", line)
                    if m and "<GROUP>" not in line:
                        record["name"] = clean_name(m.group(1))
                        return
        except (OSError, subprocess.TimeoutExpired):
            pass

pending = [r for r in list(records.values()) + unknown
           if r["name"] == "-" and r["status"] != "cached"]
if no_names == "1":
    print("Hostname lookups skipped.", flush=True)
elif pending and (getent or avahi or nmblookup):
    total = len(pending)
    print(f"Names: 0/{total}", end="" if sys.stdout.isatty() else "\n", flush=True)
    with ThreadPoolExecutor(max_workers=24) as executor:
        futures = [executor.submit(lookup_name, record) for record in pending]
        for done, future in enumerate(as_completed(futures), 1):
            future.result()
            message = f"Names: {done}/{total} ({done*100//total}%)"
            if sys.stdout.isatty():
                print("\r" + message + " " * 6, end="\n" if done == total else "", flush=True)
            else:
                print(message, flush=True)
elif pending:
    print("No hostname lookup tools found.", flush=True)
else:
    pass

# Persist only valid MAC records, atomically. A missing device stays cached.
payload = {"gateway_mac": gateway_mac or old_gateway_mac,
           "devices": {m: {k: v for k, v in d.items() if k != "status"} for m, d in records.items()}}
with tempfile.NamedTemporaryFile(mode="w", dir=cache_dir, delete=False) as f:
    json.dump(payload, f, indent=2)
    new_file = f.name
os.replace(new_file, cache_file)

rows = [(mac, d) for mac, d in records.items()] + [("-", d) for d in unknown]
rows.sort(key=lambda r: (r[1]["status"] == "cached", ipaddress.IPv4Address(r[1]["ip"]), r[0]))
with (tmp / "devices.tsv").open("w") as f:
    for mac, d in rows:
        f.write("\t".join([d["name"], d["ip"], mac, d["status"], d["vendor"]]) + "\n")
PY

declare -a names=() ips=() macs=() statuses=() vendors=()
while IFS=$'\t' read -r name ip_addr mac status vendor; do
  names+=("$name"); ips+=("$ip_addr"); macs+=("$mac"); statuses+=("$status"); vendors+=("$vendor")
done < "$tmp/devices.tsv"

show_devices() {
  printf '\n%-4s %-34s %-15s %-17s %-9s %s\n' '#' 'HOSTNAME' 'IP ADDRESS' 'MAC ADDRESS' 'STATUS' 'VENDOR'
  printf '%s\n' '---------------------------------------------------------------------------------------------------'
  local i
  for i in "${!macs[@]}"; do
    printf '%-4s %-34.34s %-15s %-17s %-9s %s\n' "$((i+1))" "${names[i]}" "${ips[i]}" "${macs[i]}" "${statuses[i]}" "${vendors[i]}"
  done
  (("${#macs[@]}")) || printf 'No devices discovered or cached.\n'
  printf '\nCached = previously seen; current state unknown.\n'
}

send_wol() {
  python3 -I - "$local_ip" "$broadcast" "$dry_run" "$@" <<'PY'
import re, socket, sys
source, broadcast, dry, *macs = sys.argv[1:]
failed = False
for mac in dict.fromkeys(macs):
    if not re.fullmatch(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}", mac, re.I):
        print(f"Invalid MAC: {mac}", file=sys.stderr)
        failed = True
        continue
    raw = bytes.fromhex(mac.replace(":", ""))
    if raw == bytes(6) or raw[0] & 1:
        print(f"Not a unicast device MAC: {mac}", file=sys.stderr)
        failed = True
        continue
    packet = b"\xff" * 6 + raw * 16
    if dry == "1":
        print(f"[DRY RUN] {mac} -> {broadcast}:9")
        continue
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            sock.bind((source, 0))
            # Send three identical packets to improve delivery reliability.
            for _ in range(3):
                sock.sendto(packet, (broadcast, 9))
        print(f"Magic packets sent: {mac} -> {broadcast}:9")
    except OSError as e:
        print(f"Failed to send to {mac}: {e}", file=sys.stderr)
        failed = True
sys.exit(failed)
PY
}

# Curses is part of standard Linux Python installations. Use a plain menu
# if stdin/stdout is redirected, TERM is unsuitable, or curses fails.
cat > "$tmp/menu.py" <<'PYMENU'
import curses, sys
from pathlib import Path
rows = [line.split("\t") for line in Path(sys.argv[1]).read_text().splitlines()]
result = Path(sys.argv[2])
def menu(win):
    curses.noecho()
    win.keypad(True)
    try: curses.curs_set(0)
    except curses.error: pass
    current, offset = 0, 0
    selected = set()
    notice = ""
    def put(y, text, attr=0):
        h, w = win.getmaxyx()
        if 0 <= y < h and w > 1:
            try: win.addnstr(y, 0, text, w-1, attr)
            except curses.error: pass
    while True:
        h, w = win.getmaxyx()
        visible = max(1, h - 5)
        if current < offset: offset = current
        if current >= offset + visible: offset = current - visible + 1
        offset = max(0, min(offset, max(0, len(rows)-visible)))
        win.erase()
        put(0, f"Wake-on-LAN  |  {len(rows)} devices  |  {len(selected)} selected", curses.A_BOLD)
        put(1, "Up/Down move | Space select | Enter send | i IP | m MAC | q quit")
        if w >= 80:
            put(2, "    HOSTNAME                   IP ADDRESS      MAC ADDRESS        STATUS    VENDOR", curses.A_DIM)
        else:
            put(2, "    HOSTNAME          IP ADDRESS      STATUS", curses.A_DIM)
        for y, i in enumerate(range(offset, min(len(rows), offset+visible)), 3):
            name, ip, mac, state, vendor = rows[i]
            mark = "*" if i in selected else " "
            if w >= 80:
                line = f" {mark}  {name[:26]:26} {ip:15} {mac:17} {state:9} {vendor}"
            else:
                line = f" {mark}  {name[:17]:17} {ip:15} {state}"
            attr = curses.A_REVERSE if i == current else (curses.A_DIM if mac == "-" else 0)
            put(y, line, attr)
        if not rows:
            put(3, "No devices found. Enter an IP or MAC manually.")
        put(h-2, notice or f"{current+1 if rows else 0}/{len(rows)}  |  Cached = previously seen")
        win.refresh()
        key = win.getch()
        notice = ""
        if key in (ord("q"), ord("Q"), 27): return "q"
        if key in (ord("i"), ord("I")): return "i"
        if key in (ord("m"), ord("M")): return "m"
        if not rows: continue
        if key in (curses.KEY_UP, ord("k")): current = max(0, current-1)
        elif key in (curses.KEY_DOWN, ord("j")): current = min(len(rows)-1, current+1)
        elif key == curses.KEY_HOME: current = 0
        elif key == curses.KEY_END: current = len(rows)-1
        elif key == curses.KEY_PPAGE: current = max(0, current-visible)
        elif key == curses.KEY_NPAGE: current = min(len(rows)-1, current+visible)
        elif key == ord(" "):
            if rows[current][2] == "-": notice = "No MAC available for this device."
            elif current in selected: selected.remove(current)
            else: selected.add(current)
        elif key in (10, 13, curses.KEY_ENTER):
            chosen = selected or {current}
            if any(rows[i][2] == "-" for i in chosen):
                notice = "No MAC available for this device."
            else:
                return " ".join(str(i+1) for i in sorted(chosen))
try:
    action = curses.wrapper(menu)
    result.write_text(action)
except (curses.error, ImportError):
    sys.exit(1)
PYMENU

use_tui=0
if (( ! plain )) && [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]]; then
  if python3 -I -c 'import curses' >/dev/null 2>&1; then use_tui=1; fi
fi

pause_menu() {
  if ((use_tui)); then
    printf 'Press Enter to return to the device list...'
    read -r _ || true
  fi
}

# Resolve an IP to a MAC on this LAN, never send a magic packet to an
# arbitrary IP. Prefer a current scan match, then a targeted ARP scan,
# then a unique cached match (which may be stale).
resolve_ip() {
  local target=$1 target_mac
  if ! python3 -I - "$target" "$subnet" "$local_ip" <<'PYIP'
import ipaddress, sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
    net = ipaddress.IPv4Network(sys.argv[2])
    if ip not in net or ip in (net.network_address, net.broadcast_address, ipaddress.IPv4Address(sys.argv[3])):
        raise ValueError
except ValueError:
    sys.exit("Enter a device IPv4 address on the selected LAN.")
PYIP
  then return 1; fi
  local i
  local -A online=() cached=()
  for i in "${!ips[@]}"; do
    [[ ${ips[i]} == "$target" && ${macs[i]} != '-' ]] || continue
    if [[ ${statuses[i]} == online ]]; then
      online["${macs[i]}"]=1
    else
      cached["${macs[i]}"]=1
    fi
  done
  if (( ${#online[@]} == 1 )); then
    for target_mac in "${!online[@]}"; do printf '%s\n' "$target_mac"; done
    return 0
  elif (( ${#online[@]} > 1 )); then
    printf 'Multiple active MACs share this IP. Select a MAC explicitly.\n' >&2
    return 1
  fi
  # Probe only the requested local IP; a sleeping device might not reply.
  printf 'Looking up %s...\n' "$target" >&2
  : > "$tmp/target.xml"
  if "${scan[@]}" --host-timeout 4s -oX "$tmp/target.xml" "$target" > /dev/null 2>&1; then
    target_mac=$(python3 -I - "$tmp/target.xml" "$target" <<'PYMAC'
import re,sys,xml.etree.ElementTree as ET
try:
    for host in ET.parse(sys.argv[1]).getroot().findall("host"):
        status = host.find("status")
        addresses = {a.get("addrtype"): a.get("addr","") for a in host.findall("address")}
        mac=addresses.get("mac","").lower()
        if status is not None and status.get("state") == "up" and addresses.get("ipv4") == sys.argv[2] and re.fullmatch(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}",mac):
            print(mac)
            break
except (OSError, ET.ParseError): pass
PYMAC
)
    if [[ -n $target_mac ]]; then printf '%s\n' "$target_mac"; return 0; fi
  fi
  if (( ${#cached[@]} == 1 )); then
    printf 'Using a cached MAC; IP ownership may have changed.\n' >&2
    for target_mac in "${!cached[@]}"; do printf '%s\n' "$target_mac"; done
    return 0
  fi
  if (( ${#cached[@]} > 1 )); then
    printf 'Several cached MACs share this IP. Select a specific MAC.\n' >&2
  else
    printf 'No MAC found. For an asleep device, enter its MAC manually.\n' >&2
  fi
  return 1
}

if (( ! use_tui )); then
  show_devices
elif [[ -e $tmp/warnings ]]; then
  printf 'Press Enter to open the device list...'
  read -r _ || true
fi
while true; do
  if ((use_tui)); then
    if python3 -I "$tmp/menu.py" "$tmp/devices.tsv" "$tmp/action"; then
      selection=$(cat "$tmp/action")
    else
      use_tui=0
      show_devices
      continue
    fi
  else
    printf '\nNumbers or IP address | [i] IP | [m] MAC | [l] List | [q] Quit\nSelection: '
    read -r selection || break
  fi
  targets=()
  case "$selection" in
    q|Q) break ;;
    l|L) show_devices; continue ;;
    i|I|*.*)
      if [[ $selection == i || $selection == I ]]; then
        printf 'Target IPv4 address: '
        read -r target_ip || break
      else
        target_ip=$selection
      fi
      if target_mac=$(resolve_ip "$target_ip"); then
        targets=("$target_mac")
        printf 'Selected: %s (%s)\n' "$target_ip" "$target_mac"
      else
        pause_menu
        continue
      fi
      ;;
    m|M)
      printf 'Target MAC: '
      read -r manual || break
      if [[ ! $manual =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]; then
        printf 'Invalid MAC address.\n' >&2; pause_menu; continue
      fi
      targets=("${manual,,}")
      ;;
    *)
      selection=${selection//,/ }
      read -r -a choices <<< "$selection"
      valid=1
      for choice in "${choices[@]}"; do
        if [[ ! $choice =~ ^[1-9][0-9]{0,5}$ ]] || ((choice > ${#macs[@]})); then
          printf 'Invalid selection: %s\n' "$choice" >&2; valid=0; continue
        fi
        idx=$((choice-1))
        if [[ ${macs[idx]} == '-' ]]; then
          printf 'Device %s has no known MAC.\n' "$choice" >&2
          valid=0; continue
        fi
        targets+=("${macs[idx]}")
        printf 'Selected: %s (%s, %s)\n' "${names[idx]}" "${ips[idx]}" "${macs[idx]}"
      done
      if (( ! valid || ! ${#targets[@]} )); then pause_menu; continue; fi
      ;;
  esac
  printf 'Send Wake-on-LAN? [y/N] '
  read -r confirm || break
  [[ $confirm =~ ^[yY]([eE][sS])?$ ]] || continue
  if send_wol "${targets[@]}"; then
    ((dry_run)) || printf 'Wake-up not verified.\n'
  fi
  pause_menu
done
