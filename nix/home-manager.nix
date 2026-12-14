self:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.programs.saturn;
  system = pkgs.stdenv.hostPlatform.system;
  flakePkgs = self.packages.${system};

  # Home Manager services that already draw a wallpaper; running awww-daemon
  # next to one of them would fight over the background.
  otherWallpaperService = lib.any (name: config.services.${name}.enable or false) [
    "awww"
    "hyprpaper"
    "wpaperd"
    "random-background"
    "linux-wallpaperengine"
  ];

  # Dev mode: run Saturn from a checkout instead of the store.
  dev = cfg.devCheckout != null;

  # A package built from this flake takes a devCheckout through override.
  devOverride =
    name: pkg:
    if !dev then
      pkg
    else if pkg ? override then
      pkg.override { inherit (cfg) devCheckout; }
    else
      throw "programs.saturn.devCheckout: programs.saturn.${name} has no override; use this flake's package";

  shellPackage = devOverride "package" cfg.package;
  pinboardPackage = devOverride "pinboard.package" cfg.pinboard.package;

  devSaturnctlBin = "${cfg.devCheckout}/saturnctl/build/saturnctl";

  # In dev mode, the saturnctl built in the checkout, else the installed one
  # (until `make` has run there). Used by the service and on your PATH.
  saturnctlPackage =
    if dev then
      pkgs.writeShellScriptBin "saturnctl" ''
        if [ -x ${lib.escapeShellArg devSaturnctlBin} ]; then
          exec ${lib.escapeShellArg devSaturnctlBin} "$@"
        fi
        exec ${lib.getExe cfg.saturnctl.package} "$@"
      ''
    else
      cfg.saturnctl.package;
