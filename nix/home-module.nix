self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.treeweave;
  common = import ./common.nix { inherit lib pkgs self; };
in {
  options.services.treeweave = common.options;

  config = lib.mkIf cfg.enable {
    assertions = [ (lib.hm.assertions.assertPlatform "services.treeweave" pkgs lib.platforms.linux) ];

    # Without --cache, the daemon uses $XDG_CACHE_HOME/treeweave.
    systemd.user.services.treeweave = {
      Unit.Description = "Treeweave Git composition daemon";
      Service = {
        ExecStart = common.execStart cfg [ ];
        Restart = "on-failure";
      } // lib.optionalAttrs (cfg.environmentFile != null) {
        EnvironmentFile = toString cfg.environmentFile;
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
