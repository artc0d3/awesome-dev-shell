# Developer workflow tools: version control, version management, and utilities.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.ads.dev-tools;
  lazygitConfig = config.lib.file.mkOutOfStoreSymlink "${config.ads.dotfilesRoot}/configs/lazygit/config.yml";

  # Pinned Rust toolchain. The channel's default `rustc`/`cargo` is older (1.95 on
  # nixos-26.05), but tools installed with `cargo install` (e.g. worktrunk) often require
  # a recent compiler. cargo and rustc are taken from the same set so they stay in sync.
  # Bump the suffix when a newer `rustPackages_1_XX` lands in the channel.
  rust = pkgs.rustPackages_1_98;
in
{
  options.ads.dev-tools = {
    enable = lib.mkEnableOption "Developer workflow tools";
  };

  config = lib.mkIf cfg.enable {
    home.packages = with pkgs; [
      # Rust toolchain, mainly for `cargo install`-ing CLI tools that nixpkgs lacks or
      # lags on. Binaries land in ~/.cargo/bin (added to PATH below). cargo needs rustc
      # to build anything, and a C linker (`cc`) to link it, hence stdenv.cc.
      rust.cargo
      rust.rustc
      stdenv.cc
      cloc
      dos2unix
      gh
      mise
      nixfmt
      posting
      # Pulled from nixpkgs-unstable (see the overlay in flake.nix): tuicr is only
      # packaged on the fast-moving channel. Bump with `nix flake update nixpkgs-unstable`.
      unstable.tuicr
      uv
      wget
    ];

    # Set up a global Node.js toolchain via mise.
    #
    # This is imperative rather than declarative because mise manages its own tool installs
    # outside the Nix store; running it here just seeds the initial state on a fresh machine.
    home.activation.setupNodeToolchain = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      export PATH="${pkgs.mise}/bin:$PATH"
      run mise use --global nodejs@26
    '';

    home.sessionPath = [ "$HOME/.cargo/bin" ];

    # Install worktrunk (`wt`, a Git worktree manager) via cargo.
    #
    # Imperative on purpose: nixpkgs' worktrunk lags upstream by many releases, and the
    # tool moves fast. Installed only when missing, so activation stays offline and quick
    # on subsequent switches; upgrade with `cargo install worktrunk`. A failed build
    # (e.g. no network) is reported but does not abort the rest of the activation.
    home.activation.installWorktrunk = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      if [ ! -x "${config.home.homeDirectory}/.cargo/bin/wt" ]; then
        export PATH="${
          lib.makeBinPath [
            rust.cargo
            rust.rustc
            pkgs.stdenv.cc
            pkgs.git
          ]
        }:$PATH"
        run cargo install --locked worktrunk \
          || echo "Warning: 'cargo install worktrunk' failed; run it manually later." >&2
      fi
    '';

    # Put ~/.cargo/bin on PATH in .zshrc as well. home.sessionPath (above) only lands in
    # hm-session-vars.sh, which is sourced once per login session and guarded against
    # re-sourcing, so shells inheriting an older environment (e.g. tmux started before
    # a switch) would miss it. Skipped if already present, to avoid duplicate entries.
    #
    # Worktrunk's shell integration follows, which lets `wt switch` change the shell's
    # working directory. Guarded because wt is installed by the activation step above,
    # not by Nix; it relies on the PATH entry, so it must come after it.
    programs.zsh.initContent = ''
      [[ ":$PATH:" == *":$HOME/.cargo/bin:"* ]] || export PATH="$HOME/.cargo/bin:$PATH"
      command -v wt >/dev/null && eval "$(wt config shell init zsh)"
    '';

    # Linked out-of-store (to the repo working tree) so it can be edited live and
    # committed without a redeploy. See modules/dotfiles.nix.
    xdg.configFile."tuicr/config.toml".source =
      config.lib.file.mkOutOfStoreSymlink "${config.ads.dotfilesRoot}/configs/tuicr/config.toml";

    # Lazygit config, linked out-of-store like tuicr's above. (The lazygit package
    # itself comes with neovim.nix, which uses it for Snacks.lazygit.)
    #
    # Only the file is linked, not the directory: lazygit writes its own state.yml
    # next to it, which does not belong in the repo.
    #
    # On macOS, lazygit reads ~/Library/Application Support/lazygit, not
    # ~/.config/lazygit, unless XDG_CONFIG_HOME is set (which this setup doesn't).
    # Linking to the native location avoids exporting XDG_CONFIG_HOME, which would
    # move the config of every other XDG-aware tool on the Mac as well.
    home.file."Library/Application Support/lazygit/config.yml" = lib.mkIf pkgs.stdenv.isDarwin {
      source = lazygitConfig;
    };
    xdg.configFile."lazygit/config.yml" = lib.mkIf (!pkgs.stdenv.isDarwin) {
      source = lazygitConfig;
    };

    # Seed an empty, user-editable ~/.gitconfig on install if one does not exist.
    #
    # Home Manager renders ~/.config/git/config as an immutable Nix-store symlink.
    # If ~/.gitconfig doesn't exist, `git config` commands try to modify ~/.config/git/config which
    # fails, because of immutability. Creating .gitconfig allows user to provide their local config.
    home.activation.seedGitConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      if [ ! -e "${config.home.homeDirectory}/.gitconfig" ]; then
        run touch "${config.home.homeDirectory}/.gitconfig"
      fi
    '';

    programs.git = {
      enable = true;
      signing = {
        # SSH-based commit signing; the private key is served by the ssh-agent
        # (see modules/ssh.nix). Expects the private signing key at ~/.ssh/signing-key
        # (public half ~/.ssh/signing-key.pub).
        format = "ssh";
        key = "~/.ssh/signing-key.pub";
        signByDefault = true;
      };
      settings = {
        # The file itself is not managed here — populate ~/.config/git/allowed_signers manually with `<email> <contents of
        # signing-key.pub>` to enable local verification. Until then, verification reports "no signature could be checked", but signing itself is unaffected.
        gpg.ssh.allowedSignersFile = "${config.home.homeDirectory}/.config/git/allowed_signers";

        # Record conflict resolutions and replay them when the same conflict
        # comes up again, e.g. when rebasing a branch onto main repeatedly.
        # Replayed resolutions are left unstaged for review.
        rerere.enabled = true;

        # Rebase local commits onto the remote on `git pull` instead of
        # creating merge commits. Only unpushed commits are rewritten.
        pull.rebase = true;

        # Stash uncommitted changes before a rebase and restore them after,
        # so `git pull` (see above) and rebases work on a dirty tree.
        rebase.autoStash = true;

        # Let a plain `git push` create the upstream branch on first push,
        # instead of failing until `git push -u origin <branch>` is used.
        push.autoSetupRemote = true;

        # Diff by unique lines first, which keeps hunks aligned with the code's
        # structure (e.g. a whole added function rather than a moved `}`).
        diff.algorithm = "histogram";

        # Show the common ancestor in conflict markers, with lines both sides
        # changed identically moved out of the conflict. Requires git >= 2.35.
        merge.conflictStyle = "zdiff3";
      };
    };
  };
}
