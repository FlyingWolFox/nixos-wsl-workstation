# Nix Config

NixOS configuration for a WSL2 host plus sandbox MicroVMs for running coding
agents.

## Layout

| Path | Purpose |
| --- | --- |
| `flake.nix` | Entry point: the `nixos` host and the `agent-*` VMs |
| `configuration.nix` | WSL host only (WSL options, syncthing, sshd port, gc) |
| `modules/base.nix` | System config shared by the host **and** every VM |
| `home.nix` | Home-manager for the host (imports the shared part) |
| `home/common.nix` | Home-manager shared by the host **and** every VM |
| `lib/mkAgentVm.nix` | Factory for agent sandbox VMs |

`/etc/nixos` is a symlink to this repo.

## Rebuilding the host

```sh
sudo nixos-rebuild switch --flake ~/nixos-config#nixos
```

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

### Status

Step 1 (done): qemu + user-mode networking + 9p shares, running unprivileged.

Step 2 (done, pending first boot): cloud-hypervisor + virtiofs + TAP on
`br-agents` (10.42.0.0/24) under `microvm.vms`, NAT out via `eth0`, nftables
connection logging, dnsmasq query logging, and a `systemd-socket-proxyd` per VM
for reachability from Windows.

Not yet: default-deny egress. The nftables chain is observe-only
(`policy accept`). An explicit HTTP proxy is the natural next step, since
allowlisting by IP is unmaintainable and transparent SNI interception is
reportedly brittle.
