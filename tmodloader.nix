{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    attrValues
    concatMapStringsSep
    concatStringsSep
    count
    escapeShellArg
    filter
    filterAttrs
    flatten
    getExe
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    nameValuePair
    optional
    optionalString
    removeAttrs
    types
    unique
    ;

  cfg = config.services.tmodloader;

  workshopAppId = "1281930";

  workshopDir = "${cfg.dataDir}/workshop";
  steamHome = "${cfg.dataDir}/.steam-home";
  serverDir = name: "${cfg.dataDir}/servers/${name}";
  serverLogDir = name: "${cfg.logDir}/${name}";
  socketPath = name: "/run/tmodloader-${name}/tmux.sock";

  sizeIds = {
    small = 1;
    medium = 2;
    large = 3;
  };
  difficultyIds = {
    normal = 0;
    expert = 1;
    master = 2;
    journey = 3;
  };

  enabledServers = filterAttrs (_: conf: conf.enable) cfg.servers;

  # tModLoader takes a mod's internal name from its .tmod filename, but copying a
  # local mod into the store prefixes the basename with the store hash.
  tmodFileName =
    path:
    let
      base = baseNameOf (toString path);
      stripped = builtins.match "[a-z0-9]{32}-(.*)" base;
    in
    if stripped == null then base else builtins.head stripped;

  # sharedMods applies to every server; a server's own `mods` are concatenated on
  # top (same name overrides), and `excludeMods` is applied last.
  effectiveMods = conf: removeAttrs (cfg.sharedMods // conf.mods) conf.excludeMods;

  workshopIdsOf =
    conf: filter (id: id != null) (mapAttrsToList (_: m: m.workshopId) (effectiveMods conf));

  allWorkshopIds = unique (flatten (map workshopIdsOf (attrValues enabledServers)));

  modType = types.submodule {
    options = {
      workshopId = mkOption {
        type = types.nullOr types.ints.unsigned;
        default = null;
        example = 2824688072;
        description = ''
          Steam Workshop item ID, downloaded with anonymous `steamcmd`.

          Workshop serves only the latest build of a mod, so mod *versions* cannot
          be pinned declaratively. Exactly one of {option}`workshopId` or
          {option}`path` must be set.
        '';
      };

      path = mkOption {
        type = types.nullOr types.path;
        default = null;
        example = lib.literalExpression "./MyMod.tmod";
        description = ''
          Path to a locally built `.tmod` file, for mods that are not on Workshop.
          Exactly one of {option}`workshopId` or {option}`path` must be set.
        '';
      };
    };
  };

  modSyncScript = pkgs.writeShellApplication {
    name = "tmodloader-mods-sync";
    # steamcmd is unfree; only depend on it when Workshop mods are actually
    # declared, so a path-only configuration needs no allowUnfree.
    runtimeInputs = [ pkgs.coreutils ] ++ optional (allWorkshopIds != [ ]) pkgs.steamcmd;
    text = ''
      install -d -m 0750 ${escapeShellArg workshopDir}

      ${
        if allWorkshopIds == [ ] then
          ''
            echo "No Workshop mods are declared; nothing to download."
          ''
        else
          ''
            steamcmd \
              +force_install_dir ${escapeShellArg workshopDir} \
              +login anonymous \
              ${
                concatMapStringsSep " \\\n    " (
                  id: "+workshop_download_item ${workshopAppId} ${toString id}"
                ) allWorkshopIds
              } \
              +quit
          ''
      }
    '';
  };

  mkPrepareScript =
    name: conf:
    let
      dir = serverDir name;
      mods = effectiveMods conf;
      sizeId = sizeIds.${conf.size};
      difficultyId = difficultyIds.${conf.difficulty};

      configFile = pkgs.writeText "tmodloader-${name}-serverconfig.txt" (
        concatStringsSep "\n" (
          [
            "world=${dir}/Worlds/${conf.worldName}.wld"
            "worldpath=${dir}/Worlds"
            "worldname=${conf.worldName}"
            "autocreate=${toString sizeId}"
            "difficulty=${toString difficultyId}"
            "maxplayers=${toString conf.maxPlayers}"
            "port=${toString conf.port}"
            "secure=${if conf.secure then "1" else "0"}"
            "upnp=${if conf.upnp then "1" else "0"}"
          ]
          ++ optional (conf.seed != null) "seed=${conf.seed}"
          ++ optional (conf.motd != null) "motd=${conf.motd}"
          ++ optional (conf.language != null) "language=${conf.language}"
          ++ optional (conf.npcstream != null) "npcstream=${toString conf.npcstream}"
          ++ optional (conf.banlist != null) "banlist=${toString conf.banlist}"
          ++ optional (conf.extraConfig != "") conf.extraConfig
          ++ [ "" ]
        )
      );

      linkCommands = mapAttrsToList (
        modName: mod:
        if mod.workshopId != null then
          "resolve_workshop ${escapeShellArg modName} ${toString mod.workshopId}"
        else
          "link_tmod ${escapeShellArg modName} ${escapeShellArg (toString mod.path)} ${escapeShellArg (tmodFileName mod.path)}"
      ) mods;
    in
    pkgs.writeShellApplication {
      name = "tmodloader-${name}-prepare";
      runtimeInputs = with pkgs; [
        coreutils
        findutils
        gnugrep
        jq
      ];
      text = ''
        tmlVersion=${escapeShellArg conf.package.version}
        serverDir=${escapeShellArg dir}
        modsDir="$serverDir/Mods"

        install -d -m 0750 "$serverDir" "$serverDir/Worlds"

        # Rebuilt from scratch every start so that the declared mod set is
        # authoritative: anything no longer declared is simply not linked.
        rm -rf "$modsDir"
        install -d -m 0750 "$modsDir"

        declare -a enabled=()

        link_tmod() {
          local declared="$1" tmod="$2" base="''${3:-}"
          [ -n "$base" ] || base=$(basename "$tmod")
          ln -sfn "$tmod" "$modsDir/$base"
          enabled+=("''${base%.tmod}")
          echo "mod '$declared' -> $base"
        }

        resolve_workshop() {
          local declared="$1" id="$2" root candidate best tmod available
          root=${escapeShellArg workshopDir}/steamapps/workshop/content/${workshopAppId}/$id

          if [ ! -d "$root" ]; then
            echo "mod '$declared' (workshop id $id) has not been downloaded to $root." >&2
            echo "Run 'systemctl start tmodloader-mods.service' and check its logs." >&2
            return 1
          fi

          # Workshop stores one subdirectory per tModLoader version. Pick the newest
          # build that is not newer than the tModLoader we actually ship, otherwise
          # the server fails at mod-load time with an opaque error.
          best=""
          while read -r candidate; do
            [ -n "$candidate" ] || continue
            if [ "$(printf '%s\n%s\n' "$candidate" "$tmlVersion" | sort -V | head -n1)" = "$candidate" ]; then
              best="$candidate"
            fi
          done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V)

          if [ -z "$best" ]; then
            available=$(find "$root" -mindepth 1 -maxdepth 1 -type d -printf '%f ' || true)
            echo "mod '$declared' (workshop id $id) has no build for tModLoader $tmlVersion or older." >&2
            echo "Builds available upstream: ''${available:-none}" >&2
            return 1
          fi

          tmod=$(find "$root/$best" -maxdepth 1 -type f -name '*.tmod' | head -n1)
          if [ -z "$tmod" ]; then
            echo "mod '$declared' (workshop id $id): no .tmod file found in $root/$best." >&2
            return 1
          fi

          link_tmod "$declared" "$tmod"
        }

        ${concatStringsSep "\n" linkCommands}

        # tModLoader reads and writes enabled.json inside -modpath, not the save directory.
        if [ ''${#enabled[@]} -eq 0 ]; then
          echo '[]' > "$modsDir/enabled.json"
        else
          printf '%s\n' "''${enabled[@]}" \
            | jq -R -s 'split("\n") | map(select(length > 0))' \
            > "$modsDir/enabled.json"
        fi

        # Written at runtime rather than kept in the store so that the password,
        # read from passwordFile below, never becomes world-readable.
        install -m 0600 ${configFile} "$serverDir/serverconfig.txt"
        ${optionalString (conf.passwordFile != null) ''
          printf 'password=%s\n' "$(head -n1 ${escapeShellArg (toString conf.passwordFile)})" \
            >> "$serverDir/serverconfig.txt"
        ''}
      '';
    };

  mkStopScript =
    name: _conf:
    pkgs.writeShellApplication {
      name = "tmodloader-${name}-stop";
      runtimeInputs = with pkgs; [
        coreutils
        tmux
      ];
      text = ''
        pid="''${1:-}"
        if [ -z "$pid" ] || [ ! -d "/proc/$pid" ]; then
          exit 0
        fi

        # A world is always loaded (-world is always passed), so the console is at
        # the command prompt and 'exit' triggers a clean save-and-shutdown.
        tmux -S ${escapeShellArg (socketPath name)} send-keys "exit" Enter || exit 0

        tail --pid="$pid" -f /dev/null
      '';
    };

  # tmux refuses clients whose uid differs from the server's, whatever the socket
  # mode, so attaching means becoming the service user -- which takes root.
  mkConsoleScript =
    name:
    let
      attach = "${getExe pkgs.tmux} -S ${socketPath name} attach";
    in
    pkgs.writeShellApplication {
      name = "tmodloader-${name}-console";
      runtimeInputs = with pkgs; [
        coreutils
        util-linux
      ];
      text = ''
        if [ "$(id -un)" = "tmodloader" ]; then
          exec ${attach}
        fi

        if [ "$(id -u)" -ne 0 ]; then
          echo "tmodloader-${name}-console must be run as root; try: sudo tmodloader-${name}-console" >&2
          exit 1
        fi

        exec runuser -u tmodloader -- ${attach}
      '';
    };

  mkBackupScript =
    name: conf:
    pkgs.writeShellApplication {
      name = "tmodloader-${name}-backup";
      runtimeInputs = with pkgs; [
        coreutils
        findutils
        gnutar
        gzip
        tmux
      ];
      text = ''
        dir=${escapeShellArg (serverDir name)}
        dest="$dir/backups"
        sock=${escapeShellArg (socketPath name)}

        install -d -m 0750 "$dest"

        if [ -S "$sock" ]; then
          tmux -S "$sock" send-keys "save" Enter || true
          sleep ${toString conf.backup.saveDelay}
        fi

        stamp=$(date --utc +%Y%m%dT%H%M%SZ)
        tar -czf "$dest/worlds-$stamp.tar.gz" -C "$dir" Worlds

        find "$dest" -maxdepth 1 -type f -name 'worlds-*.tar.gz' -printf '%T@ %p\n' \
          | sort -rn \
          | tail -n +${toString (conf.backup.retention + 1)} \
          | cut -d' ' -f2- \
          | xargs -r rm -f
      '';
    };

  serverOptions =
    { name, ... }:
    {
      options = {
        enable = mkEnableOption "this tModLoader server";

        autoStart = mkOption {
          type = types.bool;
          default = true;
          description = "Whether to start this server on boot.";
        };

        package = mkOption {
          type = types.package;
          default = cfg.package;
          defaultText = lib.literalExpression "config.services.tmodloader.package";
          description = "tModLoader server package to run for this server.";
        };

        port = mkOption {
          type = types.port;
          default = 7777;
          description = "TCP port this server listens on. Must be unique across servers.";
        };

        openFirewall = mkOption {
          type = types.bool;
          default = false;
          description = "Whether to open {option}`port` in the firewall. Terraria netplay is TCP only.";
        };

        mods = mkOption {
          type = types.attrsOf modType;
          default = { };
          example = lib.literalExpression "{ calamityMusic.workshopId = 2824688266; }";
          description = ''
            Mods for this server only, concatenated with
            {option}`services.tmodloader.sharedMods`. A name defined in both overrides
            the shared entry.
          '';
        };

        excludeMods = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "calamity" ];
          description = ''
            Names from {option}`services.tmodloader.sharedMods` to leave out of this
            server, applied after concatenation.
          '';
        };

        worldName = mkOption {
          type = types.str;
          default = name;
          description = ''
            Name of the world, also used as the `.wld` filename. The world is created
            on first start and loaded unchanged thereafter.
          '';
        };

        size = mkOption {
          type = types.enum [
            "small"
            "medium"
            "large"
          ];
          default = "medium";
          description = ''
            World size, applied at world creation only. Changing it later has no
            effect on an existing world.
          '';
        };

        difficulty = mkOption {
          type = types.enum [
            "normal"
            "expert"
            "master"
            "journey"
          ];
          default = "normal";
          description = ''
            World difficulty, applied at world creation only. Changing it later has no
            effect on an existing world.
          '';
        };

        seed = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            World seed, applied at world creation only. Changing it later has no effect
            on an existing world.
          '';
        };

        maxPlayers = mkOption {
          type = types.ints.between 1 255;
          default = 8;
          description = "Maximum number of simultaneous players.";
        };

        motd = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Message of the day shown to joining players.";
        };

        passwordFile = mkOption {
          type = types.nullOr types.path;
          default = null;
          example = "/run/secrets/tmodloader-main";
          description = ''
            File whose first line is the server password. There is deliberately no
            plaintext password option: the Nix store and `/proc/<pid>/cmdline` are both
            world-readable, so a password set that way would leak to every local user.
          '';
        };

        secure = mkOption {
          type = types.bool;
          default = true;
          description = "Enable additional cheat protection.";
        };

        upnp = mkOption {
          type = types.bool;
          default = false;
          description = "Attempt automatic port forwarding via UPnP.";
        };

        language = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "en-US";
          description = "Server language code.";
        };

        npcstream = mkOption {
          type = types.nullOr types.ints.unsigned;
          default = null;
          description = "Reduces enemy skipping at the cost of bandwidth; 0 disables.";
        };

        banlist = mkOption {
          type = types.nullOr types.path;
          default = null;
          description = "Path to the banlist file.";
        };

        steam = {
          enable = mkOption {
            type = types.bool;
            default = false;
            description = ''
              Enable Steam support so friends can join through the friends list.
              Disabled by default; a headless dedicated server does not need it.
            '';
          };

          lobby = mkOption {
            type = types.enum [
              "friends"
              "private"
            ];
            default = "friends";
            description = "Steam lobby visibility, when {option}`steam.enable` is set.";
          };
        };

        backup = {
          enable = mkEnableOption "periodic world backups for this server";

          onCalendar = mkOption {
            type = types.str;
            default = "hourly";
            description = "systemd `OnCalendar` expression for the backup timer.";
          };

          retention = mkOption {
            type = types.ints.positive;
            default = 24;
            description = "Number of backup archives to keep.";
          };

          saveDelay = mkOption {
            type = types.ints.unsigned;
            default = 15;
            description = ''
              Seconds to wait after issuing `save` on the console before archiving, so
              the world is fully written to disk.
            '';
          };
        };

        extraConfig = mkOption {
          type = types.lines;
          default = "";
          description = ''
            Extra lines appended verbatim to the generated `serverconfig.txt`, for
            options this module does not expose.
          '';
        };
      };
    };

  hardening = {
    NoNewPrivileges = true;
    PrivateDevices = true;
    PrivateTmp = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectSystem = "strict";
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
  };
