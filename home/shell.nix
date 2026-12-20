# Shell environment carried over from the Ubuntu distro's fish setup
# (~/.config/fish and fish_variables there).
#
# Environment goes in home.sessionVariables and home.sessionPath rather than
# fish config: bash reads those too, and the agents (Claude Code, Codex) run
# their commands in bash.
#
# Not carried over:
#   keychain                  ssh-agent + ssh-add-wallet (dev-tools.nix)
#   nvm, its node/npm/npx/yarn wrappers, oh-my-fish, fisher, bass
#                             node and bun come from Nix
#   dbus-launch workaround    systemd provides the session bus here
#   LD_LIBRARY_PATH=/lib:/usr/lib:...
#                             would make Nix binaries load Ubuntu-style libs
#   GTK_THEME, QT_QPA_PLATFORMTHEME
#                             Plasma's theming covers WSLg apps
#   pnpm, Homebrew, opencode  not installed here
#   EDITOR=vim                neovim is the default editor (common.nix)
{ pkgs, ... }:

{
  home.sessionPath = [
    "$HOME/scripts"
    # Global installs (`bun add -g`, `npm i -g`). Nix's bun and node live in
    # the read-only store, so their default global prefixes are unwritable.
    "$HOME/.bun/bin"
    "$HOME/.npm-global/bin"
  ];

  home.sessionVariables = {
    NPM_CONFIG_PREFIX = "$HOME/.npm-global";
    UV_PYTHON = "3.14";
    # Claude Code's temp files, session scratchpads included, outside /tmp;
    # the tmpfiles rule below prunes what has not been touched in 7 days.
    CLAUDE_CODE_TMPDIR = "$HOME/.cache/claude-tmp";
  };

  systemd.user.tmpfiles.rules = [ "d %h/.cache/claude-tmp 0700 - - 7d" ];

  home.packages = [
    # The Windows 1Password CLI, minus the \r it adds to each line, so
    # $(op read ...) values have no trailing carriage return. Found through
    # winget's link folder rather than the Windows PATH, which SSH sessions
    # don't have. It talks to the Windows 1Password app (whose unlock may
    # need an SSO sign-in that only Windows can do).
    (pkgs.writeShellApplication {
      name = "op";
      runtimeInputs = [ pkgs.coreutils ];
      text = ''
        op=op.exe
        for f in /mnt/c/Users/*/AppData/Local/Microsoft/WinGet/Links/op.exe; do
          if [ -e "$f" ]; then op=$f; break; fi
        done
        "$op" "$@" | tr -d '\r'
      '';
    })
    # The Windows Azure CLI by its full path, for SSH sessions too. Not a
    # Linux az: its Entra tokens are refreshed from the device that runs it,
    # and Conditional Access may admit only Windows devices. Its bash
    # launcher already prints LF line endings (AZ_LAUNCHER=bash).
    (pkgs.writeShellScriptBin "az" ''
      exec "/mnt/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az" "$@"
    '')
  ];

  programs.fish = {
    # Windows' llama.cpp build, from the Windows PATH.
    shellAliases.llama-server = "llama-server.exe";

    interactiveShellInit = ''
      # Personal API keys (GEMINI_API_KEY); a plain file, kept out of the
      # world-readable Nix store.
      test -f ~/.env.fish; and source ~/.env.fish

      # Orca exports fish_history=orca_<id> to each terminal, so every pane
      # starts with an empty history of its own. Use the shared one, as the
      # Ubuntu config did. Erasing it also unexports it for child shells.
      if string match -q 'orca_*' -- "$fish_history"
          set -e fish_history
      end

      # Windows Terminal: report the cwd, so duplicated tabs and panes
      # (Ctrl+Shift+D, Alt+Shift+D) open there. A plain new tab
      # (Ctrl+Shift+T, the + button) always uses the profile's directory.
      # Reported once at startup too: a shell that never cds would otherwise
      # report nothing, and its duplicates would fall back to ~.
      # wslpath by its full path: WSL puts it in /bin, which a Plasma
      # session's PATH doesn't have.
      if test -n "$WT_SESSION"
          function __wt_store_cwd --on-variable PWD
              printf "\e]9;9;%s\e\\" (/bin/wslpath -w "$PWD")
          end
          __wt_store_cwd
      end
    '';

    # Ubuntu's "Informative" prompt: time, user@host, full path, failed
    # pipeline statuses, then the command on its own line.
    functions.fish_prompt = {
      description = "Informative prompt";
      body = ''
        set -l last_pipestatus $pipestatus
        set -lx __fish_last_status $status # Export for __fish_print_pipestatus.

        if functions -q fish_is_root_user; and fish_is_root_user
            printf '%s@%s %s%s%s# ' $USER (prompt_hostname) (set -q fish_color_cwd_root
                                                             and set_color $fish_color_cwd_root
                                                             or set_color $fish_color_cwd) \
                (prompt_pwd) (set_color normal)
        else
            set -l status_color (set_color $fish_color_status)
            set -l statusb_color (set_color --bold $fish_color_status)
            set -l pipestatus_string (__fish_print_pipestatus "[" "]" "|" "$status_color" "$statusb_color" $last_pipestatus)

            printf '[%s] %s%s@%s %s%s %s%s%s \n> ' (date "+%H:%M:%S") (set_color brblue) \
                $USER (prompt_hostname) (set_color $fish_color_cwd) $PWD $pipestatus_string \
                (set_color normal)
        end
      '';
    };
  };
}
