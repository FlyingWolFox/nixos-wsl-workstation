# Host-only CLI tools and toolchains carried over from the Ubuntu distro
# (~/wsl-migration-inventory-final.md on Ubuntu, sections 3 to 5).
#
# Not in common.nix: the agent VMs import that, and the cloud and cluster
# tools here act on real credentials.
#
# Two sources: everyday CLI tools and anything linking the GPU stack (mpv,
# ffmpeg) come from the stable nixpkgs the system uses; toolchains and the
# cloud/cluster tools come from nixos-unstable (pkgsUnstable, see flake.nix)
# to stay current.
#
# Per repo, not here: Terraform. Each infra repo pins the version its CI uses
# in an untracked shell.nix, loaded by direnv (see programs.direnv below).
#
# Left out until decided: pnpm, Rust, Go, Ruby, keychain, graphviz, the
# virtualization stack. Python comes from uv.
{ lib, pkgs, pkgsUnstable, inputs, ... }:

let
  # SSH_ASKPASS that takes id_rsa's passphrase from the Secret Service
  # (ksecretd, modules/wslg-desktop.nix), so the only prompt is the wallet
  # unlock. Stored once with:
  #   secret-tool store --label='SSH passphrase (id_rsa)' ssh-key id_rsa
  # ssh passes the prompt as $1; anything but that passphrase (host key
  # questions, other keys) is refused rather than answered.
  sshAskpassWallet = pkgs.writeShellApplication {
    name = "ssh-askpass-wallet";
    runtimeInputs = [ pkgs.libsecret ];
    text = ''
      case "''${1:-}" in
        *"passphrase for"*/.ssh/id_rsa*) exec secret-tool lookup ssh-key id_rsa ;;
        *) exit 1 ;;
      esac
    '';
  };

  # Loads id_rsa into the agent with the passphrase from the wallet.
  #   ssh-add-wallet --auto   from shell startup: once per boot at most. A
  #                           failure (wallet prompt cancelled, passphrase not
  #                           stored) leaves a marker, and later shells stop
  #                           trying, like keychain --noask: Orca resumes many
  #                           terminals at once and must not get a prompt each.
  #   ssh-add-wallet          by hand: clears the marker and tries again.
  sshAddWallet = pkgs.writeShellApplication {
    name = "ssh-add-wallet";
    runtimeInputs = [ pkgs.openssh pkgs.util-linux pkgs.coreutils ];
    text = ''
      failed="$XDG_RUNTIME_DIR/ssh-add-wallet.failed"
      # ssh-add -l: 0 keys, 1 no keys, 2 no agent. No agent is not a wallet
      # problem; say so instead of blaming the passphrase.
      rc=0; ssh-add -l >/dev/null 2>&1 || rc=$?
      if [ "$rc" = 2 ]; then
        [ "''${1:-}" = --auto ] || echo "ssh-add-wallet: no ssh-agent at SSH_AUTH_SOCK=''${SSH_AUTH_SOCK:-<unset>}" >&2
        exit 2
      fi
      if [ "''${1:-}" = --auto ]; then
        [ -e "$failed" ] && exit 0
        exec 9>"$XDG_RUNTIME_DIR/ssh-add-wallet.lock"
        flock -n 9 || exit 0
        [ "$rc" = 0 ] && exit 0
      else
        rm -f "$failed"
      fi
      if SSH_ASKPASS=${lib.getExe sshAskpassWallet} SSH_ASKPASS_REQUIRE=force \
         ssh-add -q "$HOME/.ssh/id_rsa" </dev/null; then
        rm -f "$failed"
      else
        touch "$failed"
        [ "''${1:-}" = --auto ] || echo "ssh-add-wallet: failed; is the passphrase stored? (secret-tool store --label='SSH passphrase (id_rsa)' ssh-key id_rsa)" >&2
        exit 1
      fi
    '';
  };
  # Signing with the personal FlyingWolFox key, whose secret half never comes
  # to this machine. ~/.gnupg-personal holds only its public key; its agent
  # socket is a RemoteForward from the personal laptop's gpg-agent extra
  # socket, present only while that laptop holds an `ssh -N` connection open
  # (the laptop's on/off switch). No local agent is ever started for that
  # home, so with the laptop disconnected signing fails at once instead of
  # prompting here. Used by repos that set `gpg.program = gpg-personal`.
  gpgPersonal = pkgs.writeShellApplication {
    name = "gpg-personal";
    runtimeInputs = [ pkgs.gnupg ];
    text = ''
      export GNUPGHOME="$HOME/.gnupg-personal"
      exec gpg --no-autostart "$@"
    '';
  };
