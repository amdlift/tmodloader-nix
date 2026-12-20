# tmodloader-nix

A NixOS module for running any number of tModLoader dedicated servers side by side,
with declaratively defined mods.

## Quick start

```nix
{
  inputs.tmodloader-nix.url = "github:amdlift/tmodloader-nix";

  outputs = { nixpkgs, tmodloader-nix, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        tmodloader-nix.nixosModules.default
        {
          nixpkgs.config.allowUnfreePredicate =
            pkg: builtins.elem (nixpkgs.lib.getName pkg) [ "steamcmd" "steam-original" ];

          services.tmodloader = {
            enable = true;

            sharedMods = {
              calamity.workshopId = 2824688072;
              magicStorage.workshopId = 2563309347;
            };

            servers.main = {
              enable = true;
              port = 7777;
              openFirewall = true;
              worldName = "Main";
              size = "large";
              difficulty = "expert";
              maxPlayers = 8;
              mods.calamityMusic.workshopId = 2824688266;
            };

            servers.vanilla = {
              enable = true;
              port = 7878;
              openFirewall = true;
              worldName = "Vanilla";
              excludeMods = [ "calamity" "magicStorage" ];
            };
          };
        }
      ];
    };
  };
}
```

`steamcmd` is unfree (`unfreeRedistributable`), so it needs an `allowUnfree` escape
hatch as shown. tModLoader itself is MIT and needs none.

## Mods

Mods are named attribute sets. Each entry sets exactly one of `workshopId` or `path`:

```nix
services.tmodloader.sharedMods = {
  calamity.workshopId = 2824688072;   # Steam Workshop
  myMod.path = ./MyMod.tmod;          # locally built
};
```

A server's effective mod set is **`sharedMods` ++ its own `mods`, minus
`excludeMods`**. Names are the merge key, so a server can override a shared entry by
redefining the same name.

Workshop mods are downloaded once into a shared cache at
`/var/lib/tmodloader/workshop` — never once per server. Each server then gets its own
`Mods/` directory built as a symlink farm, rebuilt from scratch on every start, so the
declared set is authoritative: remove a mod from your config and both the symlink and
its `enabled.json` entry disappear.

For each Workshop mod the module picks the newest build that is **not newer than** the
tModLoader version this flake packages, and fails with the mod's name if no such build
exists. That turns "mod built for a future tModLoader" into a legible error instead of
an opaque mod-load crash.

### What is not declarative

Steam Workshop only ever serves the *latest* build of an item, and exposes no API to
request an older one. The mod **set** is fully declarative; mod **versions** cannot be.
If you need a frozen version, build the `.tmod` yourself and use `path`.

## Services

Per server `<name>`:

| Unit | Purpose |
| --- | --- |
| `tmodloader-mods.service` | Shared, downloads every declared Workshop mod |
| `tmodloader-<name>-prepare.service` | Builds `Mods/`, `enabled.json`, `serverconfig.txt` |
| `tmodloader-<name>.service` | The server itself, inside tmux |
| `tmodloader-<name>-backup.service` | World backup (opt in) |

The server **wants** (not requires) the mod sync, so a Steam outage degrades to
yesterday's mods rather than a server that will not boot. It **requires** its own
prepare unit, which is local and should never fail silently.

Both prepare and sync are ordinary units you can run and read logs from on their own:

```console
$ systemctl start tmodloader-mods.service
$ journalctl -u tmodloader-main-prepare.service
```

## Console

Every server gets a console script on `PATH`, which must be run as root:

```console
$ sudo tmodloader-main-console
```

tmux refuses any client whose uid differs from the server's, whatever the socket
permissions are, so attaching means becoming the `tmodloader` user — which the script
does for you via `runuser`. There is no group-based shortcut; granting one would be
equivalent to handing out a shell as the service user, since an attached tmux client
can open new windows.

Detach with `Ctrl-b d`. Do **not** type `exit` — that shuts the server down. Use
`systemctl stop tmodloader-main` instead, which sends `exit` and waits for the world to
finish saving (up to 300 s) rather than killing it mid-write.

## Worlds

Servers always start unattended: the module passes `-world` and `-autocreate`, so the
world is generated on first boot and loaded unchanged afterwards. There is no
interactive world-selection prompt to get stuck on.

**World generation options apply at creation only.** Once the `.wld` exists, changing
`size`, `seed` or `difficulty` has no effect — Terraria will not regenerate a world
that already exists. Delete the world file, or pick a new `worldName`, to apply them.

## Passwords

There is deliberately no plaintext `password` option. The Nix store and
`/proc/<pid>/cmdline` are both world-readable, so a password set that way would be
visible to every local user. Use `passwordFile`, which is read at start time into a
`0600` `serverconfig.txt` in the server's state directory:

```nix
services.tmodloader.servers.main.passwordFile = config.age.secrets.tmodloader.path;
```

## Auto-updates

```nix
services.tmodloader.autoUpdate = {
  enable = true;
  onCalendar = "daily";   # randomized by up to 1h
};
```

Mods only load at startup, so an update that lands while the server is running is inert
until the next restart. The timer deliberately does **not** restart servers — that would
disconnect players mid-session. Restart when it suits you.

## Backups

```nix
services.tmodloader.servers.main.backup = {
  enable = true;
  onCalendar = "hourly";
  retention = 24;
};
```

Issues `save` on the console, waits, then archives `Worlds/` to
`/var/lib/tmodloader/servers/main/backups/`, keeping the newest `retention` archives.

## Layout

```
/var/lib/tmodloader/
├── workshop/                 shared steamcmd cache
└── servers/<name>/
    ├── Mods/                 symlink farm + enabled.json
    ├── Worlds/
    ├── backups/
    └── serverconfig.txt      generated, 0600
/var/log/tmodloader/<name>/   bind-mounted over the package's tModLoader-Logs
/run/tmodloader-<name>/tmux.sock
```

tModLoader writes its logs next to `tModLoader.dll` and offers no flag to move them.
Rather than symlinking that into a shared `/tmp`, each service bind-mounts its own
directory over the store path, so two servers can never interleave their logs.

## Testing

```console
$ nix flake check
```

Boots one VM with two live servers on different ports plus a third used to assert mod
resolution, and checks: both units active, both worlds created, ports listening, logs
and console sockets distinct, `excludeMods` honoured, the symlink farm rebuilt and
pruned, group-based console access, and a clean `systemctl stop`.

The VM sandbox has no network, so the test stubs Workshop and uses local `path` mods.
Note that a configuration using only `path` mods pulls in no unfree packages at all;
`steamcmd` is only referenced when at least one `workshopId` is declared.

**Verify the steamcmd path once by hand** on a real machine — that is the one claim the
test structurally cannot make.

## Updating tModLoader

```console
$ nix-shell -p nix-update --run 'nix-update --flake tmodloader-server'
```

## Credits

The tmux console and the general shape of a multi-instance Terraria service come from
[`nix-tmodloader`](https://github.com/andOrlando/nix-tmodloader) and the
[nixpkgs `terraria` module](https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/services/games/terraria.nix).
