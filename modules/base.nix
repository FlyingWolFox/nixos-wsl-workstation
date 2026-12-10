# System configuration shared by the WSL host and every agent MicroVM.
#
# Host-specific things (WSL options, the sshd port, nix-ld) live in
# wsl-host.nix and the host's own config. VM-specific things live in
# lib/mkAgentVm.nix.
#
# Note: this module configures the `nixos` user but does not declare it. On
# the host NixOS-WSL creates it; in VMs mkAgentVm does.
{ lib, pkgs, ... }:

{
  # Enable the Flakes feature and the accompanying new nix command-line tool
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # Binary caches declared at system level, so no user needs trusted-user
  # status (which is root-equivalent) just to fetch from nix-community.
  # cache.nixos.org and its key are already in the NixOS defaults and these
  # lists concatenate, so only the extra cache is listed here.
  nix.settings.substituters = [
    "https://nix-community.cachix.org"
    # numtide/llm-agents.nix (claude-code, codex)
    "https://cache.numtide.com"
  ];
  nix.settings.trusted-public-keys = [
    "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
  ];

  # nix.gc and nix.optimise are deliberately NOT here: they are host disk
  # maintenance, and only make sense where the store is real and long-lived.
  # microvm.nix in fact asserts that nix.optimise.automatic is incompatible
  # with microvm.writableStoreOverlay, since optimisation hardlinks store paths
  # and an overlayfs upper layer cannot. They live in wsl-host.nix.

  environment.systemPackages = with pkgs; [
    # Flakes clones its dependencies through the git command,
    # so git must be installed first
    git
    wget
  ];

  programs.fish.enable = true;
  users.users.nixos.shell = pkgs.fish;

  # Authorized keys come from the host config: for the agent VMs through
  # lib.mkAgentVm's commonModules.

  services.openssh = {
    enable = true;
    # Derives the firewall hole from services.openssh.ports, so it adapts to
    # whatever port the importing host sets (a custom one on the WSL host, 22 in VMs).
    openFirewall = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      AllowUsers = [ "nixos" ];
      MaxAuthTries = 3;
      PerSourcePenalties = "crash:3600s authfail:3600s max:86400s";
    };
  };

  # mkDefault so a host installed at a different release can override it.
  system.stateVersion = lib.mkDefault "26.05";
}
