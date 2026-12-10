# Host-only development services for a NixOS-WSL workstation: Docker
# (rootless by default), Tailscale's daemon, AppImage support.
#
# Not in base.nix: the agent VMs import that, and none of this belongs there.
{ config, lib, pkgs, ... }:

{
  ###########################################################################
  # Docker: native, rootless by default, rootful behind sudo
  ###########################################################################

  # Rootless is what `docker` talks to (setSocketVariable points DOCKER_HOST
  # at $XDG_RUNTIME_DIR/docker.sock). It runs as a user service, and its
  # containers' root maps to nixos's subuid range, so a breakout gets
  # nixos's rights, not root's. That matters because the agents run as
  # nixos too: the docker group would hand every one of them passwordless
  # root. The daemon and its bridges live in rootlesskit's own network
  # namespace; published ports are still bound in the shared WSL one.
  virtualisation.docker.rootless = {
    enable = true;
    setSocketVariable = true;
    daemon.settings = {
      # Inside rootlesskit's namespace, so they cannot clash with eth0, but a
      # container network on 172.16.0.0/12 would still shadow WSL's subnet
      # (and the Windows host) for traffic leaving the containers.
      bip = "10.220.0.1/24";
      default-address-pools = [
        { base = "10.221.0.0/16"; size = 24; }
      ];
      # DNS: modules/vpn-split.nix, when imported.
    };
  };

  # Rootless runc needs user@.service in the default user-<uid>.slice (see
  # the user manager note in modules/plasma-rdp.nix): systemd reads the owner
  # UID from that name, and without it runc mistakes itself for real root.
  #
  # The rootless daemon can only hand containers the cgroup controllers the
  # user manager got. systemd's stock user@.service delegates pids, memory
  # and cpu; k3d (k3s) also wants cpuset and io.
  systemd.services."user@".serviceConfig.Delegate = "cpu cpuset io memory pids";

  # Rootful daemon for whatever rootless cannot do (`sudo docker ...`; sudo
  # drops DOCKER_HOST, so it reaches /run/docker.sock).
  virtualisation.docker = {
    enable = true;
    # The socket is always active, so the first `sudo docker` call starts
    # the daemon; no reason to pay for it on every WSL boot.
    enableOnBoot = false;
    daemon.settings = {
      # Docker's default pools are 172.17.0.0/16 onwards, which is the range
      # WSL picks eth0's NAT subnet from (172.16.0.0/12, a different /20 per
      # boot). Stay out of it, and out of br-agents' 10.42.0.0/24.
      bip = "10.210.0.1/24";
      default-address-pools = [
        { base = "10.211.0.0/16"; size = 24; }
      ];
      # Docker sets the FORWARD policy to DROP when it is the one enabling IP
      # forwarding. That would also drop the agent VMs' NAT traffic through
      # br-agents (modules/microvm-host.nix), which shares this netns.
      ip-forward-no-drop = true;
      # DNS: modules/vpn-split.nix, when imported.
    };
  };

  # `nixos` stays out of the docker group: rootless covers daily use.

  ###########################################################################
  # Tailscale: this distro is the tailnet node
  ###########################################################################

  # Only the daemon; logging in is manual (`tailscale up`). Starts at boot,
  # the module's default.
  services.tailscale.enable = true;
  # Loose reverse-path filtering. Strict mode drops replies that come back
  # over a subnet route.
  services.tailscale.useRoutingFeatures = "client";

  ###########################################################################
  # AppImages (Orca IDE)
  ###########################################################################

  # appimage-run only, no binfmt registration: binfmt_misc entries are shared
  # by every WSL distro (see wsl-keep-binfmt in wsl-host.nix), so a
  # handler pointing into /nix/store would also catch AppImage execs in
  # other distros. Launch with `appimage-run <file>`.
  programs.appimage.enable = true;
}