in
{
  options.services.tmodloader = {
    enable = mkEnableOption "tModLoader dedicated servers";

    package = mkOption {
      type = types.package;
      default = pkgs.tmodloader-server;
      defaultText = lib.literalExpression "pkgs.tmodloader-server";
      description = "Default tModLoader server package for all servers.";
    };

    dataDir = mkOption {
      type = types.str;
      default = "/var/lib/tmodloader";
      description = "Directory holding the shared Workshop cache and per-server state.";
    };

    logDir = mkOption {
      type = types.str;
      default = "/var/log/tmodloader";
      description = ''
        Directory holding per-server tModLoader logs. tModLoader writes its logs next
        to its own install directory, so each server gets a writable bind mount from
        here over the read-only store path.
      '';
    };

    sharedMods = mkOption {
      type = types.attrsOf modType;
      default = { };
      example = lib.literalExpression ''
        {
          calamity.workshopId = 2824688072;
          magicStorage.workshopId = 2563309347;
          myMod.path = ./MyMod.tmod;
        }
      '';
      description = ''
        Mods enabled on every server, concatenated with each server's own
        {option}`mods` and filtered by its {option}`excludeMods`.
      '';
    };

    autoUpdate = {
      enable = mkEnableOption "a timer that re-downloads Workshop mods on a schedule";

      onCalendar = mkOption {
        type = types.str;
        default = "daily";
        description = "systemd `OnCalendar` expression for the mod update timer.";
      };

      randomizedDelaySec = mkOption {
        type = types.str;
        default = "1h";
        description = "Random delay added to each firing, so a fleet does not hit Steam at once.";
      };
    };

    servers = mkOption {
      type = types.attrsOf (types.submodule serverOptions);
      default = { };
      description = "tModLoader servers to run. Each gets its own world, port and state directory.";
    };
  };

  config = mkIf cfg.enable (
    let
      firewallPorts = mapAttrsToList (_: conf: conf.port) (
        filterAttrs (_: conf: conf.openFirewall) enabledServers
      );

      allPorts = mapAttrsToList (_: conf: conf.port) enabledServers;
      duplicatePorts = unique (filter (p: count (q: q == p) allPorts > 1) allPorts);

      allModSets = [ cfg.sharedMods ] ++ (mapAttrsToList (_: conf: conf.mods) cfg.servers);
      badMods = flatten (
        map (
          set:
          mapAttrsToList (modName: mod: { inherit modName mod; }) (
            filterAttrs (_: m: (m.workshopId == null) == (m.path == null)) set
          )
        ) allModSets
      );
    in
    {
      assertions = [
        {
          assertion = duplicatePorts == [ ];
          message =
            "services.tmodloader: port(s) ${concatMapStringsSep ", " toString duplicatePorts} "
            + "are used by more than one enabled server.";
        }
      ]
      ++ map (bad: {
        assertion = false;
        message =
          "services.tmodloader: mod '${bad.modName}' must set exactly one of " + "`workshopId` or `path`.";
      }) badMods;

      warnings = flatten (
        mapAttrsToList (
          name: conf:
          map
            (
              excluded:
              "services.tmodloader.servers.${name}.excludeMods: '${excluded}' is not defined in sharedMods or mods."
            )
            (filter (e: !(builtins.hasAttr e cfg.sharedMods || builtins.hasAttr e conf.mods)) conf.excludeMods)
        ) enabledServers
      );

      users.users.tmodloader = {
        description = "tModLoader server service user";
        group = "tmodloader";
        home = cfg.dataDir;
        isSystemUser = true;
      };
      users.groups.tmodloader = { };

      networking.firewall.allowedTCPPorts = firewallPorts;

      environment.systemPackages = mapAttrsToList (name: _conf: mkConsoleScript name) enabledServers;

      systemd.tmpfiles.rules = [
        "d ${cfg.dataDir} 0750 tmodloader tmodloader -"
        "d ${cfg.dataDir}/servers 0750 tmodloader tmodloader -"
        "d ${workshopDir} 0750 tmodloader tmodloader -"
        "d ${steamHome} 0700 tmodloader tmodloader -"
        "d ${cfg.logDir} 0750 tmodloader tmodloader -"
      ]
      ++ mapAttrsToList (
        name: _conf: "d ${serverLogDir name} 0750 tmodloader tmodloader -"
      ) enabledServers;

      systemd.services = mkMerge [
        {
          tmodloader-mods = {
            description = "Download tModLoader Workshop mods";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];

            serviceConfig = hardening // {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "tmodloader";
              Group = "tmodloader";
              WorkingDirectory = cfg.dataDir;
              Environment = [ "HOME=${steamHome}" ];
              # nixpkgs' steamcmd runs inside steam-run, an FHS environment built on
              # bubblewrap, which must create its own user and mount namespaces.
              # Leaving the usual RestrictNamespaces=true here fails every download
              # with "bwrap: No permissions to create a new namespace".
              RestrictNamespaces = false;
              ReadWritePaths = [ cfg.dataDir ];
              ExecStart = getExe modSyncScript;
            };
          };
        }

        (mapAttrs' (
          name: conf:
          nameValuePair "tmodloader-${name}-prepare" {
            description = "Prepare tModLoader server ${name}";
            after = [ "tmodloader-mods.service" ];
            wants = [ "tmodloader-mods.service" ];

            serviceConfig = hardening // {
              Type = "oneshot";
              RemainAfterExit = false;
              User = "tmodloader";
              Group = "tmodloader";
              UMask = "0027";
              WorkingDirectory = cfg.dataDir;
              ReadWritePaths = [ cfg.dataDir ];
              ExecStart = getExe (mkPrepareScript name conf);
            };
          }
        ) enabledServers)

        (mapAttrs' (
          name: conf:
          let
            dir = serverDir name;
            sock = socketPath name;
            tmuxCmd = "${getExe pkgs.tmux} -S ${sock}";

            # Wrapped in a script rather than inlined into ExecStart: otherwise
            # systemd's quote parser and tmux's would both have to agree on the
            # escaping of the inner command.
            runScript = pkgs.writeShellScript "tmodloader-${name}-run" (
              concatStringsSep " " (
                [
                  "exec"
                  (getExe conf.package)
                  "-config"
                  (escapeShellArg "${dir}/serverconfig.txt")
                  "-tmlsavedirectory"
                  (escapeShellArg dir)
                  "-modpath"
                  (escapeShellArg "${dir}/Mods")
                ]
                ++ (
                  if conf.steam.enable then
                    [
                      "-steam"
                      "-lobby"
                      conf.steam.lobby
                    ]
                  else
                    [ "-nosteam" ]
                )
              )
            );
          in
          nameValuePair "tmodloader-${name}" {
            description = "tModLoader server ${name}";
            wantedBy = optional conf.autoStart "multi-user.target";
            after = [
              "network.target"
              "tmodloader-mods.service"
              "tmodloader-${name}-prepare.service"
            ];
            wants = [ "tmodloader-mods.service" ];
            requires = [ "tmodloader-${name}-prepare.service" ];

            serviceConfig = hardening // {
              Type = "forking";
              GuessMainPID = true;
              User = "tmodloader";
              Group = "tmodloader";
              UMask = "0027";
              WorkingDirectory = dir;
              # tmux runs the session command through the login shell, and only
              # rejects the literal paths /sbin/nologin and /usr/sbin/nologin -- not
              # NixOS's /run/current-system/sw/bin/nologin. Without this the service
              # user's nologin shell silently eats the server on every start.
              Environment = [ "SHELL=${pkgs.bash}/bin/bash" ];
              RuntimeDirectory = "tmodloader-${name}";
              RuntimeDirectoryMode = "0750";
              ReadWritePaths = [
                cfg.dataDir
                cfg.logDir
              ];
              # tModLoader writes tModLoader-Logs/ next to tModLoader.dll, which lives
              # in the read-only store and would otherwise be shared between servers.
              BindPaths = [
                "${serverLogDir name}:${conf.package}/share/tmodloader/tModLoader-Logs"
              ];
              ExecStart = "${tmuxCmd} new-session -d -s tmodloader-${name} ${runScript}";
              ExecStop = "${getExe (mkStopScript name conf)} $MAINPID";
              TimeoutStopSec = 300;
              Restart = "on-failure";
              RestartSec = 10;
            };
          }
        ) enabledServers)

        (mapAttrs' (
          name: conf:
          nameValuePair "tmodloader-${name}-backup" {
            description = "Back up tModLoader server ${name} worlds";

            serviceConfig = hardening // {
              Type = "oneshot";
              User = "tmodloader";
              Group = "tmodloader";
              UMask = "0027";
              WorkingDirectory = serverDir name;
              ReadWritePaths = [ cfg.dataDir ];
              ExecStart = getExe (mkBackupScript name conf);
            };
          }
        ) (filterAttrs (_: conf: conf.backup.enable) enabledServers))
      ];

      systemd.timers = mkMerge [
        (mkIf cfg.autoUpdate.enable {
          tmodloader-mods = {
            description = "Periodically re-download tModLoader Workshop mods";
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = cfg.autoUpdate.onCalendar;
              RandomizedDelaySec = cfg.autoUpdate.randomizedDelaySec;
              Persistent = true;
            };
          };
        })

        (mapAttrs' (
          name: conf:
          nameValuePair "tmodloader-${name}-backup" {
            description = "Back up tModLoader server ${name} worlds";
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = conf.backup.onCalendar;
              RandomizedDelaySec = "5m";
              Persistent = true;
            };
          }
        ) (filterAttrs (_: conf: conf.backup.enable) enabledServers))
      ];
    }
  );
}