in
{
  # The forward's target: the agent socket GnuPG derives for
  # ~/.gnupg-personal (`GNUPGHOME=~/.gnupg-personal gpgconf --list-dirs
  # agent-socket`; the d.* name is a hash of that path). sshd binds the
  # forwarded socket but does not create its directory, and /run/user is
  # empty after every boot.
  systemd.user.tmpfiles.rules = [
    "d %t/gnupg 0700 - - -"
    "d %t/gnupg/d.msksa1rch9pms3yts3k4wdhq 0700 - - -"
  ];

  home.packages =
    (with pkgs; [
      # shell and CLI
      bat
      atop
      moreutils
      # moreutils ships its own `parallel`; GNU parallel wins.
      (lib.hiPrio parallel)
      pv
      pigz
      xxhash
      _7zz
      jdupes
      trash-cli
      dos2unix
      sqlite
      visidata
      xclip
      inotify-tools
      vmtouch
      reptyr
      bvi
      nettools
      rclone
      ffmpeg
      mpv

      # unstable's localstack depends on python-jose, which unstable marks
      # insecure; stable's does not.
      localstack

      # build tools
      gnumake
      meson
      ninja
    ])
    ++ (with pkgsUnstable; [
      # git; ~/.gitconfig marks the LFS filter required, so git-lfs must exist
      delta
      gh
      git-lfs


      # languages and SDKs
      nodejs_latest
      bun
      dotnet-sdk_8

      # containers, Kubernetes, cloud
      awscli2
      kubernetes-helm
      k3d
      k9s
      act
      dive
      # Apollo GraphQL CLI
      rover

      # databases: clients (psql for ~/.pg_service.conf, redis-cli) and
      # pgbouncer, for a local DB proxy
      postgresql_18
      redis
      pgbouncer
    ])
    # Codex from llm-agents.nix like Claude Code (home/common.nix); the
    # wallet-backed ssh-add (see services.ssh-agent below).
    ++ [
      inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.codex
      sshAddWallet
      gpgPersonal
      # secret-tool, for storing secrets in the wallet by hand
      pkgs.libsecret
    ];

  # Codex runs sessions through a background app-server daemon, which it
  # starts from this fixed path; Codex's own installer kept a self-updating
  # copy there. Point it at the Nix codex instead. ~/.codex/config.toml also
  # needs `[features] daemon_updates = false` (set by hand: Codex rewrites
  # that file), or the daemon's updater downloads its own build again.
  # After a codex update: `codex app-server daemon restart`.
  home.file.".codex/packages/standalone/current/codex".source =
    lib.getExe inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.codex;

  # Sets JAVA_HOME as well.
  programs.java = {
    enable = true;
    package = pkgsUnstable.jdk25;
  };

  # Commit and tag signing (commit.gpgsign in ~/.gitconfig). Same cache as
  # Ubuntu had, so agents committing all day are not prompted all day. Qt
  # pinentry: agents sign from Orca's terminals, where a curses prompt would
  # land in a pane nobody is looking at. It is built with libsecret, so its
  # "Save in password manager" box keeps each key's passphrase in the wallet;
  # after that, a boot costs one wallet unlock instead of GPG prompts.
  services.gpg-agent = {
    enable = true;
    defaultCacheTtl = 84000;
    maxCacheTtl = 84000;
    pinentry.package = pkgs.pinentry-qt;
  };

  # One ssh-agent for every process of this user (shells, Orca and its
  # agents), as keychain gave Ubuntu. The first interactive shell that finds
  # it empty starts ssh-add-wallet in the background: the wallet may need
  # unlocking (a prompt on the WSLg/Plasma screen), and no shell, least of
  # all the ones Orca resumes, should wait for that.
  services.ssh-agent.enable = true;
  programs.fish.interactiveShellInit = ''
    if test -S "$SSH_AUTH_SOCK"; and test -f ~/.ssh/id_rsa
        and not test -e $XDG_RUNTIME_DIR/ssh-add-wallet.failed
        and not ssh-add -l >/dev/null 2>&1
        ${lib.getExe sshAddWallet} --auto </dev/null >/dev/null 2>&1 &
        disown
    end
  '';

  # Per-directory environments: `cd` into a repo with an allowed .envrc and
  # its shell.nix (e.g. a pinned terraform) is loaded; nix-direnv caches the
  # evaluation so it is instant after the first time. New repos need
  # `direnv allow` once.
  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
  };
}
