# AWS Client VPN on NixOS-WSL, with SAML sign-in through Windows.
#
# AWS's Linux client is Ubuntu-only, so this uses OpenVPN 2.6 with the
# community AWS SAML patch (patches/openvpn-aws-saml.patch) and the flow in
# aws-vpn-connect.py. Sign-in runs in a headless Windows Firefox: an Entra
# tenant's Conditional Access may refuse a Linux browser (AADSTS53003) while
# Windows SSO signs in silently. The identity provider posts the answer to
# 127.0.0.1:35001, which WSL's localhost forwarding carries to this side.
# That ties this module to NixOS-WSL with interop on.
#
#   sudo -A systemctl start aws-vpn-<profile>   # sign in and connect
#   journalctl -u aws-vpn-<profile>             # progress; no secrets logged
#
# The client profiles (services.awsVpnSaml.profiles) are not part of the
# configuration. They hold the endpoint IDs and the endpoints' CA
# certificates (no secrets), and live outside the Nix store, root-only, as
# /var/lib/aws-vpn/<profile>.ovpn. Download them from the AWS Client VPN
# self-service portal, or copy the ones AWS's Windows client keeps:
#   sudo install -D -m600 \
#     "/mnt/c/Users/<you>/AppData/Roaming/AWSVPNClient/OpenVpnConfigs/<profile name>" \
#     /var/lib/aws-vpn/<profile>.ovpn
# The files are used as downloaded: aws-vpn-connect.py drops the options its
# flow replaces (remote, auth-user-pass, ...) at run time.
#
# Windows' own AWS VPN client can run at the same time. The two sides share
# 127.0.0.1:35001 only while a sign-in is pending, and the listener here
# rejects answers to any other sign-in.
{ config, lib, pkgs, ... }:

let
  # Its own package: the patch changes OpenVPN's wire format, so it must
  # never replace the system openvpn. Not installed; the units call it by
  # store path.
  openvpnAws = pkgs.openvpn.overrideAttrs (old: {
    pname = "openvpn-aws";
    patches = (old.patches or [ ]) ++ [ ./patches/openvpn-aws-saml.patch ];
  });

  connect = pkgs.writers.writePython3Bin "aws-vpn-connect" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./aws-vpn-connect.py);

  cfg = config.services.awsVpnSaml;

  unit = name: p: {
    description = "AWS Client VPN: ${p.description}";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # A sign-in needs the user signed in to Windows; the challenge stage
    # waits for the network, and all units share a sign-in lock.
    wantedBy = lib.optional cfg.autostart "multi-user.target";
    path = [ pkgs.iproute2 pkgs.coreutils ];
    # No sandboxing: interop (.exe) breaks in a sandbox. Neither PrivateTmp
    # nor a changed root.
    serviceConfig = {
      ExecStart = lib.escapeShellArgs ([
        "${connect}/bin/aws-vpn-connect"
        "--openvpn" "${openvpnAws}/bin/openvpn"
        "--profile" "/var/lib/aws-vpn/${name}.ovpn"
        "--dev" p.dev
        "--firefox-profiles" cfg.firefoxProfiles
        "--firefox-profile-marker" "nixos-aws-vpn"
      ] ++ lib.optionals (cfg.socketMark != null) [ "--mark" cfg.socketMark ] ++ [
        "--"
        # Routes only; DNS is handled separately, and nothing may take the
        # default route.
        "--pull-filter" "ignore" "redirect-gateway"
        "--pull-filter" "ignore" "dhcp-option"
      ]);
      RuntimeDirectory = "aws-vpn-${name}";
      RuntimeDirectoryMode = "0700";
      StateDirectory = "aws-vpn";
      StateDirectoryMode = "0700";
      # OpenVPN exits on any soft restart (--remap-usr1 SIGTERM), with
      # status 0, so restart on any exit: a dropped tunnel needs a new
      # sign-in. `systemctl stop` is not an exit and stays stopped.
      Restart = "always";
      RestartSec = 30;
    };
    # Waiting for the network happens inside the script, so only a failed
    # sign-in or a dropped tunnel counts here. A sign-in that keeps failing
    # opens a browser window each time: give up after five in 15 minutes.
    startLimitIntervalSec = 900;
    startLimitBurst = 5;
  };
in
{
  options.services.awsVpnSaml = {
    profiles = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          description = lib.mkOption {
            type = lib.types.str;
            description = "Shown in the unit's description.";
          };
          dev = lib.mkOption {
            type = lib.types.str;
            description = "The tun device's name.";
          };
        };
      });
      default = { };
      example = { staging = { description = "Example staging"; dev = "aws-stg"; }; };
      description = "One aws-vpn-<name> unit each, reading /var/lib/aws-vpn/<name>.ovpn.";
    };
    windowsUser = lib.mkOption {
      type = lib.types.str;
      description = "The Windows account whose Firefox signs in.";
    };
    firefoxProfiles = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/c/Users/${cfg.windowsUser}/AppData/Local/nixos-aws-vpn/firefox-profiles";
      defaultText = lib.literalExpression ''"/mnt/c/Users/''${windowsUser}/AppData/Local/nixos-aws-vpn/firefox-profiles"'';
      description = ''
        Where each sign-in gets a fresh Firefox profile of its own, deleted
        afterwards. Its own, so it never collides with a profile Firefox
        has open; fresh, because a reused one ended up relaunching itself
        at every start and dropping the sign-in URL. It needs no state:
        Windows SSO comes from policy. Its path must contain
        "nixos-aws-vpn", which identifies the sign-in Firefox processes.
      '';
    };
    autostart = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Start every profile at boot, not only by hand.";
    };
    socketMark = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "0x20000000";
      description = ''
        Firewall mark on OpenVPN's own socket (`--mark`), also used to look
        up the path MTU. Lets another VPN exempt the tunnels' outer packets
        (mullvad.nix sets it).
      '';
    };
  };

  config.systemd.services = lib.mapAttrs' (
    name: p: lib.nameValuePair "aws-vpn-${name}" (unit name p)
  ) cfg.profiles;
}
