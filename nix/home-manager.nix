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
      example = lib.literalExpression "with pkgs; [ awww matugen ddcutil tesseract ]";
      description = "Optional extra packages installed alongside Saturn (e.g. wallpaper, dynamic color, OCR, or DDC tools).";
    };
  };

  config = lib.mkIf (cfg.enable || cfg.pleamar.enable || cfg.pinboard.enable || cfg.saturnctl.enable) {
    home.packages =
      lib.optional cfg.enable cfg.package
      ++ lib.optional cfg.pleamar.enable cfg.pleamar.package
      ++ lib.optional cfg.pinboard.enable cfg.pinboard.package
      ++ lib.optional cfg.saturnctl.enable cfg.saturnctl.package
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
