# A tray icon for Thunderbird on KDE Plasma (Wayland), like Thunderbird's own
# on Windows; see thunderbird-tray.py. Three parts:
# - bin/thunderbird-tray, the icon (PyQt6, on the Qt the session runs: build
#   it with the same nixpkgs as Plasma);
# - share/thunderbird-tray/thunderbird-tray@local.xpi, the add-on that
#   reports new mail; install it through Thunderbird's policies
#   (ExtensionSettings, force_installed);
# - lib/mozilla/native-messaging-hosts/thunderbird_tray.json and
#   bin/thunderbird-tray-host, its native-messaging host: pass the package
#   in the Thunderbird wrapper's nativeMessagingHosts.
# Bump the add-on's version (addon/manifest.json) with every change to it:
# Thunderbird replaces a force-installed add-on only when its version
# changes.
{
  lib,
  stdenvNoCC,
  python3,
  qt6,
  zip,
}:

let
  python = python3.withPackages (ps: [ ps.pyqt6 ]);
in
stdenvNoCC.mkDerivation {
  pname = "thunderbird-tray";
  version = "1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./thunderbird-tray.py
      ./host.py
      ./kwin
      ./addon
    ];
  };

  nativeBuildInputs = [
    qt6.wrapQtAppsHook
    zip
  ];
  buildInputs = [
    qt6.qtbase
    qt6.qtwayland
  ];
  dontWrapQtApps = true;

  installPhase = ''
    runHook preInstall
    share=$out/share/thunderbird-tray
    mkdir -p $out/bin $share/kwin $out/lib/mozilla/native-messaging-hosts

    install -m 755 thunderbird-tray.py $out/bin/thunderbird-tray
    sed -i "1i #!${python}/bin/python3" $out/bin/thunderbird-tray
    install -m 755 host.py $out/bin/thunderbird-tray-host
    sed -i "1i #!${python3}/bin/python3" $out/bin/thunderbird-tray-host
    install -m 644 kwin/*.js $share/kwin/

    (cd addon && zip -q -X -r $share/thunderbird-tray@local.xpi manifest.json schema.json implementation.js background.js)

    cat > $out/lib/mozilla/native-messaging-hosts/thunderbird_tray.json <<JSON
    {
      "name": "thunderbird_tray",
      "description": "Passes the new-mail count to the thunderbird-tray icon",
      "path": "$out/bin/thunderbird-tray-host",
      "type": "stdio",
      "allowed_extensions": ["thunderbird-tray@local"]
    }
    JSON
    runHook postInstall
  '';

  postFixup = ''
    wrapQtApp $out/bin/thunderbird-tray
  '';

  meta = {
    description = "Tray icon for Thunderbird on KDE Plasma under Wayland";
    license = lib.licenses.gpl2Only;
    mainProgram = "thunderbird-tray";
    platforms = lib.platforms.linux;
  };
}
