# Desktop services for GUI apps shown through WSLg, outside the Plasma
# session (modules/plasma-rdp.nix): a secret store and notifications.
#
# Both are started on demand over D-Bus, i.e. as systemd user units, so they
# see the user manager's environment and not the shell's. WSL sets DISPLAY and
# WAYLAND_DISPLAY only in the shell; wslg-environment copies them into the
# manager so these daemons (and portal backends) can open windows on WSLg.
# GTK guesses wayland-0 when WAYLAND_DISPLAY is unset, Qt does not: without it
# ksecretd's password prompt cannot show.
#
# plasma-rdp hands everything over to the Plasma session and back: before
# startplasma it stops wslg-environment and both daemons (WSLg's sockets must
# not leak into the session, and plasmashell must get
# org.freedesktop.Notifications), afterwards it stops the daemons again, so
# the next use starts them on WSLg, and restarts wslg-environment.
{ config, pkgs, lib, ... }:

let
  wslnotifyd = pkgs.callPackage ../pkgs/wslnotifyd { };
  kwallet = pkgs.kdePackages.kwallet;
  # ExecCondition: exit 0 (go ahead) only while no Plasma session is
  # starting, running or stopping.
  noPlasmaSession = pkgs.writeShellScript "no-plasma-session" ''
    case "$(${pkgs.systemd}/bin/systemctl --user show -P ActiveState plasma-workspace.target)" in
      inactive|failed|"") exit 0 ;;
      *) exit 1 ;;
    esac
  '';
in
{
  systemd.user.services.wslg-environment = {
    description = "WSLg's display sockets in the user manager environment";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionPathExists = "/mnt/wslg/runtime-dir/wayland-0";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # Not during a Plasma session: nixos-rebuild switch starts this
      # (enabled, stopped by plasma-rdp) again, and new user-manager and
      # D-Bus launches went to WSLg's Weston (2026-11-08). plasma-rdp stops
      # graphical-session.target before it starts this unit again.
      ExecCondition = "${pkgs.runtimeShell} -c '! ${pkgs.systemd}/bin/systemctl --user is-active --quiet graphical-session.target'";
      ExecStart = "${pkgs.systemd}/bin/systemctl --user set-environment DISPLAY=:0 WAYLAND_DISPLAY=wayland-0";
      ExecStop = "${pkgs.systemd}/bin/systemctl --user unset-environment DISPLAY WAYLAND_DISPLAY";
    };
  };

  # ---- Color emoji -----------------------------------------------------------
  # For every GUI app, on WSLg or in Plasma. fontconfig's emoji default is
  # Noto Color Emoji, but nothing installs it: fonts.enableDefaultPackages is
  # off and Plasma adds only noto-fonts and hack-font. Without it apps fall
  # back to monochrome glyphs (Noto Sans Symbols 2, DejaVu Sans) or tofu.
  # Running apps cache the font list: restart them after a switch.
  fonts.packages = [ pkgs.noto-fonts-color-emoji ];

  # ---- Secret Service: ksecretd ----------------------------------------------
  # KWallet's daemon also implements org.freedesktop.secrets (libsecret:
  # secret-tool, gh, browsers, VS Code), but kwallet ships no activation file
  # for that name; inside Plasma it is started by the session. No PAM login
  # unlocks the wallet here, so it asks for its password on first use.
  systemd.user.services.ksecretd = {
    description = "KDE Wallet (Secret Service)";
    serviceConfig = {
      Type = "dbus";
      BusName = "org.freedesktop.secrets";
      ExecStart = "${kwallet}/bin/ksecretd";
    };
  };
  services.dbus.packages = [
    (pkgs.writeTextDir "share/dbus-1/services/org.freedesktop.secrets.service" ''
      [D-BUS Service]
      Name=org.freedesktop.secrets
      Exec=${kwallet}/bin/ksecretd
      SystemdService=ksecretd.service
    '')
  ];

  # ---- Notifications: WslNotifyd ---------------------------------------------
  # Shows notifications as Windows toasts (pkgs/wslnotifyd). Plasma also
  # claims org.freedesktop.Notifications with an activation file that only
  # waits for plasmashell; this one has to win, so it is in the per-user
  # profile, which the session bus reads before the system profile. During a
  # Plasma session plasmashell owns the name, and the condition keeps
  # WslNotifyd out should anything ask while it is starting or restarting.
  systemd.user.services.WslNotifyd = {
    description = "WslNotifyd: notifications as Windows toasts";
    serviceConfig = {
      Type = "dbus";
      BusName = "org.freedesktop.Notifications";
      ExecCondition = "${noPlasmaSession}";
      ExecStart = lib.getExe wslnotifyd;
      # As upstream's unit: WSL interop does not pass signals on to the
      # Windows process, so only the daemon is signalled and it shuts the
      # Windows side down itself.
      KillMode = "mixed";
    };
  };
  users.users.${config.wsl.defaultUser}.packages = [
    (pkgs.writeTextDir "share/dbus-1/services/org.freedesktop.Notifications.service" ''
      [D-BUS Service]
      Name=org.freedesktop.Notifications
      Exec=${lib.getExe wslnotifyd}
      SystemdService=WslNotifyd.service
    '')
  ];
}
