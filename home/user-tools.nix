# Tools that Ubuntu had as per-user installs (uv tools, npm/bun globals,
# vendor install scripts into ~/.local/bin and ~/.opencode), declared here
# instead. ~/.local/bin comes before the Nix profile in PATH, so copies of
# those installs must not come over from Ubuntu.
#
# Still installed by hand, into ~/.npm-global (home/shell.nix):
#   openwiki           npm i -g openwiki
#                      (npm packages ship no lockfile for buildNpmPackage)
# Not here on purpose: poetry, whose version must match each project's
# lockfile (run it with uvx), and single-repo tools like datacontract-cli.
{ lib, pkgs, pkgsUnstable, inputs, ... }:

let
  agents = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};
  # Unstable, like the other fast-moving dev tools (dev-tools.nix): stable
  # lags months behind, and yt-dlp breaks when sites change.
  py = pkgsUnstable.python3Packages;

  # Rust since 5.x; PyPI only carries prebuilt wheels.
  nb-clean = pkgs.rustPlatform.buildRustPackage rec {
    pname = "nb-clean";
    version = "6.0.0";
    src = pkgs.fetchFromGitHub {
      owner = "srstevenson";
      repo = "nb-clean";
      rev = "v${version}";
      hash = "sha256-8Onm+GMd6C5NrGcKRG4GliVrqzTy/qf+mvqVeMs7+jQ=";
    };
    cargoHash = "sha256-zopymUk1jQcUTC6bReatYIj4h/nBTF352+wfKpLRKfA=";
    # The .gitignore tests set up a repo with `git init`.
    nativeCheckInputs = [ pkgs.git ];
    meta.mainProgram = "nb-clean";
  };

  justhtml = py.buildPythonApplication rec {
    pname = "justhtml";
    version = "3.18.0";
    pyproject = true;
    src = py.fetchPypi {
      inherit pname version;
      hash = "sha256:6d6b3fac20001b96635aab91e71362d0269083b714f016957f4a032e69e4ffe5";
    };
    build-system = [ py.hatchling ];
    meta.mainProgram = "justhtml";
  };

  claude-code-transcripts = py.buildPythonApplication rec {
    pname = "claude-code-transcripts";
    version = "0.6";
    pyproject = true;
    src = py.fetchPypi {
      pname = "claude_code_transcripts";
      inherit version;
      hash = "sha256:c4cf35cd7f02bf6b71cb577c0a39ad25a184eeaf13ec6a2c8d6cdc2900324390";
    };
    # Pins uv_build below 0.10; nixpkgs has a newer one, which builds it fine.
    postPatch = ''
      substituteInPlace pyproject.toml \
        --replace-fail '"uv_build>=0.9.7,<0.10.0"' '"uv_build"'
    '';
    build-system = [ py.uv-build ];
    dependencies = with py; [
      click
      click-default-group
      httpx
      jinja2
      markdown
      questionary
    ];
    meta.mainProgram = "claude-code-transcripts";
  };
in
{
  home.packages = [
    # Agent CLIs, from llm-agents.nix like claude-code and codex.
    agents.antigravity-cli # agy
    agents.autolith
    agents.cursor-agent
    agents.opencode
    # opencode's installer also put an `opencode2` next to it that just runs
    # opencode; kept so scripts using either name work.
    (pkgs.writeShellScriptBin "opencode2" ''exec ${lib.getExe agents.opencode} "$@"'')
    # Claude Code's status line (statusLine in ~/.claude/settings.json).
    agents.ccstatusline
    # T3 Code: `t3` is the CLI and server, `t3code-desktop` the desktop app.
    agents.t3code
    agents.t3code-desktop
    # Orca IDE: `orca-ide` starts the app, `orca` is its CLI. Not the
    # AppImage: appimage-run's sandbox replaces /init, which WSL's binfmt
    # entry for Windows executables resolves per process (no F flag), so no
    # .exe ran from Orca's terminals (az, op, reg.exe; Claude Code quit over
    # the garbled policy lookup), and its no_new_privs flag blocked sudo.
    # Trails upstream by about a day; updates with `nix flake update
    # llm-agents`. Its data stays in ~/.config/orca.
    agents.orca

    # Former uv tools.
    pkgsUnstable.ruff
    # nixpkgs wires in deno and yt-dlp-ejs, which YouTube's JS challenges
    # need. It trails upstream by days; when a site change breaks it first,
    # yt-dlp-latest runs the newest PyPI release through uvx instead.
    pkgsUnstable.yt-dlp
    (pkgs.writeShellApplication {
      name = "yt-dlp-latest";
      runtimeInputs = [ pkgs.uv pkgsUnstable.deno pkgs.ffmpeg ];
      text = ''exec uvx --from "yt-dlp[default]@latest" yt-dlp "$@"'';
    })
    (py.llm.withPlugins {
      llm-anthropic = true;
      llm-gemini = true;
    })
    nb-clean
    justhtml
    claude-code-transcripts
  ];
}
