# Factory for agent-sandbox MicroVMs.
#
# One `id` per VM drives the MAC address, the host SSH port, and (in step 2)
# the bridge IP -- so adding a project can't collide with an existing one.
# Stapelberg calls manual IP tracking out as a live annoyance; this avoids it.
#
# STEP 1 (current): qemu + user-mode networking + 9p shares.
#   This combination runs completely unprivileged, so `nix run .#agent-<name>`
#   works without root. Two upstream constraints force it:
#     - cloud-hypervisor cannot do user-mode networking at all; it throws
#       "Unsupported interface type" for anything but tap/macvtap
#       (lib/runners/cloud-hypervisor.nix).
#     - virtiofs needs a separate virtiofsd service, whereas 9p is built into
#       the hypervisor (doc/src/shares.md).
#   TAP additionally needs CAP_NET_ADMIN, because microvm.nix runs
#   `ip tuntap add` in its generated tap-up script.
#
# STEP 2 (not yet): cloud-hypervisor + virtiofs + TAP on a bridge, launched via
# microvm.vms under systemd, with nftables egress logging and a host-side
# systemd-socket-proxyd per VM for reachability from Windows.
{ inputs, nixpkgs, system }:

{ name
, id
  # Host directory shared read-write into the guest at the same path, so the
  # agent edits real files. Set to null for a VM with no project.
, workspace ? null
  # Host directory holding agent credentials, mounted separately from the
  # workspace so they are not reachable from the tree the agent edits.
  # Mounted read-only as a *source* and copied into a small persistent volume
  # on first boot -- see the credentials seeding service below for why.
, credentialsDir ? null
, vcpu ? 4
, mem ? 4096
  # Overridable because 2200+ is a range people use for ad-hoc relays -- a
  # stale `socat TCP-LISTEN:2201` was enough to stop this VM from starting,
  # since qemu cannot bind an already-taken forward port.
, hostSshPort ? (2200 + id)
  # Per-VM host state that must outlive the VM (SSH host keys, store overlay).
  # Under $HOME because step 1 runs the VM as an unprivileged user; step 2
  # moves this to /var/lib once systemd owns the lifecycle.
, stateDir ? "/home/nixos/.local/share/agent-vms/${name}"
, extraModules ? [ ]
}:

let
  outerLib = nixpkgs.lib;
  hexId = outerLib.toLower (outerLib.fixedWidthString 2 "0" (outerLib.toHexString id));
