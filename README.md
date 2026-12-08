# Nix Config

NixOS configuration for a WSL2 host plus sandbox MicroVMs for running coding
agents.

## Layout

| Path | Purpose |
| --- | --- |
| `flake.nix` | Entry point: the `nixos` host and the `agent-*` VMs |
| `configuration.nix` | WSL host only (WSL options, syncthing, sshd port, gc) |
| `modules/base.nix` | System config shared by the host **and** every VM |
| `modules/plasma-rdp.nix` | Host-only: KDE Plasma 6 over RDP |
| `home.nix` | Home-manager for the host (imports the shared part) |
| `home/common.nix` | Home-manager shared by the host **and** every VM |
| `lib/mkAgentVm.nix` | Factory for agent sandbox VMs |

`/etc/nixos` is a symlink to this repo.

## Rebuilding the host

```sh
sudo nixos-rebuild switch --flake ~/nixos-config#nixos
```

## Plasma desktop over RDP

WSLg cannot host Plasma: its Weston lacks protocols KWin's nested backend
requires, and it cannot scale a nested window. `modules/plasma-rdp.nix` runs
KWin on a virtual output and streams it with krdpserver instead.

```sh
plasma-rdp                      # in any WSL shell; blocks while the session runs
mstsc /v:localhost:3390         # on Windows; user nixos
cat ~/.local/state/krdp/password
```

Rendering is software only, llvmpipe on a `vgem` virtual DRM device (see the
module header for why the d3d12 driver stays off). WSL-specific fixes in the
same module:

- `vgem` is loaded by a oneshot service (`boot.kernelModules` is inert under
  NixOS-WSL) and the DRM nodes are opened to everyone, because `/dev` is
  shared between WSL distros and Ubuntu's udev also chowns them. Ubuntu now
  sees `/dev/dri/card0` too.
- `/tmp/.X11-unix` is a writable sticky tmpfs stacked over WSL's read-only
  bind mount (made private first, or the mount propagates over WSLg's own
  socket directory); without it Xwayland cannot start.

- `user@.service` is back in the default `user-<uid>.slice` (2026-12-08). It
  sat in `nixos-user-<uid>.slice` while Ubuntu's systemd owned
  `/user.slice/user-1000.slice/user@1000.service` (all WSL2 distros share one
  cgroup tree; ours failed with `Failed to spawn executor: Device or resource
  busy`). Ubuntu runs without systemd now, and the renamed slice hid the
  owner UID that rootless Docker's runc needs. See `modules/plasma-rdp.nix`.
- WSLg's Wayland socket is linked into `$XDG_RUNTIME_DIR` so ordinary Wayland
  apps launched from a shell find it.

## Agent VMs

VMs are declared once in `vms/registry.nix`, which both `flake.nix` and
`modules/microvm-host.nix` read. A unique `id` derives the guest IP
(`10.42.0.<id>`), the MAC, the TAP name (`vm-<name>`) and the host SSH port
(`2200 + id`):

```nix
myproject = {
  id = 3;
  vcpu = 8;
  mem = 8192;
  workspaceVolumeSize = 8192;                   # clone the repo inside the VM
  credentialsDir = "/home/nixos/.agent-credentials/myproject";
};
```

Rebuild the host, then start it (systemd, not `nix run` — TAP and virtiofsd
need root):

```sh
sudo nixos-rebuild switch --flake ~/nixos-config#nixos
sudo systemctl start microvm@agent-myproject
ssh -p 2203 nixos@127.0.0.1        # also localhost:2203 from Windows
```

Per-VM host state (SSH host keys, volumes) lives in `/var/lib/agent-vms/<name>/`.

### Watching what a sandbox does

```sh
journalctl -kf | grep agent-egress      # new outbound connections
journalctl -u dnsmasq -f                # DNS queries, i.e. domains
```

### Properties

- **Ephemeral**: root is a tmpfs, so only the declared shares and the store
  overlay volume survive a shutdown.
- **Cheap**: the guest mounts the host's `/nix/store`, so a VM shares store
  paths with the host rather than duplicating them.
- **Stable host keys**: persisted to the state directory, so VS Code
  Remote-SSH does not trip `REMOTE HOST IDENTIFICATION HAS CHANGED`.

### External dependency: Ubuntu's firewalld

**All WSL2 distros share one network namespace.** The Ubuntu distro on this
machine runs `firewalld`, whose `filter_INPUT` and `filter_FORWARD` chains sit
at nftables priority `filter + 10` — i.e. *after* NixOS's `nixos-fw` at
priority `filter`. A later `reject` beats an earlier `accept`, so **Ubuntu's
firewalld overrides this machine's `networking.firewall` for anything not
arriving on `lo`**, and it recreates its table on every WSL start.

Symptom when this bites: guests can ping `10.42.0.1` (firewalld's public zone
permits ICMP) but every TCP/UDP connection to the host or the internet fails
with `EHOSTUNREACH` / `host unreachable`, and `dnsmasq` logs no queries.

The sandbox subnet must be exempted, from **Ubuntu**:

```sh
sudo firewall-cmd --permanent --zone=trusted --change-interface=br-agents
sudo firewall-cmd --permanent --zone=trusted --add-source=10.42.0.0/24
sudo firewall-cmd --reload
```

Note this does *not* restore the host's own `allowedTCPPorts` (7598, 8386,
22000) from the LAN — those stay blocked by firewalld's default `public` zone.
Disabling firewalld in Ubuntu would make `nixos-fw` authoritative instead.

### Status

Step 1 (done): qemu + user-mode networking + 9p shares, running unprivileged.

Step 2 (done, verified booting): cloud-hypervisor + virtiofs + TAP on
`br-agents` (10.42.0.0/24) under `microvm.vms`, NAT out via `eth0`, nftables
connection logging, dnsmasq query logging, and a `systemd-socket-proxyd` per VM
for reachability from Windows. Requires the firewalld exemption above.

Not yet: default-deny egress. The nftables chain is observe-only
(`policy accept`). An explicit HTTP proxy is the natural next step, since
allowlisting by IP is unmaintainable and transparent SNI interception is
reportedly brittle.
