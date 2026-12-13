{
  description = "NixOS-WSL workstation modules: Plasma over RDP on the Windows GPU, agent MicroVMs, AWS Client VPN with SAML, a name-based VPN split";

  # No nixConfig block here: substituters and their public keys are declared
  # in modules/base.nix (nix.settings.substituters / trusted-public-keys).
  # Setting them here only takes effect for a trusted-user, which is
  # effectively root.

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    # Fast-moving dev tools only (home/dev-tools.nix); the system, KWin and
    # Mesa stay on the stable branch above.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixos-wsl.url = "github:nix-community/nixos-wsl";
    nixos-wsl.inputs.nixpkgs.follows = "nixpkgs";
    home-manager.url = "github:nix-community/home-manager/release-26.05";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
    # Agent CLIs (claude-code, codex, ...), updated daily. nixpkgs is not
    # followed on purpose: cache.numtide.com (modules/base.nix) only has
    # builds against its own pin, and Codex is a long Rust compile.
    llm-agents.url = "github:numtide/llm-agents.nix";
    # agent sandbox MicroVMs
    microvm.url = "github:astro/microvm.nix";
    microvm.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, ... }@inputs:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;
      pkgs = nixpkgs.legacyPackages.${system};
      pkgsUnstable = inputs.nixpkgs-unstable.legacyPackages.${system};

      # Modules use this flake's inputs (and pkgsUnstable), not whatever the
      # importing configuration passes as specialArgs: each module function
      # gets them added to its arguments.
      withInputs = path:
        let
          f = import path;
          wrapped = lib.setFunctionArgs
            (args: f (args // { inherit inputs pkgsUnstable; }))
            (removeAttrs (lib.functionArgs f) [ "inputs" "pkgsUnstable" ]);
        in
        { _file = path; key = toString path; imports = [ wrapped ]; };
    in
    {
      # Import what you need; importing a module turns it on. Most are for
      # NixOS-WSL (wsl.enable) and the default user `nixos`.
      nixosModules = lib.mapAttrs (_: withInputs) {
        # nix settings, caches, sshd hardening, fish; shared with agent VMs.
        base = ./modules/base.nix;
        # Windows GPU libraries and interop, the shared binfmt_misc guard,
        # sudo that always asks (with a popup), nix-ld, store maintenance.
        wsl-host = ./modules/wsl-host.nix;
        # KDE Plasma 6 over RDP, composited on the Windows GPU (Mesa d3d12),
        # shown by msrdc as a RemoteApp window from shared memory.
        plasma-rdp = ./modules/plasma-rdp.nix;
        # Secret store and Windows-toast notifications for WSLg apps.
        wslg-desktop = ./modules/wslg-desktop.nix;
        # Docker (rootless by default), Tailscale's daemon, AppImages.
        dev-host = ./modules/dev-host.nix;
        # Host side of the agent sandbox MicroVMs (options: agentVms.*).
        microvm-host = ./modules/microvm-host.nix;
        # AWS Client VPN with SAML sign-in through Windows' Firefox
        # (options: services.awsVpnSaml.*).
        aws-vpn = ./modules/aws-vpn.nix;
        # One address block split between Tailscale and another VPN, by
        # name (options: networking.vpnSplit.*).
        vpn-split = ./modules/vpn-split.nix;
        # Mullvad VPN (daemon and GUI) patched to coexist with Tailscale,
        # vpn-split and the AWS tunnels (options: services.mullvadCoexist.*).
        mullvad = ./modules/mullvad.nix;
      };

      homeModules = lib.mapAttrs (_: withInputs) {
        # The home-manager environment shared with the agent VMs.
        common = ./home/common.nix;
        # Host CLI tools and toolchains.
        dev-tools = ./home/dev-tools.nix;
        # PATH, environment, prompt and fish integration with Windows.
        shell = ./home/shell.nix;
        # Python tools, npm/bun globals and agent CLIs, declared.
        user-tools = ./home/user-tools.nix;
        # Desktop apps for WSLg and the Plasma session (VS Code, Letos, ...).
        gui-apps = ./home/gui-apps.nix;
      };

      lib = {
        # Agent sandbox VM factory. commonModules: the host's own modules for
        # every VM (authorized keys, say). Returns a function from one VM's
        # registry entry (name, id, ...) to its nixosSystem; see
        # lib/mkAgentVm.nix.
        mkAgentVm = { commonModules ? [ ] }:
          import ./lib/mkAgentVm.nix { inherit inputs nixpkgs system commonModules; };
      };

      packages.${system} = {
        # GPU Mesa for gpu-run (pkgs/mesa-d3d12.nix); the experiments variant
        # carries the test switches and is only built on demand.
        mesa-d3d12 = pkgs.callPackage ./pkgs/mesa-d3d12.nix { };
        mesa-d3d12-experiments = pkgs.callPackage ./pkgs/mesa-d3d12.nix { experiments = true; };
        # Windows toasts for WSL notifications (pkgs/wslnotifyd); exposed
        # here for its fetch-deps scripts.
        wslnotifyd = pkgs.callPackage ./pkgs/wslnotifyd { };
      };
    };
}
