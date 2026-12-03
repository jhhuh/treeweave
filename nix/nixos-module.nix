self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.treeweave;
  common = import ./common.nix { inherit lib pkgs self; };
in {
  options.services.treeweave = common.options;

  config = lib.mkIf cfg.enable {
    # A fixed user, not DynamicUser: Git refuses to fetch from local repositories
    # owned by another user, so local aliases need an owner or group to share.
    users.users.treeweave = { isSystemUser = true; group = "treeweave"; };
    users.groups.treeweave = { };

    systemd.services.treeweave = {
      description = "Treeweave Git composition daemon";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        ExecStart = common.execStart cfg [ "--cache" "/var/cache/treeweave" ];
        User = "treeweave";
        Group = "treeweave";
        CacheDirectory = "treeweave";
        CacheDirectoryMode = "0700";
        EnvironmentFile = lib.mkIf (cfg.environmentFile != null) cfg.environmentFile;
        Restart = "on-failure";
        # The daemon only writes its cache and talks to Git remotes and forge APIs.
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        RestrictNamespaces = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
      };
    };
  };
}
