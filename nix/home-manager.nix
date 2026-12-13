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

    systemd = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable;
        defaultText = lib.literalExpression "config.programs.saturn.enable";
        description = "Whether to start the Saturn Pleamar Shell automatically via a systemd user service on login.";
      };
    };

    extraPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "with pkgs; [ hypridle hyprlock wlopm ]";
      description = ''
        Optional extra packages installed alongside Saturn. Settings → Power writes a config for
        `hypridle` or `swayidle` (whichever is on PATH) that locks with `hyprlock` and turns screens
        off with `wlopm` when they are installed; the idle daemon itself must be run by you, with
        those programs on its PATH. Power profiles need `services.power-profiles-daemon` on NixOS.
      '';
    };
  };

  config = lib.mkIf (cfg.enable || cfg.pleamar.enable || cfg.pinboard.enable || cfg.saturnctl.enable || cfg.clipboard.enable || cfg.wallpaper.enable) {
    home.packages =
      lib.optional cfg.enable cfg.package
      ++ lib.optional cfg.pleamar.enable cfg.pleamar.package
      ++ lib.optional cfg.pinboard.enable cfg.pinboard.package
      ++ lib.optional cfg.saturnctl.enable cfg.saturnctl.package
      ++ lib.optional cfg.wallpaper.enable cfg.wallpaper.package
      ++ cfg.extraPackages;

    systemd.user.services = lib.mkMerge [
      (lib.mkIf cfg.saturnctl.enable {
        saturnctl = {
          Unit = {
            Description = "Saturn compositor control daemon (saturnctl)";
            PartOf = [ "graphical-session.target" ];
            After = [ "graphical-session.target" ];
          };
          Service = {
            ExecStart = "${lib.getExe cfg.saturnctl.package} daemon";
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
            ExecStart = lib.getExe cfg.package;
            Restart = "on-failure";
            RestartSec = 2;
          };
          Install = {
            WantedBy = [ "graphical-session.target" ];
          };
        };
      })
    ];
  };
}
