# Desktop apps for the host, shown through WSLg now and in the Plasma
# session (modules/plasma-rdp.nix) later. Host-only: the agent VMs are
# reached over SSH and have no display.
# mpv is in dev-tools.nix.
#
# Their settings and data stay mutable in ~/.config, like on any desktop;
# only the programs are declared here.
{ lib, pkgs, pkgsUnstable, inputs, ... }:

let
  # Unfree packages come from a second import of nixpkgs-unstable that
  # allows only them by name, instead of allowUnfree for everything. The
  # flake's pkgsUnstable is the plain legacyPackages and refuses them.
  unfree = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfreePredicate = p: builtins.elem (lib.getName p) [ "vscode" ];
  };

  # VS Code, the Microsoft build: Pylance, the Jupyter and remote extensions
  # are licensed for it only, so not VSCodium. Unstable, like the other
  # fast-moving dev tools: stable trails by months, and Marketplace
  # extensions soon need a newer engine. Extensions come from the
  # Marketplace and update themselves (~/.vscode/extensions).
  #
  # --password-store: Chromium picks its secret backend from the desktop it
  # detects. On WSLg there is none, and it falls back to a hardcoded key;
  # in Plasma it would pick kwallet6. libsecret works in both (ksecretd
  # serves the Secret Service API, modules/wslg-desktop.nix), so tokens
  # saved in one session are found in the other.
  #
  # No ozone flag. NIXOS_OZONE_WL=1 makes the package's wrapper pass
  # --ozone-platform-hint=auto, and auto means Wayland only when
  # XDG_SESSION_TYPE=wayland. WSLg leaves that unset, so on WSLg it runs on
  # X11 (XWayland) unless started with both variables; in the Plasma session
  # NIXOS_OZONE_WL alone is enough. Both worked on WSLg, two windows,
  # menus and dialogs included.
  #
  # DONT_PROMPT_WSL_INSTALL: under WSL its launcher script asks "use the
  # Windows build instead? [y/N]" on every start and quits on anything but
  # y, so desktop launches (stdin empty) and `code --install-extension`
  # never got past it.
  vscodeBase = unfree.vscode.override {
    commandLineArgs = "--password-store=gnome-libsecret";
  };
  vscode = pkgs.symlinkJoin {
    name = "vscode-${vscodeBase.version}";
    paths = [ vscodeBase ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      rm "$out/bin/code"
      makeWrapper ${vscodeBase}/bin/code "$out/bin/code" \
        --set DONT_PROMPT_WSL_INSTALL 1
    '';
    meta.mainProgram = "code";
  };

  # Windows' VS Code, for Remote WSL into this distro (the server runs
  # through nix-ld). The native `code` above shadows its launcher, which
  # WSL appends to PATH; this finds it there.
  code-win = pkgs.writeShellScriptBin "code-win" ''
    IFS=: read -ra dirs <<< "$PATH"
    for d in "''${dirs[@]}"; do
      case "$d" in /mnt/*) [ -x "$d/code" ] && exec "$d/code" "$@" ;; esac
    done
    echo "code-win: no Windows VS Code launcher on PATH" >&2
    exit 1
  '';
in
{
  home.packages = [
    vscode
    code-win

    # SQLite browser; SQLiteStudio renamed itself Letos with 4.0, and
    # keeps its config in ~/.config/letos.org (3.x used ~/.config/SalSoft).
    # Unstable: stable has only SQLiteStudio 3.4.
    pkgsUnstable.letos
    # Disk usage browser.
    pkgs.qdirstat

    # DBeaver Community; data in ~/.local/share/DBeaverData. Unstable, so a
    # workspace from a current DBeaver elsewhere opens in the same or a
    # newer version. 26.3 is built for Java 25, and the package still runs
    # it on OpenJDK 21 (UnsupportedClassVersionError at start); drop the
    # override once nixpkgs moves it.
    (pkgsUnstable.dbeaver-bin.override { openjdk21 = pkgsUnstable.openjdk25; })
  ];
}
