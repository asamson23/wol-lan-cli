# Wake-on-LAN CLI

An interactive, distribution-agnostic Linux utility for discovering devices on a local IPv4 network and sending Wake-on-LAN (WoL) magic packets.

Select a network interface, scan for devices, and choose which computers to wake from a keyboard-driven terminal interface. Previously discovered devices are cached so they can be selected even when they are asleep.

## Features

- Interactive network interface selection, with the default-route interface highlighted.
- ARP-based discovery of local devices using Nmap.
- Compact scan progress and time-limited, parallel hostname resolution.
- Hostname, IP address, MAC address, device status and vendor information when available.
- Scrollable terminal menu with arrow-key navigation and multiple-device selection.
- Manual IPv4 or MAC address entry.
- Persistent device cache, including previously seen devices that no longer respond.
- Silent dependency checks and consent-based installation across common Linux distributions.
- Dry-run mode and a numbered-menu fallback.

## Getting started

Clone the repository and run the script:

```bash
git clone https://github.com/asamson23/wol-lan-cli.git
cd wol-lan-cli
bash wol-lan.sh
```

Alternatively, download [wol-lan.sh](https://github.com/asamson23/wol-lan-cli/blob/main/wol-lan.sh) and run it with Bash.

Run as your normal user. Administrator authorization is mandatory: the script automatically requests `sudo` or `doas` authentication at startup and exits if authorization is denied or unavailable. ARP discovery and system package installation run with elevated privileges; the interactive interface, hostname lookups and device cache remain under your normal user account. Running as root also works.

### Launch from a file manager

The repository script is executable. In Dolphin (KDE Plasma) or another file manager, right-click `wol-lan.sh` and choose **Run Executable** (the exact wording depends on the file manager). If your downloaded copy is not executable, use its file properties to allow execution or run `chmod +x wol-lan.sh` once.

When launched from a graphical desktop without a terminal, the script attempts to open an available terminal emulator (including Konsole, GNOME Terminal and others), then requests administrator authorization if needed. It waits for Enter before closing the new window, even if the script reports an error. Running it from an existing terminal, or with piped input, retains normal behaviour.

You can also explicitly request a new terminal with `./wol-lan.sh --terminal`.

## Dependencies

- Bash 4.4 or newer
- iproute2 (with JSON output support)
- Nmap
- Python 3.7 or newer

The arrow-key interface uses Python's standard-library `curses` module. If unavailable, the script falls back to a numbered menu.

Missing required dependencies trigger an installation prompt. If everything is installed, the check is silent. No packages are installed without confirmation.

Optional hostname discovery tools can be installed using:

```bash
bash wol-lan.sh --install-optional
```

This offers to install missing Avahi (mDNS) and Samba/NetBIOS lookup utilities.

### Linux distribution support

The script detects the native package manager and adjusts dependency package names accordingly:

| Distribution / family | Package manager |
| --- | --- |
| Debian, Ubuntu, Linux Mint and derivatives | `apt` (`apt-get` fallback) |
| Fedora, RHEL and derivatives | `dnf`, `dnf5`, `yum` |
| Arch Linux and derivatives | `pacman` |
| openSUSE | `zypper` |
| Alpine Linux | `apk` |
| Void Linux | `xbps-install` |
| Gentoo | `emerge` |
| Solus | `eopkg` |
| Slackware | `slackpkg` |
| Fedora Atomic editions | `rpm-ostree` |
| NixOS | `nix-shell` |
| Guix System | `guix` |

NixOS uses a temporary environment. Fedora Atomic editions may require a reboot after layering missing packages. On other systems, install the required tools manually if automatic installation is unavailable.

Package-manager handling has been simulated for Debian, Fedora and Arch; compatibility with every listed distribution and package version has not been independently verified.

## Usage

```text
Usage: wol-lan.sh [-i INTERFACE] [--dry-run] [--no-names] [--plain] [--install-optional] [--terminal]
```

| Option | Description |
| --- | --- |
| `-i`, `--interface IFACE` | Select a network interface directly, bypassing the startup menu. |
| `--dry-run` | Preview the magic packets without sending them. Network discovery still runs. |
| `--no-names` | Skip new hostname lookups and retain cached names. |
| `--plain` | Use the numbered menu instead of the arrow-key interface. |
| `--install-optional` | Offer to install missing optional hostname lookup tools. |
| `--terminal` | Open a new graphical terminal and wait before closing. |
| `-h`, `--help` | Show command-line help. |

For example:

```bash
bash wol-lan.sh --dry-run
bash wol-lan.sh -i enp3s0
bash wol-lan.sh --no-names
```

### Keyboard controls

| Key | Action |
| --- | --- |
| Up / Down | Move through the device list |
| Space | Select or deselect a device |
| Enter | Proceed with the highlighted device or selected devices |
| Page Up / Page Down | Scroll through the list |
| Home / End | Jump to the beginning or end of the list |
| I | Enter an IPv4 address manually |
| M | Enter a MAC address manually |
| Q / Esc | Quit |

The script asks for confirmation before transmitting magic packets.

### Offline devices and the cache

The device cache is stored in `~/.cache/wol-lan/` (or under `$XDG_CACHE_HOME` if configured). Run a scan while your target devices are awake to populate it.

- **online:** The device responded to the current scan.
- **cached:** The device was previously discovered; its current state is unknown.
- **no MAC:** The device was detected but its MAC address is unavailable.

The cache is separated by network interface, subnet, gateway address and gateway MAC address, so networks that use the same addressing keep separate caches. If there is no gateway or its MAC is unknown, the cache is shared by interface, subnet and gateway address.

If one MAC address answers for several IP addresses (for example with proxy ARP or some repeaters), only one entry is listed and the script prints a warning.

If you enter an IPv4 address manually, the script checks current scan results, attempts a targeted discovery scan if needed, and can fall back to a unique cached MAC address. Cached IP-to-MAC associations may be stale if DHCP assignments change.

## Wake-on-LAN requirements and limitations

- The target machine must support Wake-on-LAN and have it enabled in its firmware and operating system where applicable.
- WoL is most commonly supported over Ethernet. Waking a target connected via Wi-Fi requires compatible Wake-on-Wireless-LAN support.
- This tool is designed for directly connected local IPv4 broadcast networks. It does not provide remote/WAN wake-up or IPv6 discovery.
- A sleeping device that has never been discovered may not respond to ARP. In that case, enter its MAC address manually.
- Hostnames and vendor names are best-effort; not all devices advertise their names or expose a recognizable hardware vendor.
- A successful send only confirms transmission of the magic packet, not that the target has powered on.

## Troubleshooting

- **No devices found:** Check that the selected interface is connected to the correct network. Client isolation and VLANs may prevent discovery. Administrator authorization is required before scanning.
- **Hostname lookups are slow:** Use `--no-names` for faster IP/MAC discovery, or install optional lookup tools.
- **A device will not wake:** Check the target's WoL support and power-state settings, confirm the MAC address, and ensure the network permits broadcast traffic.
- **Arrow keys do not work:** Use `--plain` for the numbered menu.

## Testing

Changes are checked with Bash syntax validation, ShellCheck and runs against simulated `ip` and `nmap` output. These tests are not included in the repository. Actual wake-up depends on the target hardware and network configuration.

## License

[MIT](LICENSE)
