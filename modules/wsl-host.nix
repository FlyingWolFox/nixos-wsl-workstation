# The NixOS-WSL host itself: Windows GPU libraries and interop, a guard for
# the binfmt_misc table every WSL distro shares, sudo that asks every time
# (with a popup for agents and other callers without a terminal), nix-ld,
# and store maintenance.
{ config, lib, pkgs, ... }:

{
  # Link the Windows GPU libraries (libd3d12, libdxcore) into
  # /run/opengl-driver so Mesa's d3d12 driver can load. Whether anything
  # actually uses that driver is decided per process with GALLIUM_DRIVER;
  # see modules/plasma-rdp.nix.
  wsl.useWindowsDriver = true;
  # Windows executables (powershell.exe, wsl.exe) stopped running after some
  # boots because the WSLInterop binfmt entry was missing; register it here.
  wsl.interop.register = true;

  # Mirrored networking routes this side's TCP and UDP to 127.0.0.1 out
  # through loopback0 (rules "ipproto tcp/udp lookup 127"), and Windows hands
  # it back on loopback0, so even a local process's connection to 127.0.0.1
  # arrives there. Trusted like lo: what reaches it is Windows' localhost,
  # which NAT mode's localhost forwarding let in as well. Absent under NAT.
  networking.firewall.trustedInterfaces = [ "loopback0" ];

  # systemd-shutdown flushes every binfmt_misc entry (writes -1 to
  # /proc/sys/fs/binfmt_misc/status) unless that mount is read-only. In WSL
  # the entries are shared by all distros, so a completed NixOS shutdown
  # (e.g. idling out) took WSLInterop away from Ubuntu and docker-desktop.
  # Make only *our* mount read-only on the way down; `bind` keeps the shared
  # superblock (and the other distros' mounts) writable.
  systemd.services.wsl-keep-binfmt = {
    description = "Keep shared binfmt_misc entries across shutdown";
    wantedBy = [ "shutdown.target" ];
    before = [ "shutdown.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.util-linux}/bin/mount -o remount,bind,ro /proc/sys/fs/binfmt_misc";
    };
  };

  # NixOS-WSL defaults this to false because its default user starts without
  # a password; nixos has one now. Agents run as nixos, so passwordless sudo
  # made every one of them root without asking.
  security.sudo.wheelNeedsPassword = true;

  # Every sudo asks. Without a terminal, sudo remembers an approval per parent
  # process, so in `sudo -A a; sudo b` the popup showed only `a` and `b` ran
  # unseen for the next 5 minutes. The cost: terminals ask every time too.
  security.sudo.extraConfig = "Defaults timestamp_timeout=0";

  # sudo approval popup. Without a terminal (agents, Claude Code, Orca),
  # `sudo -A` runs this instead of failing: a Qt password dialog on the
  # WSLg/Plasma screen that shows the full command it would authorize, read
  # from the calling sudo's command line (its parent). Everything after sudo
  # is shown, VAR=value arguments included, since sudo applies those too.
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "sudo-askpass";
      runtimeInputs = [ pkgs.kdePackages.kdialog ];
      text = ''
        # Rich text in the dialog, so escape anything taken from outside:
        # a `<` in the command could otherwise hide the rest of it.
        # (bash 5.2 otherwise reads `&` in a replacement as the match)
        shopt -u patsub_replacement
        html() { local s=$1; s=''${s//&/&amp;}; s=''${s//</&lt;}; printf '%s' "''${s//>/&gt;}"; }
        # Shell-style quoting, so `a b` and `a` `b` look different.
        safe='^[A-Za-z0-9_./=:@%+,-]+$'
        quote() {
          if [[ $1 =~ $safe ]]; then printf ' %s' "$1"
          else printf " '%s'" "''${1//\'/\'\\\'\'}"; fi
        }
        cmd="?"
        if mapfile -d "" -t argv < "/proc/$PPID/cmdline" 2>/dev/null && (( ''${#argv[@]} )); then
          # argv[0] is the setuid wrapper's store path; show it as `sudo`.
          cmd="sudo"
          for a in "''${argv[@]:1}"; do cmd+=$(quote "$a"); done
        fi
        # kdialog links QtMultimedia, which warns about a missing PipeWire
        # (WSLg has PulseAudio only) on the terminal running sudo.
        export QT_LOGGING_RULES="qt.multimedia.*=false"
        exec kdialog --title "sudo: approve command" --password \
          "$(html "''${1:-Password:}")<br><br><b>Command:</b><br><tt>$(html "$cmd")</tt>"
      '';
    })
  ];
  environment.variables.SUDO_ASKPASS = "/run/current-system/sw/bin/sudo-askpass";

  # WSL-specific: lets unpatched binaries (vscode-server et al) find their
  # interpreter.
  programs.nix-ld.enable = true;

  # No bootloader under WSL (boot.loader.systemd-boot.enable is false), so
  # configurationLimit has no effect here. nix.gc below is what prunes
  # generations.

  # Host-only, not in base.nix: the agent VMs have an ephemeral store that is
  # mostly a read-only share of this one, and microvm.nix asserts that
  # nix.optimise.automatic is incompatible with a writable store overlay.

  # Perform garbage collection weekly to maintain low disk usage
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 7d";
  };

  # Scheduled dedup rather than auto-optimise-store, which taxes every single
  # store write with hashing.
  # You can also manually optimize the store via:
  #    nix-store --optimise
  nix.optimise.automatic = true;
}
