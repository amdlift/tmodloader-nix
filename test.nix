{ pkgs, ... }:

let
  fakeMod = name: pkgs.writeText "${name}.tmod" "not a real mod; never loaded by a running server";
in
pkgs.testers.runNixOSTest {
  name = "tmodloader-multi-server";

  nodes.machine =
    { config, ... }:
    {
      imports = [ ./tmodloader.nix ];

      virtualisation.memorySize = 4096;
      virtualisation.diskSize = 4096;

      services.tmodloader = {
        enable = true;
        package = pkgs.callPackage ./package.nix { };

        # Applies to every server; alpha and beta opt out via excludeMods, which
        # keeps them loadable while still exercising the shared/exclude path.
        sharedMods.sharedFake.path = fakeMod "SharedFake";

        servers.alpha = {
          enable = true;
          port = 7777;
          worldName = "Alpha";
          size = "small";
          difficulty = "expert";
          maxPlayers = 4;
          excludeMods = [ "sharedFake" ];
        };

        servers.beta = {
          enable = true;
          port = 7878;
          worldName = "Beta";
          size = "small";
          maxPlayers = 2;
          excludeMods = [ "sharedFake" ];
        };

        # Never started: exists only so the mod symlink farm can be asserted without
        # feeding a fake .tmod to a real server.
        servers.gamma = {
          enable = true;
          autoStart = false;
          port = 7979;
          worldName = "Gamma";
          mods.ownFake.path = fakeMod "OwnFake";
        };
      };

      environment.systemPackages = with pkgs; [
        jq
        tmux
      ];

      users.users.operator.isNormalUser = true;
    };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("mod sync succeeds with no workshop mods declared"):
        machine.wait_for_unit("tmodloader-mods.service")

    with subtest("both servers start"):
        machine.wait_for_unit("tmodloader-alpha.service")
        machine.wait_for_unit("tmodloader-beta.service")

    with subtest("each server listens on its own port"):
        machine.wait_for_open_port(7777)
        machine.wait_for_open_port(7878)

    with subtest("each server generated its own world"):
        machine.wait_for_file("/var/lib/tmodloader/servers/alpha/Worlds/Alpha.wld")
        machine.wait_for_file("/var/lib/tmodloader/servers/beta/Worlds/Beta.wld")
        machine.fail("test -e /var/lib/tmodloader/servers/alpha/Worlds/Beta.wld")

    with subtest("generated serverconfig is private and per-server"):
        assert machine.succeed(
            "stat -c %a /var/lib/tmodloader/servers/alpha/serverconfig.txt"
        ).strip() == "600"
        machine.succeed("grep -x 'port=7777' /var/lib/tmodloader/servers/alpha/serverconfig.txt")
        machine.succeed("grep -x 'port=7878' /var/lib/tmodloader/servers/beta/serverconfig.txt")
        machine.succeed("grep -x 'difficulty=1' /var/lib/tmodloader/servers/alpha/serverconfig.txt")
        machine.succeed("grep -x 'difficulty=0' /var/lib/tmodloader/servers/beta/serverconfig.txt")

    with subtest("excludeMods removed the shared mod from the running servers"):
        for name in ("alpha", "beta"):
            assert machine.succeed(
                f"cat /var/lib/tmodloader/servers/{name}/Mods/enabled.json"
            ).strip() == "[]"
            machine.fail(f"ls /var/lib/tmodloader/servers/{name}/Mods/*.tmod")

    with subtest("logs are per-server and not shared"):
        machine.wait_for_file("/var/log/tmodloader/alpha/server.log")
        machine.wait_for_file("/var/log/tmodloader/beta/server.log")
        alpha_log = machine.succeed("readlink -f /var/log/tmodloader/alpha/server.log").strip()
        beta_log = machine.succeed("readlink -f /var/log/tmodloader/beta/server.log").strip()
        assert alpha_log != beta_log, "servers share a log file"

    with subtest("each server has its own console socket"):
        machine.succeed("test -S /run/tmodloader-alpha/tmux.sock")
        machine.succeed("test -S /run/tmodloader-beta/tmux.sock")

    with subtest("the console reaches each server's live session, and only as root"):
        tmux = machine.succeed(
            "grep -oE '/nix/store/[a-z0-9]+-tmux-[^/]*/bin/tmux' "
            "$(which tmodloader-alpha-console) | head -1"
        ).strip()
        for name in ("alpha", "beta"):
            machine.succeed(
                f"runuser -u tmodloader -- {tmux} -S /run/tmodloader-{name}/tmux.sock "
                f"has-session -t tmodloader-{name}"
            )
        machine.fail("su operator -c 'tmodloader-alpha-console'")

    with subtest("mod symlink farm concatenates shared and per-server mods"):
        machine.succeed("systemctl start tmodloader-gamma-prepare.service")
        names = machine.succeed(
            "jq -r '.[]' /var/lib/tmodloader/servers/gamma/Mods/enabled.json | sort"
        ).split()
        assert names == ["OwnFake", "SharedFake"], f"unexpected enabled mods: {names}"
        machine.succeed("test -L /var/lib/tmodloader/servers/gamma/Mods/SharedFake.tmod")
        machine.succeed("test -L /var/lib/tmodloader/servers/gamma/Mods/OwnFake.tmod")
        machine.fail("test -e /var/lib/tmodloader/servers/alpha/Mods/OwnFake.tmod")

    with subtest("the farm is rebuilt, dropping mods that are no longer declared"):
        machine.succeed("touch /var/lib/tmodloader/servers/gamma/Mods/Stale.tmod")
        machine.succeed("systemctl start tmodloader-gamma-prepare.service")
        machine.fail("test -e /var/lib/tmodloader/servers/gamma/Mods/Stale.tmod")

    with subtest("the mod-sync sandbox permits bubblewrap, as steamcmd requires"):
        # steamcmd itself needs network the VM does not have, so swap only the
        # command and keep every sandbox setting the module actually applies.
        assert machine.succeed(
            "systemctl show tmodloader-mods.service -p RestrictNamespaces --value"
        ).strip() in ("", "no")
        machine.succeed("mkdir -p /run/systemd/system/tmodloader-mods.service.d")
        machine.succeed(
            "printf '[Service]\\nExecStart=\\nExecStart=%s --dev-bind / / --unshare-user true\\n' "
            "${pkgs.bubblewrap}/bin/bwrap "
            "> /run/systemd/system/tmodloader-mods.service.d/probe.conf"
        )
        machine.succeed("systemctl daemon-reload")
        machine.succeed("systemctl restart tmodloader-mods.service")
        machine.succeed("rm -r /run/systemd/system/tmodloader-mods.service.d")
        machine.succeed("systemctl daemon-reload")

    with subtest("stopping saves the world and exits cleanly"):
        machine.succeed("systemctl stop tmodloader-alpha.service")
        assert machine.succeed(
            "systemctl show tmodloader-alpha.service -p Result --value"
        ).strip() == "success"
        machine.succeed("test -e /var/lib/tmodloader/servers/alpha/Worlds/Alpha.wld")
        machine.succeed("systemctl is-active tmodloader-beta.service")
  '';
}