in
nixpkgs.lib.nixosSystem {
  inherit system;
  specialArgs = { inherit inputs; };
  modules = [
    inputs.microvm.nixosModules.microvm
    inputs.home-manager.nixosModules.home-manager
    ../modules/base.nix

    ({ config, lib, pkgs, ... }: {
      networking.hostName = "agent-${name}";

      microvm = {
        hypervisor = "qemu";
        inherit vcpu mem;

        interfaces = [{
          type = "user";
          id = "eth0";
          mac = "02:00:00:00:00:${hexId}";
        }];

        # Only valid with user-mode networking -- qemu.nix asserts
        # "forwardPortsOptions only running with user network". Step 2 replaces
        # this with a host-side socket proxy onto the bridge.
        forwardPorts = [{
          from = "host";
          host.port = hostSshPort;
          guest.port = 22;
        }];

        shares = [
          # The load-bearing share: the guest reads the host's store, so
          # importing all of home/common.nix costs no extra disk or build
          # time. Naming /nix/store as a source also flips microvm.storeOnDisk
          # to false automatically, so no store image is built.
          {
            source = "/nix/store";
            mountPoint = "/nix/.ro-store";
            tag = "ro-store";
            proto = "9p";
          }
          # SSH host keys must outlive the VM. Without this the ephemeral root
          # regenerates them every boot and VS Code Remote-SSH refuses to
          # connect with REMOTE HOST IDENTIFICATION HAS CHANGED.
          {
            source = "${stateDir}/ssh-host-keys";
            mountPoint = "/etc/ssh/host-keys";
            tag = "ssh-keys";
            proto = "9p";
          }
        ]
        ++ lib.optional (workspace != null) {
          source = workspace;
          mountPoint = workspace;
          tag = "workspace";
          proto = "9p";
        }
        ++ lib.optional (credentialsDir != null) {
          source = credentialsDir;
          mountPoint = "/run/agent-credentials-src";
          tag = "credentials";
          proto = "9p";
          readOnly = true;
        };

        # Root is a tmpfs, so the VM is ephemeral by construction: only the
        # shares above and the volume below survive a shutdown. Add a /var or
        # /home volume here if a project needs real persistence.
        writableStoreOverlay = "/nix/.rw-store";
        volumes = [
          {
            image = "${stateDir}/store-overlay.img";
            mountPoint = "/nix/.rw-store";
            size = 4096;
          }
        ]
        # A real block device, not a share, so the agent's config dir has
        # normal uid/gid semantics and survives reboots. See below.
        ++ lib.optional (credentialsDir != null) {
          image = "${stateDir}/agent-config.img";
          mountPoint = "/var/lib/agent-config";
          size = 512;
        };
      };

      # Pin the host key into the persistent share (see above).
      services.openssh.hostKeys = [{
        path = "/etc/ssh/host-keys/ssh_host_ed25519_key";
        type = "ed25519";
      }];

      # base.nix supplies the authorized keys; the user itself has to be
      # declared here since there is no NixOS-WSL module in a guest.
      users.users.nixos = {
        isNormalUser = true;
        extraGroups = [ "wheel" ];
      };
      # The VM boundary is the security control, not the sudo prompt -- this is
      # what lets the agent run unattended inside the sandbox.
      security.sudo.wheelNeedsPassword = false;

      home-manager = {
        useGlobalPkgs = true;
        useUserPackages = true;
        extraSpecialArgs = { inherit inputs; };
        users.nixos = ../home/common.nix;
      };

      # Credentials are staged, not used in place. A 9p share squashes
      # ownership to 0:0 in the guest while keeping the host's mode bits, so a
      # 0700 host directory is root-only inside the VM and a 0600 file is
      # unreadable to the agent -- making it usable in place would mean marking
      # every secret world-readable. Instead the share is mounted read-only as
      # a source and copied once into the volume above, which is a real block
      # device with normal ownership. Writes (OAuth refresh) then work and
      # persist. To re-seed from the host, delete agent-config.img.
      systemd.services.agent-credentials-init = lib.mkIf (credentialsDir != null) {
        description = "Seed agent credentials from the host share";
        wantedBy = [ "multi-user.target" ];
        before = [ "systemd-user-sessions.service" ];
        unitConfig.RequiresMountsFor = [ "/var/lib/agent-config" "/run/agent-credentials-src" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          # Sentinel rather than an emptiness test: a fresh ext4 volume always
          # contains lost+found.
          if [ ! -e /var/lib/agent-config/.seeded ]; then
            cp -aT /run/agent-credentials-src /var/lib/agent-config
            touch /var/lib/agent-config/.seeded
          fi
          chown -R nixos:users /var/lib/agent-config
          chmod 700 /var/lib/agent-config
        '';
      };

      # Stapelberg's approach: point the agent at a credentials directory
      # rather than baking secrets into the image.
      environment.sessionVariables = lib.mkIf (credentialsDir != null) {
        CLAUDE_CONFIG_DIR = "/var/lib/agent-config";
      };

      # Without this systemd tries to unmount /nix/store during shutdown and
      # hangs. Workaround from Stapelberg's write-up.
      systemd.mounts = [{
        what = "store";
        where = "/nix/store";
        overrideStrategy = "asDropin";
        unitConfig.DefaultDependencies = false;
      }];
      systemd.settings.Manager.DefaultTimeoutStopSec = "5s";
    })
  ] ++ extraModules;
}
