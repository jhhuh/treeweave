{ pkgs, self, home-manager }:
pkgs.testers.runNixOSTest {
  name = "treeweave-home-manager-module";
  nodes.machine = { pkgs, ... }: {
    imports = [ home-manager.nixosModules.home-manager ];
    # Lingering starts alice's user manager at boot, without a login.
    users.users.alice = { isNormalUser = true; linger = true; };
    home-manager.users.alice = {
      imports = [ self.homeModules.default ];
      home.stateVersion = "26.05";
      services.treeweave = { enable = true; repos.fixture = "/home/alice/fixture"; };
    };
    environment.systemPackages = [ pkgs.git pkgs.curl pkgs.gnutar pkgs.gzip ];
  };
  testScript = ''
    machine.wait_for_unit("home-manager-alice.service")
    machine.wait_for_unit("treeweave.service", "alice")
    machine.wait_for_open_port(7419)
    machine.succeed(
      "runuser -u alice -- sh -c 'cd ~ && git init -q -b main fixture && cd fixture && "
      "echo world > hello && git add hello && "
      "git -c user.name=T -c user.email=t@example.org commit -qm hello'"
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/health | grep -x ok")
    machine.succeed(
      "curl -fsS http://127.0.0.1:7419/v1/repo/fixture/base/main/source.tar.gz"
      " | tar xzO source/hello | grep -x world"
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/docs | grep -q 'Treeweave HTTP API'")
    machine.succeed("test -d /home/alice/.cache/treeweave/snapshots")
  '';
}
