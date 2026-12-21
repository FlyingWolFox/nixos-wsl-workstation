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
    config.allowUnfreePredicate = p: builtins.elem (lib.getName p) [
      "vscode" "zoom" "pureref" "obsidian" "android-studio" "slack"
    ];
  };

  # Android Studio, unfree, from the import above. Unstable: stable trails
  # by a year, and the IDE settings copied from a current Studio elsewhere
  # (~/.config/Google/AndroidStudio<version>) open only in the same
  # version. The SDK, emulator and AVDs are Studio's own, installed by its
  # setup wizard in ~/Android/Sdk; nixpkgs' FHS env runs their prebuilt
  # binaries.
  #
  # The wrapper starts it in a clean environment. Apps started by a global
  # shortcut in the Plasma session inherit KWin's GPU environment
  # (modules/plasma-rdp.nix: mesaGpuEnv, gpu-run), and so does everything
  # started from them. The emulator passes guest Vulkan through to the
  # host, and with /run/opengl-driver/lib on LD_LIBRARY_PATH the system's
  # dzn ICD loads; stencil writes on it can remove the device. Studio's own
  # wrapper adds the libraries it needs.
  #
  # ANDROID_EMULATOR_WAIT_TIME_BEFORE_KILL: on close the emulator waits 20 s
  # for qemu and then kills it. The first quick-boot snapshot of an AVD
  # with several GB of RAM takes longer to write (17 s for 6 GB, plus the
  # shutdown), so it was cut off with no error, and every later start
  # fell back to a cold boot. The emulator reads this from its
  # environment only, and inherits it from Studio.
  androidStudioBase = unfree.androidStudioPackages.stable;
  android-studio = pkgs.symlinkJoin {
    name = "android-studio-${androidStudioBase.version}";
    paths = [ androidStudioBase ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      rm "$out/bin/android-studio"
      makeWrapper ${androidStudioBase}/bin/android-studio "$out/bin/android-studio" \
        ${lib.concatMapStringsSep " " (v: "--unset ${v}") [
          "LD_LIBRARY_PATH" "GALLIUM_DRIVER" "GALLIUM_THREAD"
          "D3D12_STENCIL_CLEAR_ELIDE" "D3D12_STENCIL_GUARD"
          "__EGL_VENDOR_LIBRARY_FILENAMES" "GBM_BACKENDS_PATH"
          "MESA_EXTENSION_OVERRIDE" "VK_DRIVER_FILES"
        ]} \
        --set ANDROID_EMULATOR_WAIT_TIME_BEFORE_KILL 180
    '';
    meta.mainProgram = "android-studio";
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

  # SpeedCrunch moved to GitHub and released 1.x there; nixpkgs still
  # builds 0.12 from the old Bitbucket repository. 1.2 writes sessions in a
  # new format (session-v1) that 0.12 can't read, so a session from a 1.2
  # elsewhere needs this. Built against stable's Qt, the one the Plasma
  # session runs, so it loads the session's platform theme. Drop this once
  # nixpkgs has 1.2 or newer.
  speedcrunch = pkgs.speedcrunch.overrideAttrs (old: {
    version = "1.2.0";
    src = pkgs.fetchFromGitHub {
      owner = "heldercorreia";
      repo = "speedcrunch";
      rev = "v1.2.0";
      hash = "sha256-Dc/qZaBjyAf15Pg57Nb5gDYTnfdi4hpJJCvDkKhbJhk=";
    };
    # 1.x builds from the top-level CMakeLists.txt, and with Qt 6 as it
    # is: nixpkgs' Qt 6 patch is for 0.12.
    sourceRoot = "source";
    patches = [ ];
    # Its CMake looks up xcb through pkg-config when Qt has xcb support.
    nativeBuildInputs = old.nativeBuildInputs ++ [ pkgs.pkg-config ];
    buildInputs = old.buildInputs ++ [ pkgs.libxcb ];
  });

  # KTimeTracker from the author's fork (export fixes and remembered export
  # settings, see its ChangeLog.md), master branch, instead of KDE's 6.0.0.
  # Built against stable's KDE Frameworks, the ones the Plasma session runs.
  # The fork also needs KIconThemes and KCrash.
  ktimetracker = pkgs.ktimetracker.overrideAttrs (old: {
    version = "6.0.0-0fwf2";
    src = pkgs.fetchFromGitHub {
      owner = "FlyingWolFox";
      repo = "ktimetracker";
      rev = "51f405a0dfd364f78cdc5a355b441a8c80ae0240";
      hash = "sha256-XKoxIxE+gNCwqk1/vEUmsi0i5lI4YXEO2eEB91PoNkE=";
    };
    buildInputs = old.buildInputs ++ (with pkgs.kdePackages; [ kiconthemes kcrash ]);
  });

  # JDownloader 2 isn't in nixpkgs. It's a Java program that updates
  # itself in place, so it lives in a writable folder, ~/.local/share/
  # jdownloader: an install copied there, or JDownloader.jar from
  # jdownloader.org. This only runs it, on nixpkgs' Java 25, the version its own installers bundle.
  # The menu entry's icon "jdownloader" comes from the user's icon theme
  # folder (~/.local/share/icons), copied from the install's themes/.
  jdownloader =
    let
      run = pkgs.writeShellScriptBin "jdownloader" ''
        dir="''${XDG_DATA_HOME:-$HOME/.local/share}/jdownloader"
        if [ ! -f "$dir/JDownloader.jar" ]; then
          echo "jdownloader: no JDownloader.jar in $dir; copy an install there," \
            "or JDownloader.jar from jdownloader.org" >&2
          exit 1
        fi
        cd "$dir"
        exec ${pkgs.openjdk25}/bin/java -jar JDownloader.jar "$@"
      '';
      desktop = pkgs.makeDesktopItem {
        name = "jdownloader";
        desktopName = "JDownloader 2";
        comment = "Download manager";
        exec = "jdownloader";
        icon = "jdownloader";
        categories = [ "Network" "FileTransfer" ];
      };
    in
    pkgs.symlinkJoin {
      name = "jdownloader";
      paths = [ run desktop ];
    };

  # PureRef, unfree, from the import above. Not nixpkgs' package as is:
  # pureref.com serves only its newest release, whatever version the URL
  # asks for, so nixpkgs' pinned hash breaks at every release (2.1.3 broke
  # with 2.1.4). When the build fails with a hash mismatch, bump version
  # and hash here. Otherwise as nixpkgs does it: the AppImage bundles its
  # own Qt, so it doesn't depend on the session's Qt version.
  pureref =
    let
      inherit (unfree) appimageTools;
      pname = "pureref";
      version = "2.1.4";
      src =
        pkgs.runCommand "PureRef-${version}.AppImage"
          {
            nativeBuildInputs = [ pkgs.curl pkgs.gnugrep pkgs.cacert ];
            outputHash = "sha256-7HhONcMLT7/Ntn+cG3jyYsIlvp4dRP8YvlvMRNLX+ZU=";
            outputHashMode = "flat";
          }
          # The site answers curl's default user agent with an empty page.
          ''
            ua="nix fetcher (home-manager package build)"
            key="$(curl -s -A "$ua" https://www.pureref.com/download.php \
              | grep '%3D%3D' | cut -d '"' -f2)"
            curl -sL -A "$ua" --output $out \
              "https://www.pureref.com/files/build.php?build=LINUX64.Appimage&version=${version}&downloadKey=$key"
          '';
      archive = appimageTools.extract { inherit pname version src; };
    in
    appimageTools.wrapType2 {
      inherit pname version src;
      nativeBuildInputs = [ pkgs.makeWrapper ];
      extraInstallCommands = ''
        mv $out/bin/pureref $out/bin/PureRef
        ln -s $out/bin/PureRef $out/bin/pureref
        cp -r ${archive}/usr/share $out
        wrapProgram $out/bin/PureRef \
          --set QT_QPA_PLATFORM xcb \
          --unset QT_STYLE_OVERRIDE \
          --set FONTCONFIG_FILE /etc/fonts/fonts.conf
      '';
      meta = {
        description = "Reference image viewer";
        homepage = "https://www.pureref.com";
        license = lib.licenses.unfree;
        mainProgram = "pureref";
        platforms = [ "x86_64-linux" ];
      };
    };

  # Thunderbird with a tray icon like its own on Windows (start in the tray,
  # click to show or hide, minimize to the tray, a dot for new mail):
  # pkgs/thunderbird-tray. Its add-on is force-installed by policy and its
  # native-messaging host goes in the wrapper. The icon itself is built on
  # stable's Qt, the session's; start it instead of Thunderbird (autostart).
  thunderbird-tray = pkgs.callPackage ../pkgs/thunderbird-tray { };
  # The menu entry starts it through the tray icon too (--show: start, or
  # bring forward), from Thunderbird's own entry so the rest stays in sync.
  # In ~/.local/share/applications, which comes before the package's copy.
  thunderbirdMenuEntry = pkgs.runCommand "thunderbird.desktop" { } ''
    sed -E 's#^Exec=thunderbird --name thunderbird (%U)$#Exec=thunderbird-tray --show \1#' \
      ${thunderbird}/share/applications/thunderbird.desktop > $out
    grep -q '^Exec=thunderbird-tray --show' $out
  '';
  thunderbird = pkgsUnstable.wrapThunderbird pkgsUnstable.thunderbird-unwrapped {
    nativeMessagingHosts = [ thunderbird-tray ];
    extraPolicies.ExtensionSettings."thunderbird-tray@local" = {
      installation_mode = "force_installed";
      install_url = "file://${thunderbird-tray}/share/thunderbird-tray/thunderbird-tray@local.xpi";
    };
  };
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

    # Office suite, the Qt 6 build so Plasma gives it Breeze and KDE's file
    # dialogs. Stable, though it trails by a release or two: Qt loads only
    # plugins built for its own version (they use its private API), and
    # unstable's LibreOffice, on a newer Qt than the session's, couldn't
    # load the session's Breeze style or KDE platform theme, so it got
    # Qt's own file dialog.
    pkgs.libreoffice-qt6-fresh
    # Unstable: stable is still on GIMP 3.0.
    pkgsUnstable.gimp3
    pkgs.vlc
    speedcrunch
    # Batch file renamer, the KDE counterpart to Dolphin.
    pkgs.krename
    ktimetracker
    # Drop-down terminal (F12), KDE's.
    pkgs.kdePackages.yakuake
    pureref
    jdownloader
    # Mail. Unstable, which gets Thunderbird's releases first: a profile
    # copied from a current Thunderbird elsewhere opens only in the same or
    # a newer version. A GTK app, so a newer Qt is no concern.
    thunderbird
    thunderbird-tray
    # Zoom, unfree, from the import above.
    unfree.zoom-us
    # Notes. Unfree; unstable, which follows Obsidian's releases (it
    # updates itself on other systems, and a vault's settings may need the
    # same version). Vaults are plain folders; see services.syncthing.
    unfree.obsidian
    android-studio
    # Slack. Unfree; unstable, which follows its releases. Nothing local to
    # migrate: a workspace lives on Slack's servers. Its "Sign in" goes
    # through the default browser, which hands a slack://…/magic-login/…
    # link back. Where the workspace signs in through an identity provider
    # that this machine can't reach, a browser here that already has a
    # Slack web session (a profile moved from another machine) skips the
    # provider. A link carried over from a browser on another machine
    # doesn't work: Slack asks for an emailed code, and the app closes that
    # form within a second (4.53.287).
    unfree.slack
    # Gradle for projects without a wrapper; projects with one (gradlew)
    # download their own version.
    pkgs.gradle
  ];

  # The Android SDK that Studio installs, for builds and adb from a
  # shell. adb comes from the SDK, not nixpkgs' android-tools: Studio and
  # the emulator use the SDK's adb, and two adb versions kill each other's
  # server on port 5037.
  home.sessionVariables.ANDROID_HOME = "$HOME/Android/Sdk";
  home.sessionPath = [ "$HOME/Android/Sdk/platform-tools" ];

  # Syncthing as a user service, its config mutable in
  # ~/.local/state/syncthing like on any desktop: devices and folders are
  # set up in its GUI (http://127.0.0.1:8385), not here. Put an existing
  # identity's cert.pem and key.pem there before the first start to keep
  # its device ID.
  services.syncthing.enable = true;
  # Not the default 8384: under WSL's mirrored networking this side shares
  # 127.0.0.1 with Windows, where Windows' own Syncthing holds 8384 (the
  # GUI then fails with "address already in use" and Syncthing exits).
  services.syncthing.guiAddress = "127.0.0.1:8385";

  xdg.dataFile."applications/thunderbird.desktop".source = thunderbirdMenuEntry;
}
