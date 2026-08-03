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

Each VM takes a unique `id`, which derives its MAC address and its forwarded
host SSH port (`2200 + id`). Add one in `flake.nix`:

```nix
agent-myproject = mkAgentVm {
  name = "myproject";
  id = 2;
  workspace = "/home/nixos/src/myproject";      # optional, shared read-write
  credentialsDir = "/home/nixos/.agent-creds";  # optional
};
```

Create its state directory, then boot it:

```sh
mkdir -p ~/.local/share/agent-vms/myproject/ssh-host-keys
nix run .#agent-myproject      # foreground; Ctrl-A X quits qemu
ssh -p 2202 nixos@127.0.0.1
```

Per-VM host state (SSH host keys, store overlay image) lives in
`~/.local/share/agent-vms/<name>/`.

### Properties

- **Ephemeral**: root is a tmpfs, so only the declared shares and the store
  overlay volume survive a shutdown.
- **Cheap**: the guest mounts the host's `/nix/store`, so a VM shares store
  paths with the host rather than duplicating them.
- **Stable host keys**: persisted to the state directory, so VS Code
  Remote-SSH does not trip `REMOTE HOST IDENTIFICATION HAS CHANGED`.

### Status

Step 1 (done): qemu + user-mode networking + 9p shares, running unprivileged.

Step 2 (not yet): cloud-hypervisor + virtiofs + TAP on a bridge under
`microvm.vms`, with nftables egress logging, DNS query logging, and a host-side
`systemd-socket-proxyd` per VM for reachability from Windows.
