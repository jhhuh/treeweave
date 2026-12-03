{ pkgs, self }:
pkgs.testers.runNixOSTest {
  name = "treeweave-nixos-module";
  nodes.machine = { pkgs, ... }: {
    imports = [ self.nixosModules.default ];
    services.treeweave = {
      enable = true;
      repos.fixture = "/srv/fixture";
      repos.shared = "/srv/shared";
    };
    environment.systemPackages = [ pkgs.git pkgs.curl pkgs.gnutar pkgs.gzip ];
  };
  testScript = ''
    machine.wait_for_unit("treeweave.service")
    machine.wait_for_open_port(7419)
    # The first fixture belongs to the service user.
    machine.succeed(
      "install -d -o treeweave -g treeweave /srv/fixture",
      "cd /srv/fixture && runuser -u treeweave -- sh -c '"
      "git init -q -b main . && echo world > hello && git add hello && "
      "git -c user.name=T -c user.email=t@example.org commit -qm hello'",
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/health | grep -x ok")
    machine.succeed(
      "curl -fsS http://127.0.0.1:7419/v1/repo/fixture/base/main/source.tar.gz"
      " | tar xzO source/hello | grep -x world"
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/docs | grep -q 'Treeweave HTTP API'")
    # A world-readable repository owned by another user (root) is served too.
    machine.succeed(
      "mkdir /srv/shared && cd /srv/shared && git init -q -b main . && "
      "echo shared > hello && git add hello && "
      "git -c user.name=T -c user.email=t@example.org commit -qm hello && chmod -R a+rX /srv/shared",
      "curl -fsS http://127.0.0.1:7419/v1/repo/shared/base/main/source.tar.gz"
      " | tar xzO source/hello | grep -x shared",
    )
    machine.succeed("test -d /var/cache/treeweave/snapshots")
    machine.succeed("test \"$(stat -c %U /var/cache/treeweave)\" = treeweave")
  '';
}
