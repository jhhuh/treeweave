# Options and command line shared by the NixOS and home-manager modules.
{ lib, pkgs, self }:
{
  options = {
    enable = lib.mkEnableOption "the treeweave Git composition daemon";
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "treeweave.packages.\${system}.default";
      description = "The treeweave package to run.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 7419;
      description = "TCP port on 127.0.0.1.";
    };
    repos = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { upstream = "https://example.org/project.git"; };
      description = ''
        Repository aliases served as `/v1/repo/NAME/...`. Values are Git remote
        URLs or absolute paths that the service user can read.
      '';
    };
    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/treeweave.env";
      description = ''
        File with `TREEWEAVE_GITHUB_TOKEN=...` for authenticated GitHub API
        requests. Read by systemd at start; it stays out of the Nix store.
      '';
    };
  };

  # systemd expands % and $ inside ExecStart, even within quotes.
  execStart = cfg: extraArgs:
    let
      args = [ (lib.getExe cfg.package) "--port" (toString cfg.port) ] ++ extraArgs
        ++ lib.concatLists (lib.mapAttrsToList (name: url: [ "--repo" "${name}=${url}" ]) cfg.repos);
    in lib.concatMapStringsSep " " (a: lib.replaceStrings [ "%" "$" ] [ "%%" "$$" ] (builtins.toJSON a)) args;
}