in
{
  options.programs.saturn = {
    enable = lib.mkEnableOption "Saturn desktop shell";

    package = lib.mkOption {
      type = lib.types.package;
      default = flakePkgs.saturn-shell;
      defaultText = lib.literalExpression "saturn.packages.\${system}.saturn-shell";
      description = "The Saturn Pleamar Shell package to install.";
    };

    pleamar = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable;
        defaultText = lib.literalExpression "config.programs.saturn.enable";
        description = "Whether to install the Pleamar runtime package.";
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = flakePkgs.pleamar;
        defaultText = lib.literalExpression "saturn.packages.\${system}.pleamar";
        description = "The Pleamar package to install.";
      };
    };

    pinboard = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable;
        defaultText = lib.literalExpression "config.programs.saturn.enable";
        description = "Whether to install the Pinboard reference board app.";
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = flakePkgs.pinboard;
        defaultText = lib.literalExpression "saturn.packages.\${system}.pinboard";
        description = "The Pinboard package to install.";
      };
    };

    saturnctl = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable;
        defaultText = lib.literalExpression "config.programs.saturn.enable";
        description = "Whether to install saturnctl and start its systemd user daemon on login.";
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = flakePkgs.saturnctl;
        defaultText = lib.literalExpression "saturn.packages.\${system}.saturnctl";
        description = "The saturnctl daemon and CLI package to install.";
      };
    };

    clipboard = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable && !(config.services.cliphist.enable or false);
        defaultText = lib.literalExpression "config.programs.saturn.enable && !config.services.cliphist.enable";
        description = ''
          Whether to record the clipboard history for the Toolbar's clipboard tool, with a
          systemd user service (`saturn-clipboard.service`) running `wl-paste --watch cliphist store`.
          Off by default when Home Manager's own `services.cliphist` already records it.
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.cliphist;
        defaultText = lib.literalExpression "pkgs.cliphist";
        description = "The cliphist package the clipboard service stores copies with.";
      };

      wl-clipboard = lib.mkOption {
        type = lib.types.package;
        default = pkgs.wl-clipboard;
        defaultText = lib.literalExpression "pkgs.wl-clipboard";
        description = "The wl-clipboard package whose `wl-paste` watches the clipboard.";
      };
    };

    wallpaper = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable && !otherWallpaperService;
        defaultText = lib.literalExpression "config.programs.saturn.enable && no other Home Manager wallpaper service (awww, hyprpaper, wpaperd, random-background, linux-wallpaperengine) is enabled";
        description = ''
          Whether to run `awww-daemon` with a systemd user service (`saturn-wallpaper.service`), so the
          wallpaper set in Settings is drawn from login. Without it, Settings starts the daemon the
          first time it sets a wallpaper. Also installs `awww`, so the client matches the daemon.
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = cfg.package.awww or pkgs.awww;
        defaultText = lib.literalExpression "config.programs.saturn.package.awww or pkgs.awww";
        description = "The awww package to run `awww-daemon` from; by default the one the Shell bundles.";
      };

      extraArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "--no-cache" ];
        description = "Arguments given to `awww-daemon`; see `awww-daemon --help`.";
      };
    };

    devCheckout = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/.*");
      default = null;
      example = "/home/you/src/Saturn";
      description = ''
        Dev mode: an absolute path to a Saturn checkout (a string, never copied into the store).
        `saturn-shell`, `saturn-settings`, `saturn-snap` and `pinboard` then run the scenes from it,
        so edits apply live, with the same programs on PATH as the packaged Shell. saturnctl (the
        service and the CLI) runs `saturnctl/build/saturnctl` from it once built there (`make` in
        `saturnctl/`), and the service restarts whenever that file changes. Point it at a symlink
        to switch worktrees without a rebuild.
      '';
    };

    systemd = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable;
        defaultText = lib.literalExpression "config.programs.saturn.enable";
        description = "Whether to start the Saturn Pleamar Shell automatically via a systemd user service on login.";
      };
    };

    terminal = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "kitty";
      description = ''
        The terminal the Launcher opens apps that run in a terminal with (htop, nvim…), through
        `xdg-terminal-exec`: a desktop entry's id, with or without `.desktop`. Written to
        `xdg-terminals.list`. Left null, `xdg-terminal-exec` picks one of the installed terminals
        by itself.
      '';
    };

    extraPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "with pkgs; [ hypridle hyprlock wlopm ]";
      description = ''
        Optional extra packages installed alongside Saturn. Settings → Power writes a config for
        `hypridle` or `swayidle` (whichever is on PATH) that locks with the first of `hyprlock`,
        `swaylock` or `gtklock` installed (with none, it locks nothing, and Settings says so) and
        turns screens off with `wlopm` when it is installed; the idle daemon itself must be run by
        you, with those programs on its PATH. Power profiles need `services.power-profiles-daemon` on NixOS.
      '';
    };
  };

  config = lib.mkIf (cfg.enable || cfg.pleamar.enable || cfg.pinboard.enable || cfg.saturnctl.enable || cfg.clipboard.enable || cfg.wallpaper.enable) {
    home.packages =
      lib.optional cfg.enable shellPackage
      ++ lib.optional cfg.pleamar.enable cfg.pleamar.package
      ++ lib.optional cfg.pinboard.enable pinboardPackage
      ++ lib.optional cfg.saturnctl.enable saturnctlPackage
      ++ lib.optional cfg.wallpaper.enable cfg.wallpaper.package
      ++ lib.optionals cfg.enable (cfg.package.fonts or [ ])
      ++ cfg.extraPackages;

    # So the fonts above are found outside the Shell's own wrappers too.
    fonts.fontconfig.enable = lib.mkIf cfg.enable (lib.mkDefault true);

    xdg.configFile."xdg-terminals.list" = lib.mkIf (cfg.enable && cfg.terminal != null) {
      text = (if lib.hasSuffix ".desktop" cfg.terminal then cfg.terminal else "${cfg.terminal}.desktop") + "\n";
    };

    systemd.user.services = lib.mkMerge [
      (lib.mkIf cfg.saturnctl.enable {
        saturnctl = {
          Unit = {
            Description = "Saturn compositor control daemon (saturnctl)";
            PartOf = [ "graphical-session.target" ];
            After = [ "graphical-session.target" ];
          };
          Service = {
            ExecStart = "${lib.getExe saturnctlPackage} daemon";
            Restart = "on-failure";
            RestartSec = 2;
          };
          Install = {
            WantedBy = [ "graphical-session.target" ];
          };
        };
      })

      (lib.mkIf cfg.clipboard.enable {
        saturn-clipboard = {
          Unit = {
            Description = "Saturn clipboard history recorder (wl-paste --watch cliphist store)";
            PartOf = [ "graphical-session.target" ];
            After = [ "graphical-session.target" ];
          };
          Service = {
            ExecStart = "${lib.getExe' cfg.clipboard.wl-clipboard "wl-paste"} --watch ${lib.getExe cfg.clipboard.package} store";
            Restart = "on-failure";
            RestartSec = 2;
          };
          Install = {
            WantedBy = [ "graphical-session.target" ];
          };
        };
      })

      (lib.mkIf cfg.wallpaper.enable {
        saturn-wallpaper = {
          Unit = {
            Description = "Saturn wallpaper daemon (awww-daemon)";
            ConditionEnvironment = "WAYLAND_DISPLAY";
            PartOf = [ "graphical-session.target" ];
            After = [ "graphical-session.target" ];
          };
          Service = {
            ExecStart = lib.escapeShellArgs ([ (lib.getExe' cfg.wallpaper.package "awww-daemon") ] ++ cfg.wallpaper.extraArgs);
            Restart = "on-failure";
            RestartSec = 2;
          };
          Install = {
            WantedBy = [ "graphical-session.target" ];
          };
        };
      })

      (lib.mkIf (dev && cfg.saturnctl.enable) {
        saturnctl-dev-restart = {
          Unit.Description = "Restart saturnctl after a rebuild in the Saturn checkout";
          Service = {
            Type = "oneshot";
            ExecStart = "${config.systemd.user.systemctlPath} --user try-restart saturnctl.service";
          };
        };
      })

      (lib.mkIf (cfg.enable && cfg.systemd.enable) {
        saturn-shell = {
          Unit = {
            Description = "Saturn Pleamar Desktop Shell";
            PartOf = [ "graphical-session.target" ];
            After =
              [ "graphical-session.target" ]
              ++ lib.optional cfg.saturnctl.enable "saturnctl.service";
            Wants = lib.optional cfg.saturnctl.enable "saturnctl.service";
          };
          Service = {
            ExecStart = lib.getExe shellPackage;
            Restart = "on-failure";
            RestartSec = 2;
          };
          Install = {
            WantedBy = [ "graphical-session.target" ];
          };
        };
      })
    ];

    # Dev mode: restart the Daemon when `make` rebuilds it in the checkout.
    systemd.user.paths = lib.mkIf (dev && cfg.saturnctl.enable) {
      saturnctl-dev = {
        Unit.Description = "Restart saturnctl when it is rebuilt in the Saturn checkout";
        Path = {
          PathChanged = devSaturnctlBin;
          Unit = "saturnctl-dev-restart.service";
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };
    };
  };
}
