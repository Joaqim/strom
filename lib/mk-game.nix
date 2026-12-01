# mkGame: compose a strom game from typed wrapperModules.
#
# Returns the evaluated wrapperModule; build derivation is
# `<game>.outputs.wrapper`. Mods/overrides via `.apply { ... }` or
# `.extend { ... }`.
#
# Composition (inside-out):
#   proton    : exe -> proton -> gamescope -> bwrap [FHS multilib + overlay]
#   native    : exe -> gamescope -> bwrap          [FHS + overlay]
#   custom    : exe -> gamescope -> bwrap          [FHS + overlay]
#   retroarch : rom -> retroarch -> bwrap
#   pcsx2     : iso -> pcsx2 -> bwrap
#   dolphin   : iso -> dolphin -> bwrap
#
# Single outer bwrap call handles FHS at /usr (strom-fhs.nix). The
# read-write overlay over the nix-store game data is mounted with patched
# fuse-overlayfs (kernel --overlay can't make 0555 store lowers writable
# in this single-uid userns) INSIDE the bwrap namespace by the inner
# script, so it auto-vanishes with the namespace on teardown. No nested
# buildFHSEnv.
{
  lib,
  pkgs,
  wrappers,
  fetchIpfs,
}:

gameSpec:

let
  inherit (lib) mkOption types;
  wlib = wrappers.lib;

  # Patched fuse-overlayfs (squash_to_uid + copy-up mode-OR) for the
  # read-write game overlay, mounted INSIDE the bwrap namespace by the
  # inner script below so it auto-vanishes with the namespace on any
  # teardown (no host mount/daemon to leak). Both binaries are referenced
  # by store path (reachable inside via the /nix ro-bind); fusermount3 is
  # the PLAIN store helper (NOT the host setuid /run/wrappers one): inside
  # the userns the caller holds CAP_SYS_ADMIN, so the unprivileged
  # mount(2) the helper performs is permitted without setuid.
  fuseOverlayfs = pkgs.callPackage ../pkgs/fuse-overlayfs.nix { inherit pkgs; };
  fusermount3Bin = "${pkgs.fuse3}/bin/fusermount3";

  # submoduleWith over the wrapper-base modules plus a raw wrapper
  # source. `extraDefaults` is a module that sets strom-specific
  # universals — it merges per-key (unlike mkOption.default, which
  # gets replaced once anything touches the submodule).
  wrapperType =
    src: extraDefaults:
    types.submoduleWith {
      specialArgs = { inherit wlib fetchIpfs; };
      modules = [
        wlib.modules.wrapper
        wlib.modules.meta
        src
        { config.pkgs = pkgs; }
        extraDefaults
      ];
    };

  gameModule =
    {
      config,
      options,
      lib,
      ...
    }:
    let
      cfg = config;
      # The whole GL stack (vulkan, GBM, classic/EGL dri) from this
      # flake's own mesa, pointed at inside the sandbox by the inner
      # script below. The sandbox ro-binds the host /run/opengl-driver,
      # and the host's mesa can be built against a newer glibc than the
      # FHS one — then every host driver library fails to load against
      # /usr/lib/libm.so.6 and each loader degrades in turn: gamescope
      # and DXVK see zero vulkan physical devices, Xwayland's glamor
      # can't create a gbm device and falls back to software, and the
      # frame stays black without a crash. Referencing the flake's mesa
      # keeps every loader on the one driver build that matches the FHS
      # glibc, whatever the host has installed. The mesa store paths
      # are absolute, so drivers load whether or not mesa is an
      # fhsTargetPkg. Drivers outside this set (asahi, dzn, nvidia
      # proprietary) keep coming from the host /run/opengl-driver
      # entries the inner script appends, and a host-provided value
      # for the same variables still overrides the whole default.
      mesa64 = pkgs.mesa;
      mesa32 = pkgs.pkgsi686Linux.mesa;
      vulkanIcdDrivers = [
        "intel"
        "intel_hasvk"
        "nouveau"
        "radeon"
        "virtio"
        "lvp"
      ];
      vulkanDriverFiles =
        let
          icds = mesa: arch: map (d: "${mesa}/share/vulkan/icd.d/${d}_icd.${arch}.json") vulkanIcdDrivers;
        in
        # 32-bit jsons ride along only for multilib runtimes (proton's
        # 32-bit winevulkan); the loader filters jsons by library_arch.
        lib.concatStringsSep ":" (
          icds mesa64 "x86_64" ++ lib.optionals cfg.bwrap.fhsMultilib (icds mesa32 "i686")
        );
      glDriverPaths = lib.concatStringsSep ":" (
        [ "${mesa64}/lib/dri" ] ++ lib.optionals cfg.bwrap.fhsMultilib [ "${mesa32}/lib/dri" ]
      );
      # No quotes here: wrapPackage's escapeShellArgWithEnv adds its
      # own, and literal quotes leak into the filename wine sees.
      overlayExe =
        if lib.hasPrefix "/" cfg.executable then cfg.executable else "$STROM_OVERLAY/${cfg.executable}";

      # Out-of-store mode (dataArchive): the game's bytes never enter a
      # derivation. The materialized dir is named by the archive
      # sha256's first 12 hex chars -- deterministic, so relaunches and
      # re-materialization converge on the same path -- and preHook
      # fills it from the attested sources before bwrap starts (see
      # lib/data-materializer.sh). The inner script expands the
      # $STROM_GAMEDIR literal in its lowerdir exactly as it already
      # does for upperdir/workdir.
      dataDirName = lib.substring 0 12 cfg.dataArchive.sha256;
      # The base lower every other layer sits above. Forcing this also
      # forces the src/dataArchive exclusivity check, so a game that
      # sets both (or neither) fails with one clear error at wrapper
      # evaluation instead of a deep one from the store machinery.
      # Forced through baseLower so a misuse fails on every runtime, not
      # only where the proton wrapper (the sole consumer) is evaluated.
      registryLocationsChecked =
        let
          bad = builtins.filter (
            k:
            builtins.match "[ -~]+" k == null
            || lib.hasPrefix "\\" k
            || lib.hasSuffix "\\" k
            || lib.hasPrefix "HKEY_" (lib.toUpper k)
            || lib.hasPrefix "HKCU" (lib.toUpper k)
          ) cfg.registryLocations;
        in
        if cfg.registryLocations != [ ] && cfg.runtime != "proton" then
          throw "strom: ${cfg.name}: registryLocations requires runtime = \"proton\""
        else if bad != [ ] then
          throw "strom: ${cfg.name}: registryLocations entries must be printable-ASCII HKCU-relative paths without a hive prefix or edge backslash: ${builtins.toJSON bad}"
        else
          cfg.registryLocations;
      baseLower = builtins.seq registryLocationsChecked (
        if cfg.dataArchive != null then
          lib.throwIfNot (cfg.src == null && cfg.buildScript == "")
            "strom: ${cfg.name}: dataArchive is mutually exclusive with src and buildScript: an out-of-store game's bytes never enter a derivation, so set dataArchive alone"
            "$STROM_GAMEDIR/.strom-data/${dataDirName}"
        else
          "${cfg._gameData}"
      );
      # Host-side path to the base game data for preHook fragments
      # (copyGlobs): the store path for a built game, the materialized
      # state-dir path for a dataArchive game.
      baseDataRef =
        if cfg.dataArchive != null then "$STROM_GAMEDIR/.strom-data/${dataDirName}" else "${cfg._gameData}";

      # Schema for the launcher's per-game customize view, published as
      # `passthru.settingsSchema` on the wrapper derivation (the couch
      # launcher bakes it into its manifest at build time).
      #
      # Nothing is declared for this. Every `bool` and `enum` option a GAME's
      # own recipe declares becomes a row: the label comes from the option
      # name, the help line from the first paragraph of `description`, the
      # values from the type and the shipped value from `default`. So a row
      # cannot drift from what the game accepts, and adding a knob to a recipe
      # is all it takes to put it on screen.
      #
      # "the game's own" is decided by WHERE the option was declared, not by a
      # name list: `enableGamescope` and `runtime` are bool/enum too, and
      # neither is a player's choice (nor is any future framework option), so
      # anything declared under this lib or in the wrapper base modules is
      # dropped. An option with no recorded position is dropped as well, so the
      # filter fails closed.
      userOptions =
        let
          frameworkDirs = [
            (toString ./.)
            (toString wrappers)
          ];
          fromFramework =
            pos: pos.file != null && lib.any (dir: lib.hasPrefix dir (toString pos.file)) frameworkDirs;
          declaredByGame =
            opt:
            let
              positions = opt.declarationPositions or [ ];
            in
            positions != [ ] && !(lib.any fromFramework positions);
        in
        lib.filterAttrs (
          _: opt:
          lib.isAttrs opt
          && opt._type or null == "option"
          && !(opt.internal or false)
          && lib.elem (opt.type.name or "") [
            "bool"
            "enum"
          ]
          && declaredByGame opt
        ) options;

      # Which declared mod layers the current option values ask for. The
      # desktop mounts exactly these; Android publishes all of them and
      # resolves the same predicate on the phone, so the two agree by
      # construction rather than by both being maintained.
      #
      # Option values are normalised the way the manifest carries them: a
      # bool is "true"/"false", not Nix's toString of a bool ("1"/"").
      layerValue = v: if builtins.isBool v then lib.boolToString v else toString v;
      layerSelected =
        l:
        layerValue (cfg.${l.key} or null) == l.value
        && (l.requires == null || layerValue (cfg.${l.requires.key} or null) == l.requires.value);
      selectedLayers = builtins.filter layerSelected cfg.modLayers;

      settingsSchema =
        let
          # "fieldBackgrounds" -> "Field backgrounds".
          prettify =
            key:
            let
              spaced = lib.concatMapStrings (
                c: if c == lib.toUpper c && c != lib.toLower c then " ${lib.toLower c}" else c
              ) (lib.stringToCharacters key);
            in
            lib.toUpper (lib.substring 0 1 spaced) + lib.substring 1 (-1) spaced;

          # First paragraph of the option's description, unwrapped onto one
          # line. The rest is usually provenance and reasoning aimed at whoever
          # reads default.nix, not at someone holding a pad.
          summarize =
            text:
            lib.concatStringsSep " " (
              lib.filter (w: w != "") (
                lib.splitString " " (lib.replaceStrings [ "\n" ] [ " " ] (lib.head (lib.splitString "\n\n" text)))
              )
            );

          entry =
            key: opt:
            {
              inherit key;
              label = prettify key;
              help = summarize (opt.description or "");
              default = cfg.${key};
              kind = opt.type.name;
            }
            // lib.optionalAttrs (opt.type.name == "enum") {
              choices = map toString opt.type.functor.payload.values;
            };
        in
        lib.mapAttrsToList entry userOptions;

      # pcsx2, dolphin, and azahar force QT_QPA_PLATFORM=xcb (see their
      # runtime branches in config), so the game attaches to gamescope's
      # nested Xwayland and has no display to run on without it.
      # Retroarch is exempt -- direct to the host compositor it only
      # loses gamescope's fit-scaled upscaling. Reached only from the
      # no-gamescope entrypoint arms, so the gamescope wrapper of these
      # runtimes still evaluates cleanly.
      noGamescopeUnsupported =
        runtime: name:
        throw "strom: ${name}: runtime \"${runtime}\" requires gamescope (its Qt UI forces QT_QPA_PLATFORM=xcb and runs on the nested Xwayland; without gamescope there is no X server to attach to); enableGamescope = false (the .no-gamescope passthru) is not supported for this game";
    in
    {
      _class = "wrapper";

      options = {
        name = mkOption {
          type = types.str;
          description = "Game name (used for \$STROM_STATE_HOME/<name>, default ~/.strom/<name>).";
        };
        src = mkOption {
          type = types.nullOr types.package;
          default = null;
          description = ''
            The game data source, materialized in the nix store: a
            pinned tree or bundle (`fetchIpfs`), an archive a
            `buildScript` unpacks, or any derivation. Null exactly when
            `dataArchive` carries the game instead; setting both is an
            evaluation error (see `dataArchive`).
          '';
        };
        dataArchive = mkOption {
          type = types.nullOr (
            types.submodule {
              options = {
                cid = mkOption {
                  type = types.str;
                  description = ''
                    Content ID of the curated archive on the local kubo
                    gateway. Public gateways are never consulted for
                    these bytes.
                  '';
                };
                sha256 = mkOption {
                  type = types.strMatching "[0-9a-f]{64}";
                  description = ''
                    Lower-case hex sha256 of the curated archive,
                    verified host-side before any extraction. Its first
                    12 hex chars name the materialized state dir, so
                    the path is stable across relaunches and
                    re-materialization.
                  '';
                };
                size = mkOption {
                  type = types.ints.positive;
                  description = ''
                    Archive size in bytes. Advisory: a loud preflight
                    warning when the state filesystem holds less than
                    size + 20 percent free, never a launch refusal.
                  '';
                };
                fileName = mkOption {
                  type = types.str;
                  description = ''
                    Name of the curated archive under $STROM_ARCHIVES
                    (default /var/lib/steam/game-archives), the
                    first-resolution source.
                  '';
                };
                rootFolder = mkOption {
                  type = types.str;
                  description = ''
                    The archive's single root folder, stripped on
                    extraction so the materialized dir holds its
                    contents at the top level and `executable` stays a
                    path from the game root.
                  '';
                };
              };
            }
          );
          default = null;
          description = ''
            Out-of-store game data: the flake records attestable
            metadata only, and the wrapper materializes the archive
            into $STROM_GAMEDIR/.strom-data/<sha256-prefix> at launch
            (static archive dir first, then the local kubo gateway;
            sha256 verified before extraction; see
            lib/data-materializer.sh). The wrapper's store closure then
            holds only free software and no cache can serve the game
            bytes. Mutually exclusive with `src` and `buildScript`.
            The trade, stated plainly: nix no longer verifies the game
            tree -- the archive hash is the trust boundary, checked at
            materialization time, and first launch pays the extraction
            cost. One archive per game today; the submodule shape keeps
            a list expressible later without migrating recipes.
          '';
        };
        runtime = mkOption {
          type = types.enum [
            "proton"
            "native"
            "custom"
            "retroarch"
            "pcsx2"
            "dolphin"
            "azahar"
          ];
          default = "custom";
        };
        enableGamescope = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether the entrypoint runs the game nested inside gamescope.
            Every game wrapper additionally exposes a `no-gamescope` passthru
            built with this set to false, which renders directly to the host
            display (still bwrap-sandboxed + proton'd) — run it with
            `nix run .#<game>.no-gamescope`.
          '';
        };
        steamBridge = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Bind a host Steam install into the sandbox so the game's
            steamclient chain talks to the real client instead of the ABI
            stub (see pkgs/steamclient-stub). Binds `$HOME/.local/share/Steam`
            read-only and `$HOME/.steam` read-write via bind-try, so hosts
            without Steam fall back to the stub unchanged.
            proton.preHook then leaves an already-present
            `$HOME/.steam/sdk{32,64}/steamclient.so` alone instead of
            overwriting it with the stub.
            Needed by online-fix style activation that requires a live
            Steam entitlement (FakeAppId Spacewar) via steamclient IPC.
            Costs isolation: the Steam install tree becomes visible to the
            game.
          '';
        };
        executable = mkOption {
          type = types.str;
          default = "";
          description = "Path inside the overlay (or absolute) to launch.";
        };
        executableArgs = mkOption {
          type = types.listOf types.str;
          default = [ ];
        };
        buildScript = mkOption {
          type = types.lines;
          default = "";
        };
        nativeBuildInputs = mkOption {
          type = types.listOf types.package;
          default = [ ];
        };
        preRun = mkOption {
          type = types.lines;
          default = "";
        };
        runScript = mkOption {
          type = types.nullOr types.lines;
          default = null;
        };
        saveLocations = mkOption {
          type = types.listOf types.str;
          description = ''
            Paths under drive_c/users/steamuser/ that get relocated to
            $STROM_STATE_HOME/<name>/ (default ~/.strom/<name>/) so prefix
            wipes don't take user progress.
            Required for runtime = "proton"; set to [ ] only if the
            engine writes saves next to its binary (those persist via
            the overlay upper).
          '';
          default =
            if cfg.runtime == "proton" then
              throw "strom: ${cfg.name}: saveLocations must be set explicitly for runtime = \"proton\" (set to [ ] only if the engine writes saves next to its binary in the overlay; see AGENTS.md \"Save preservation\")"
            else
              [ ];
          defaultText = lib.literalMD ''
            `[ ]` for non-proton runtimes; throws for `runtime = "proton"`
            unless set explicitly.
          '';
        };
        registryLocations = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "Software\\Matthew Brown\\Hexcells" ];
          description = ''
            HKCU registry keys, written relative to HKEY_CURRENT_USER with
            single backslashes as in regedit ("Software\Vendor\Game"),
            whose sections in the prefix's user.reg survive prefix wipes
            (Unity PlayerPrefs and other registry-held settings and
            saves, which `saveLocations` cannot relocate). Each key covers
            its subkeys. runtime = "proton" only.

            The sections are kept in
            $STROM_STATE_HOME/<name>/registry-locations.reg. At launch,
            before proton starts, a key present in user.reg refreshes the
            saved copy (the prefix is live state and wins) and a key
            absent from user.reg, as after a wipe, is restored from the
            saved copy. After the game exits and wineserver has written
            user.reg, the saved copy is refreshed again; a killed session
            skips that step and is caught by the next launch's refresh.
            Edits are plain file edits of user.reg, never `wine reg`.
            Keys must be printable ASCII (wine writes other characters as
            escapes this matcher does not decode).
          '';
        };
        copyGlobs = mkOption {
          type = types.listOf types.str;
          default = [ ];
        };
        targetPkgs = mkOption {
          type = types.functionTo (types.listOf types.package);
          default = _: [ ];
        };
        ipfsSources = mkOption {
          type = types.listOf types.package;
          default =
            if cfg.src == null then
              [ ]
            else
              [ cfg.src ] ++ lib.optionals (cfg.runtime == "pcsx2") [ cfg.pcsx2.bios ];
          defaultText = lib.literalMD ''
            `[ src ]` plus the PS2 BIOS for `runtime = pcsx2`; `[ ]`
            for `dataArchive` games, whose bytes are locally pinned and
            have no store source to publish.
          '';
        };

        # The game data: the overlay's lower layer, and the tree Android
        # fetches. A pinned tree (`fetchIpfs { directory = true; }`) or a
        # pinned bundle (`fetchIpfs { bundle = true; }`, the reproducible
        # tar.zst of that tree, fetched and extracted in one fixed-output
        # build) IS the game data, with no build in between: the desktop
        # and the phone fetch the same CID. A buildScript still turns an
        # archive into a tree for the game that has not been pinned as
        # one yet. A `dataArchive` game has no `_gameData` at all -- its
        # base lower is a state-dir literal materialized at launch -- so
        # forcing this option for one is a construction error.
        _gameData = mkOption {
          type = types.package;
          internal = true;
          default =
            if cfg.src == null then
              throw "strom: ${cfg.name}: no game data: pass either src (a store source) or dataArchive (an out-of-store archive materialized at launch)"
            else if cfg.buildScript == "" && ((cfg.src.directory or false) || (cfg.src.bundle or false)) then
              cfg.src
            else
              pkgs.runCommandLocal "${cfg.name}-data" { inherit (cfg) nativeBuildInputs src; } (
                if cfg.buildScript != "" then
                  cfg.buildScript
                else
                  ''
                    mkdir -p $out
                    if [ -d "$src" ]; then
                      cp -r "$src"/. $out/
                    else
                      cp "$src" "$out/${cfg.src.name or "src"}"
                    fi
                  ''
              );
        };

        bwrap = mkOption {
          type = wrapperType ./bwrap.nix {
            config = {
              binName = cfg.name;
              unshare-pid = true;
              die-with-parent = true;
              chdir = "/";
              # Don't bind host "/" as the root: bwrap's default root is
              # a writable tmpfs, which lets the FHS binds (/usr /bin /lib
              # /lib64 in strom-fhs.nix) mkdir their own mountpoints even
              # on hosts that lack a top-level /lib. A read-only --ro-bind
              # / / root could only bind onto pre-existing host dirs and so
              # aborted on hosts without /lib. We re-add just the host dirs
              # games need: /nix (store), /etc (resolv.conf, fonts, ssl,
              # machine-id) and /sys (DRM/Vulkan + wayland device probing —
              # without it radv can't enumerate and gamescope falls back to
              # llvmpipe). /tmp is bound RW below; /dev /proc via
              # dev-bind/proc.
              #
              # /run is deliberately NOT bound wholesale: the host /run
              # carries same-uid-reachable secrets and control sockets
              # (sway IPC = arbitrary host exec, gpg-agent/ssh-agent,
              # keyring/rbw agents, podman API, session dbus) that an
              # untrusted game binary must never see. Only the pieces
              # games need are allowlisted here; the nested gamescope's
              # private XDG_RUNTIME_DIR is pre-created on the host by
              # lib/bwrap.nix ($STROM_GS_DIR) and bound in so host
              # tooling can still reach the gamescope control socket.
              ro-bind = {
                "/nix" = "/nix";
                "/etc" = "/etc";
                "/sys" = "/sys";
                # PATH inside the sandbox references it (host tools).
                "/run/current-system" = "/run/current-system";
              };
              dev-bind."/dev" = "/dev";
              proc = [ "/proc" ];

              # FHS userspace at /usr — extended in proton's mkIf.
              fhsTargetPkgs = cfg.targetPkgs;

              # /tmp must come before --tmpfs /tmp/.X11-unix.
              bind = {
                "/tmp" = "/tmp";
                "$STROM_GS_DIR" = "$STROM_GS_DIR";
              };
              # FHS /var/run -> /run (the curated sandbox view, NOT host
              # /run). libpulse's built-in fallback to /var/run/pulse/native
              # is how clients find the system-wide pipewire-pulse socket
              # when $XDG_RUNTIME_DIR/pulse has none; without it pulse
              # clients (e.g. RetroArch audio) go silent.
              symlink."/var/run" = "/run";
              # The host /tmp/.X11-unix is root-owned, so the sandbox
              # user can't write a new socket there. Tmpfs the dir,
              # then ro-bind-try numbered host sockets on top.
              tmpfs = [ "/tmp/.X11-unix" ];
              chmod."/tmp/.X11-unix" = "1777";
              # bind-try (post-tmpfs): paths inside a tmpfs'd parent.
              # Proton tmpfs's $HOME, so STROM_* must land here.
              bind-try = {
                "$STROM_GAMEDIR" = "$STROM_GAMEDIR";
                "$STROM_COMPATDATA" = "$STROM_COMPATDATA";
                "$STROM_CACHEDIR" = "$STROM_CACHEDIR";
                # Per-game umu/protonfixes cache. umu-protonfixes' logger
                # appends to $XDG_CACHE_HOME/umu-protonfixes/protonfixes_test.log
                # (XDG_CACHE_HOME unset -> $HOME/.cache) on every launch
                # (including the PROTONFIXES_DISABLE=1 "unit test" skip path);
                # a single shared host dir means concurrent Proton games race
                # on that file. Bind a private per-game source onto the shared
                # in-sandbox path so each game gets its own umu state, mirroring
                # the per-launch private XDG_RUNTIME_DIR in lib/gamescope.nix.
                "$HOME/.cache/umu" = "$STROM_CACHEDIR/umu";
                "$HOME/.cache/umu-protonfixes" = "$STROM_CACHEDIR/umu-protonfixes";
                "$HOME/.cache/wine" = "$HOME/.cache/wine";
                # Audio + display sockets, allowlisted individually. The
                # $STROM_BIND_* paths are computed by lib/bwrap.nix from the
                # host seat env (missing ones are skipped by bind-try).
                "/run/pipewire" = "/run/pipewire";
                "/run/pulse" = "/run/pulse";
                "$STROM_BIND_WAYLAND" = "$STROM_BIND_WAYLAND";
                "$STROM_BIND_WAYLAND_LOCK" = "$STROM_BIND_WAYLAND_LOCK";
                "$STROM_BIND_PIPEWIRE" = "$STROM_BIND_PIPEWIRE";
                "$STROM_BIND_PULSE" = "$STROM_BIND_PULSE";
              };
              ro-bind-try =
                lib.genAttrs (lib.genList (n: "/tmp/.X11-unix/X${toString n}") 10) (p: p)
                // {
                  "$HOME/.local/share/vulkan" = "$HOME/.local/share/vulkan";
                  # GPU userspace drivers; -32 only exists on multilib hosts.
                  "/run/opengl-driver" = "/run/opengl-driver";
                  "/run/opengl-driver-32" = "/run/opengl-driver-32";
                  # SDL enumerates input devices via /run/udev/data.
                  "/run/udev" = "/run/udev";
                  # On a systemd-resolved host /etc/resolv.conf is a symlink
                  # to /run/systemd/resolve/stub-resolv.conf, which the curated
                  # /run does not carry, so the sandbox has NO nameserver and
                  # every online game fails with ERR_NAME_NOT_RESOLVED
                  # (measured with Chromium in games/pokemon-showdown). That
                  # directory holds only the resolver's generated resolv.conf
                  # files and its varlink query socket -- no secret, no control
                  # surface -- and is absent on hosts without resolved.
                  "/run/systemd/resolve" = "/run/systemd/resolve";
                }
                # Host X auth cookie, no-gamescope builds only (source
                # resolved in preHook; skipped when the candidate is
                # missing, like the wayland socket).
                // (lib.optionalAttrs (!cfg.enableGamescope) {
                  "/tmp/.strom-xauthority" = "$STROM_XAUTH";
                });

              # /tmp/.strom-overlay (not /strom/overlay): /tmp is RW from
              # the earlier --bind /tmp /tmp, a known-writable mountpoint.
              # bwrap.nix creates this dir (--dir) inside the namespace; the
              # inner script (command, below) mounts fuse-overlayfs onto it
              # IN-NS so it auto-vanishes with the namespace on teardown.
              # Lowers are first = highest priority: the mod trees the
              # current options select, then the base game (a store path,
              # or the .strom-data literal for a dataArchive game -- see
              # baseLower). A recipe adds
              # unconditional lowers with `lib.mkBefore [...]` on this same
              # option; anything a player can toggle belongs in `modLayers`
              # instead, so Android offers exactly what the desktop mounts.
              overlay = {
                lowers = map toString (map (l: l.tree) selectedLayers) ++ [ baseLower ];
                upper = "$STROM_GAMEDIR/.strom-overlay/upper";
                work = "$STROM_GAMEDIR/.strom-overlay/work";
                dest = "/tmp/.strom-overlay";
              };

              preHook = ''
                STROM_STATE_HOME="''${STROM_STATE_HOME:-''${HOME:-.}/.strom}"
                STROM_GAMEDIR="$STROM_STATE_HOME/${cfg.name}"
                STROM_COMPATDATA="$STROM_STATE_HOME/.compatdata/${cfg.name}"
                STROM_CACHEDIR="''${HOME:-.}/.cache/strom/${cfg.name}"
                STROM_OVERLAY=/tmp/.strom-overlay
                export STROM_STATE_HOME STROM_GAMEDIR STROM_COMPATDATA STROM_CACHEDIR STROM_OVERLAY
                mkdir -p "$STROM_GAMEDIR" "$STROM_COMPATDATA" "$STROM_CACHEDIR" "$STROM_GAMEDIR/.strom-overlay/upper" \
                  ${lib.optionalString (cfg.runtime == "proton") ''
                    "$STROM_CACHEDIR/umu" "$STROM_CACHEDIR/umu-protonfixes" "$HOME/.cache/wine"
                  ''}

                ${lib.optionalString (cfg.dataArchive != null) ''
                  # Out-of-store mode: materialize the game archive into
                  # the state dir before bwrap starts, so the inner
                  # overlay mount (whose base lower is the .strom-data
                  # literal below) finds it present. The fragment blocks
                  # on a flock during first-time extraction and is a
                  # fast no-op once the final dir exists; it runs before
                  # the proton instance lock, which stays reserved for
                  # genuinely concurrent instances.
                  STROM_DATAMAT_NAME=${lib.escapeShellArg cfg.name}
                  STROM_DATAMAT_7ZZ=${pkgs._7zz}/bin/7zz
                  STROM_DATAMAT_CURL=${pkgs.curl}/bin/curl
                  STROM_DATAMAT_CID=${cfg.dataArchive.cid}
                  STROM_DATAMAT_SHA256=${cfg.dataArchive.sha256}
                  STROM_DATAMAT_SIZE=${toString cfg.dataArchive.size}
                  STROM_DATAMAT_FILENAME=${lib.escapeShellArg cfg.dataArchive.fileName}
                  STROM_DATAMAT_ROOTFOLDER=${lib.escapeShellArg cfg.dataArchive.rootFolder}
                  STROM_DATAMAT_DEST="$STROM_GAMEDIR/.strom-data/${dataDirName}"
                  ${builtins.readFile ./data-materializer.sh}
                ''}

                ${lib.optionalString (!cfg.enableGamescope) ''
                  # No-gamescope builds reach the HOST X server through the
                  # bound X sockets, but the curated /run hides its auth
                  # cookie (mutter keeps it at /run/user/$UID/.mutter-
                  # Xwaylandauth.*), so X11 clients arrive with no cookie.
                  # Candidate for the ro-bind-try below; bind-try skips a
                  # missing one, exactly like the wayland socket. Gamescope
                  # builds never see this: their internal Xwayland owns auth.
                  STROM_XAUTH="''${XAUTHORITY:-''${HOME:-.}/.Xauthority}"
                  export STROM_XAUTH
                ''}

                # Clear any stale n2n IP marker from a previous run so a launch
                # without $N2N_SUPERNODE can't report an old overlay IP. The
                # in-sandbox edge launcher rewrites it only if n2n actually
                # comes up this launch (see lib/n2n-edge-launcher.sh).
                rm -f "$STROM_GAMEDIR/.strom-n2n-ip"

                # fuse-overlayfs copy-up renames from workdir into upperdir,
                # which returns EXDEV across a mount boundary. bwrap binds each
                # STROM_* dir as its OWN mount, so work and upper MUST sit under
                # ONE bind ($STROM_GAMEDIR) as siblings -- separate binds
                # ($STROM_CACHEDIR vs $STROM_GAMEDIR) make every copy-up fail
                # with "Invalid cross-device link", so the engine can never
                # write a file next to its binary (black screen on save). The
                # upper here backs the overlay mounted at /tmp/.strom-overlay.
                # overlayfs creates the work/ subdir as mode 0000 (owned by our
                # uid but unreadable), so a plain `rm -rf` fails with EACCES on
                # relaunch. chmod ourselves in first.
                if [ -d "$STROM_GAMEDIR/.strom-overlay/work" ]; then
                  chmod -R u+rwX "$STROM_GAMEDIR/.strom-overlay/work" 2>/dev/null || true
                fi
                rm -rf "$STROM_GAMEDIR/.strom-overlay/work"
                mkdir -p "$STROM_GAMEDIR/.strom-overlay/work"

                ${lib.optionalString (cfg.runtime == "proton") ''
                  exec 9>"$STROM_CACHEDIR/.lock"
                  if ! flock -n 9; then
                    echo "${cfg.name}: another instance is already running" >&2
                    echo "if no instance is running, remove the stale lock:" >&2
                    echo "  rm $STROM_CACHEDIR/.lock" >&2
                    exit 1
                  fi
                ''}

                ${lib.optionalString (cfg.copyGlobs != [ ]) ''
                  # Materialize files Wine/Proton can't copy-up cleanly
                  # (mmap+MAP_PRIVATE writes break overlayfs copy-up).
                  # baseDataRef is the store tree, or the materialized
                  # .strom-data dir for a dataArchive game (its data is
                  # already host-side, but copy-up still needs a real
                  # copy for the mmap pattern).
                  ${lib.concatMapStringsSep "\n" (g: ''
                    if [ ! -e "$STROM_GAMEDIR/${g}" ] && [ -e "${baseDataRef}/${g}" ]; then
                      mkdir -p "$STROM_GAMEDIR/$(dirname "${g}")"
                      cp -r "${baseDataRef}/${g}" "$STROM_GAMEDIR/${g}"
                      chmod -R u+w "$STROM_GAMEDIR/${g}"
                    fi
                  '') cfg.copyGlobs}
                ''}

                # gamescope/Xwayland writes its PID into /tmp/.Xn-lock,
                # but ours run inside --unshare-pid so the namespaced
                # PIDs collide with every fresh ns. Check the abstract
                # X socket in /proc/net/unix (net ns is shared) and
                # delete stale locks.
                for __strom_xlock in /tmp/.X[0-9]*-lock; do
                  [ -e "$__strom_xlock" ] || continue
                  [ -O "$__strom_xlock" ] || continue
                  __strom_n=''${__strom_xlock#/tmp/.X}
                  __strom_n=''${__strom_n%-lock}
                  if ! grep -qF "@/tmp/.X11-unix/X$__strom_n" /proc/net/unix; then
                    rm -f "$__strom_xlock"
                  fi
                done

                ${lib.optionalString cfg.padToKb.enable ''
                  # Gamepad->keyboard remapper on the host (uinput is
                  # outside the sandbox; the synthesized /dev/input/
                  # eventN reaches inside via --dev-bind /dev /dev).
                  STROM_PAD_TO_KB_EVSIEVE=${lib.getExe cfg.padToKb.package}
                  STROM_PAD_TO_KB_DEVICE_GLOBS=${lib.escapeShellArg (lib.concatStringsSep " " cfg.padToKb.inputDevices)}
                  STROM_PAD_TO_KB_VIRTUAL_NAME=${lib.escapeShellArg cfg.padToKb.virtualName}
                  STROM_PAD_TO_KB_MAPPING_ARGS=(${lib.concatStringsSep " " (map lib.escapeShellArg cfg.padToKb.mappingArgs)})
                  export STROM_PAD_TO_KB_EVSIEVE STROM_PAD_TO_KB_DEVICE_GLOBS STROM_PAD_TO_KB_VIRTUAL_NAME
                  ${builtins.readFile ./pad-to-kb-launcher.sh}
                ''}
              '';
              # Inner script (inside bwrap): mount the RW overlay in-ns,
              # cd to it, shader cache, preRun, exec the runtime entrypoint.
              command = "${pkgs.writeShellScript "${cfg.name}-inner" ''
                set -euo pipefail

                # Mount the read-write game overlay INSIDE this namespace.
                # bwrap granted CAP_SYS_ADMIN over its own userns/mountns
                # (see lib/bwrap.nix --cap-add), so the unprivileged mount(2)
                # that fusermount3 performs is permitted. squash_to_uid
                # presents the 0555 root-owned nix-store lowers as
                # caller-owned + writable; the copy-up patch keeps copied-up
                # dirs writable, so the engine can create any file on demand.
                # Only written content lands in the upper ($STROM_GAMEDIR).
                # libfuse spawns fusermount3 by PATH lookup, so the plain
                # store fuse3 must be reachable -- prepend it (and set
                # FUSERMOUNT_PROG belt-and-suspenders). The daemon lives in
                # this pid-ns and dies with it on any teardown (SIGKILL
                # included), so nothing host-side can leak.
                export PATH="${pkgs.fuse3}/bin:''${PATH:-}"
                export FUSERMOUNT_PROG="${fusermount3Bin}"
                ${fuseOverlayfs}/bin/fuse-overlayfs \
                  -o "lowerdir=${lib.concatStringsSep ":" cfg.bwrap.overlay.lowers},upperdir=${cfg.bwrap.overlay.upper},workdir=${cfg.bwrap.overlay.work},squash_to_uid=$(id -u),squash_to_gid=$(id -g)" \
                  "$STROM_OVERLAY"
                if ! ${pkgs.util-linux}/bin/mountpoint -q "$STROM_OVERLAY"; then
                  echo "${cfg.name}: in-ns overlay mount at $STROM_OVERLAY failed" >&2
                  exit 1
                fi

                export GAMEDIR="$STROM_OVERLAY"
                cd "$GAMEDIR"

                GAMECACHE="''${HOME:-.}/.cache/strom/${cfg.name}/shadercache"
                mkdir -p "$GAMECACHE"
                export MESA_SHADER_CACHE_DIR="$GAMECACHE"
                export DXVK_STATE_CACHE_PATH="$GAMECACHE"

                # GL stack from the flake's mesa, then the host
                # /run/opengl-driver tree, so driver stacks that ship
                # only on the host (nvidia proprietary) stay
                # enumerable (see the comment at vulkanDriverFiles
                # above). Host entries that need a newer glibc than
                # the FHS provides fail to load and are skipped; the
                # flake entries carry the device. The :- defaults
                # leave host-provided values (custom GPU stack,
                # debugging) in charge.
                __strom_host_vk=""
                __strom_host_gbm=""
                __strom_host_dri=""
                __strom_host_egl=""
                for __strom_dir in /run/opengl-driver /run/opengl-driver-32; do
                  if [ -d "$__strom_dir/share/vulkan/icd.d" ]; then
                    for f in "$__strom_dir"/share/vulkan/icd.d/*.json; do
                      if [ -e "$f" ]; then
                        __strom_host_vk="$__strom_host_vk:$f"
                      fi
                    done
                  fi
                  if [ -d "$__strom_dir/share/glvnd/egl_vendor.d" ]; then
                    for f in "$__strom_dir"/share/glvnd/egl_vendor.d/*.json; do
                      if [ -e "$f" ]; then
                        __strom_host_egl="$__strom_host_egl:$f"
                      fi
                    done
                  fi
                  if [ -d "$__strom_dir/lib/gbm" ]; then
                    __strom_host_gbm="$__strom_host_gbm:$__strom_dir/lib/gbm"
                  fi
                  if [ -d "$__strom_dir/lib/dri" ]; then
                    __strom_host_dri="$__strom_host_dri:$__strom_dir/lib/dri"
                  fi
                done
                export VK_DRIVER_FILES="''${VK_DRIVER_FILES:-${vulkanDriverFiles}$__strom_host_vk}"
                export GBM_BACKENDS_PATH="''${GBM_BACKENDS_PATH:-${mesa64}/lib/gbm$__strom_host_gbm}"
                export LIBGL_DRIVERS_PATH="''${LIBGL_DRIVERS_PATH:-${glDriverPaths}$__strom_host_dri}"
                export __EGL_VENDOR_LIBRARY_FILENAMES="''${__EGL_VENDOR_LIBRARY_FILENAMES:-${mesa64}/share/glvnd/egl_vendor.d/50_mesa.json$__strom_host_egl}"
                unset __strom_host_vk __strom_host_gbm __strom_host_dri __strom_host_egl __strom_dir f

                ${lib.optionalString (!cfg.enableGamescope) ''
                  # The wrapper ro-bound the host cookie candidate to
                  # /tmp/.strom-xauthority (bind-try skipped it when the
                  # candidate was missing). Point XAUTHORITY at it only when
                  # it actually landed -- never at a nonexistent file.
                  if [ -f /tmp/.strom-xauthority ]; then
                    export XAUTHORITY=/tmp/.strom-xauthority
                  fi
                ''}

                ${lib.optionalString cfg.n2n.enable ''
                  # n2n edge inside the sandbox (own netns + slirp4netns
                  # connector wired up host-side). Runs only when
                  # $N2N_SUPERNODE is set; otherwise this fragment is a
                  # no-op and the game keeps the shared host net. The
                  # readiness FIFO lives in the host control dir bound at
                  # /tmp/.strom-control; the host writes one byte to it
                  # after slirp has tap0 + the default route up.
                  STROM_N2N_EDGE=${cfg.n2n.package}/bin/edge
                  STROM_N2N_COMMUNITY=${lib.escapeShellArg cfg.n2n.community}
                  STROM_N2N_READY_FIFO=/tmp/.strom-control/n2n-ready.fifo
                  STROM_N2N_EXTRA_ARGS=(${lib.concatStringsSep " " (map lib.escapeShellArg cfg.n2n.extraEdgeArgs)})
                  ${builtins.readFile ./n2n-edge-launcher.sh}
                  ${lib.optionalString cfg.n2n.defaultRoute ''
                    # n2n.defaultRoute (build-time templated, only for this
                    # game): move the default route onto edge0 so the game reports
                    # the overlay address. Diablo II's TCP/IP host screen picks
                    # "my IP" by BEST-ROUTE to the internet (not the literal
                    # default-gateway adapter -- the /1 OpenVPN trick was tried and
                    # made D2 pick slirp's tap0 address), so internet egress must
                    # be edge0; only the supernode keeps a pin-hole out tap0 so the
                    # n2n control channel survives (LAN play needs no other
                    # internet). The supernode's IP is resolved host-side (see the
                    # n2n bwrap.extraPreHook -> STROM_N2N_SUPERNODE_IP) because the
                    # netns has no DNS and `ip route add <hostname>` fails -- that
                    # bare-hostname pin was the "supernode not responding" bug.
                    # Overlay peers stay on-link via edge0's /24. Event-driven
                    # (own `ip monitor` wait), no poll.
                    (
                      exec {__strom_dr_mon}< <(exec ip monitor link address 2>/dev/null)
                      until ip -4 addr show edge0 2>/dev/null | grep -q 'inet '; do
                        IFS= read -r _ <&"''${__strom_dr_mon}" || break
                      done
                      # Parse `ip -j` (JSON) with jq, not positional awk/sed.
                      __strom_dr_tap_gw=$(ip -j -4 route show default 2>/dev/null \
                        | ${pkgs.jq}/bin/jq -r '.[0].gateway // empty')
                      __strom_dr_edge_ip=$(ip -j -4 addr show edge0 2>/dev/null \
                        | ${pkgs.jq}/bin/jq -r '[.[].addr_info[]? | select(.family == "inet") | .local][0] // empty')
                      # Pin the supernode (its IP was resolved host-side into
                      # STROM_N2N_SUPERNODE_IP) FIRST, so it never drops -- tap0
                      # is still the default here. Then move the default to edge0.
                      if [ -n "''${__strom_dr_tap_gw:-}" ] && [ -n "''${STROM_N2N_SUPERNODE_IP:-}" ]; then
                        ip route add "$STROM_N2N_SUPERNODE_IP" via "$__strom_dr_tap_gw" dev tap0 2>/dev/null || true
                      fi
                      if [ -n "''${__strom_dr_edge_ip:-}" ]; then
                        # nominal on-link gateway = .1 of edge0's /24 overlay
                        ip route replace default via "''${__strom_dr_edge_ip%.*}.1" dev edge0 2>/dev/null || true
                      fi
                    ) &
                  ''}
                ''}

                ${cfg.preRun}
                exec ${cfg.entrypoint} ${lib.escapeShellArgs cfg.executableArgs} "$@"
              ''}";
            };
          };
        };

        gamescope = mkOption {
          type = wrapperType ./gamescope.nix { };
        };

        proton = mkOption {
          type = wrapperType ./proton.nix {
            config = {
              compatDataPath = "\${STROM_STATE_HOME:-\${HOME:-.}/.strom}/.compatdata/${cfg.name}/0";
              saveLocations = cfg.saveLocations;
              registryLocations = registryLocationsChecked;
            };
          };
        };

        retroarch = mkOption {
          type = wrapperType ./retroarch.nix {
            config.settings = {
              input_autodetect_enable = "true";
              input_joypad_driver = "sdl2";
              pause_nonactive = "false";
              video_driver = "vulkan";
              # Fullscreen INSIDE the nested gamescope: gamescope only
              # upscales a fullscreen client to its output; windowed
              # RetroArch renders small and centered with black borders.
              video_fullscreen = "true";
              video_windowed_fullscreen = "true";
            };
          };
        };

        # The path the inner bwrap script execs.
        entrypoint = mkOption {
          type = types.either types.path types.str;
          internal = true;
        };

        pcsx2 = mkOption {
          type = wrapperType ./pcsx2.nix { };
        };

        dolphin = mkOption {
          type = wrapperType ./dolphin.nix { };
        };

        azahar = mkOption {
          type = wrapperType ./azahar.nix { };
        };

        padToKb = mkOption {
          type = wrapperType ./pad-to-kb.nix { };
        };

        n2n = mkOption {
          type = wrapperType ./n2n.nix { };
        };

        # Opt-in mod trees, declared ONCE and consumed twice: the desktop
        # mounts the selected ones as overlay lowers, and Android publishes
        # every one of them as a fetchable layer. A recipe that wrote both
        # lists by hand could drift between what a player is offered and
        # what actually gets mounted, which is exactly the bug this option
        # exists to make impossible.
        modLayers = mkOption {
          type = types.listOf (
            types.submodule (
              { config, ... }:
              {
                options = {
                  key = mkOption {
                    type = types.str;
                    description = "The bool/enum option a player toggles to ask for this tree.";
                  };
                  value = mkOption {
                    type = types.str;
                    description = ''
                      The value of `key` that selects it: a choice string for
                      an enum, `"true"` for a bool.
                    '';
                  };
                  requires = mkOption {
                    type = types.nullOr (
                      types.submodule {
                        options = {
                          key = mkOption { type = types.str; };
                          value = mkOption { type = types.str; };
                        };
                      }
                    );
                    default = null;
                    description = ''
                      A second option that must also match, for a variant
                      enum whose default would otherwise select a mod nobody
                      asked for (a `ragnarokMode` under a `ragnarok` switch).
                    '';
                  };
                  tree = mkOption {
                    type = types.package;
                    description = "The mod's files: an overlay lower, and an Android layer.";
                  };
                  cid = mkOption {
                    type = types.nullOr types.str;
                    default =
                      if (config.tree.directory or false) || (config.tree.bundle or false) then config.tree.cid else null;
                    defaultText = lib.literalMD "the tree's CID when it is a fetched tree or a bundle's extraction; otherwise `null`";
                    description = ''
                      This tree pinned for Android: a directory CID, or a
                      bundle's. A tree that is itself `fetchIpfs {
                      directory = true; }`, or the `.tree` of a `fetchIpfs
                      { bundle = true; }`, carries its own. Null otherwise,
                      until an operator pins it, which the client reports
                      as not published rather than offering a mod it
                      cannot fetch.
                    '';
                  };
                  name = mkOption {
                    type = types.str;
                    default = config.tree.pname or config.tree.name;
                    defaultText = lib.literalMD "the tree's `pname`";
                    description = "Stable identifier, used in the manifest and as the pin target.";
                  };
                  size = mkOption {
                    type = types.nullOr types.int;
                    default = config.tree.size or null;
                    defaultText = lib.literalMD "the fetched tree's `size`; otherwise `null`";
                    description = ''
                      Bytes the phone transfers for this layer: a tree's
                      uncompressed bytes, a bundle's archive bytes. Null
                      when unmeasured; the client then shows no size rather
                      than a wrong one.
                    '';
                  };
                  format = mkOption {
                    type = types.nullOr (types.enum [ "tar.zst" ]);
                    default = if config.tree.bundle or false then "tar.zst" else null;
                    defaultText = lib.literalMD "`tar.zst` for a bundle's extraction; otherwise `null`";
                    description = ''
                      What the phone fetches for this layer: null for a
                      directory tree, `tar.zst` for a bundle it extracts
                      over the base (lib/android/default.nix `payload.format`).
                    '';
                  };
                };
              }
            )
          );
          default = [ ];
        };
        # Android APK target. Plain submodule (not wrapperType): an APK
        # isn't a shell wrapper around an exe, so the wrapper module's
        # package/exePath schema doesn't fit. The parent game config
        # flows in via the `game` specialArg so per-game APK builders
        # can read name/env/etc. without duplicated option declarations.
        # Reached as `<game>.android.outputs.apk` (flake alias:
        # `apks.<slug>`). See lib/android/default.nix.
        android = mkOption {
          type = types.submoduleWith {
            specialArgs = {
              game = cfg;
              inherit pkgs settingsSchema;
            };
            modules = [ ./android ];
          };
          default = { };
        };
      };

      config = lib.mkMerge [
        (lib.mkIf cfg.padToKb.enable {
          # pad-to-kb starts its evsieve helper in preHook (pre-exec) and
          # reaps it via an EXIT/TERM trap that `exec strom-run` would
          # discard, leaving the evsieve uinput device behind. Keep padToKb
          # games on the legacy bash supervision until the helper is
          # migrated. (n2n needs no build-time opt-out: it is inert unless
          # $N2N_SUPERNODE is set at runtime, and bwrap.nix only hands off
          # to strom-run when it is unset.)
          bwrap.useStromRun = false;
        })

        (lib.mkIf (cfg.runtime == "proton") {
          # tmpfs $HOME so proton.preHook can write ~/.steam/sdk{32,64}/.
          # (/sys is bound universally above for DRM/Vulkan probing.)
          bwrap.tmpfs = [ "$HOME" ];

          # Real-Steam bridge (steamBridge): the sdk client dirs live under
          # $HOME/.steam (symlinks into the Steam install) and the client's
          # pipe state under $HOME/.steam, while every symlink target lives
          # in the install tree. bind-try keeps Steam-less hosts on the stub.
          bwrap.ro-bind-try = lib.mkIf cfg.steamBridge {
            "$HOME/.local/share/Steam" = "$HOME/.local/share/Steam";
          };
          bwrap.bind-try = lib.mkIf cfg.steamBridge {
            "$HOME/.steam" = "$HOME/.steam";
          };

          # Extend the universal FHS with proton's graphics/audio stack
          # and turn on multilib (/usr/lib32 for 32-bit Wine).
          bwrap.fhsTargetPkgs = lib.mkForce (p: cfg.proton.fhsTargetPkgs p ++ cfg.targetPkgs p);
          bwrap.fhsMultilib = true;

          proton.exe = overlayExe;
          proton.env = cfg.env;
          gamescope.command = lib.getExe cfg.proton.outputs.wrapper;
          entrypoint =
            if cfg.enableGamescope then
              lib.getExe cfg.gamescope.outputs.wrapper
            else
              lib.getExe cfg.proton.outputs.wrapper;
        })

        (lib.mkIf (cfg.runtime == "native") (
          let
            # If a runScript is set it becomes the inner command (env
            # exports / mkdir / config bootstrap before the real exec);
            # otherwise the executable is launched directly. Reused as both
            # the gamescope inner command and the no-gamescope entrypoint.
            nativeCommand =
              if cfg.runScript != null then
                "${pkgs.writeShellScript "${cfg.name}-runscript" cfg.runScript}"
              else
                overlayExe;
          in
          {
            # $STROM_GAMEDIR -> $HOME so XDG saves persist.
            bwrap.bind."$HOME" = "$STROM_GAMEDIR";
            bwrap.env = cfg.env;

            gamescope.command = nativeCommand;
            entrypoint =
              if cfg.enableGamescope then lib.getExe cfg.gamescope.outputs.wrapper else nativeCommand;
          }
        ))

        (lib.mkIf (cfg.runtime == "retroarch") {
          retroarch.romPath = overlayExe;
          # RetroArch runs on gamescope's nested Xwayland (see retroarch.nix):
          # gamescope's --expose-wayland compositor lacks wp_viewporter and
          # never upscales a wayland client's fullscreen surface, while the
          # Xwayland path fit-scales fullscreen X11 windows to the output.
          # The nested resolution is what the client fullscreens at; the
          # 1280x720 default would be upscaled blurry, so render seat-sized
          # and let gamescope scale DOWN into whatever tile it gets.
          gamescope.nested-width = lib.mkDefault 2880;
          gamescope.nested-height = lib.mkDefault 1920;
          gamescope.command = lib.getExe cfg.retroarch.outputs.wrapper;
          entrypoint =
            if cfg.enableGamescope then
              lib.getExe cfg.gamescope.outputs.wrapper
            else
              lib.getExe cfg.retroarch.outputs.wrapper;
        })

        (lib.mkIf (cfg.runtime == "pcsx2") {
          pcsx2.isoPath = overlayExe;
          # NB: PCSX2 must NOT use gamescope's wayland — its Qt wayland backend
          # renders the game into a subsurface gamescope can't create (grey
          # screen + VM stall). pcsx2.nix forces QT_QPA_PLATFORM=xcb so it runs
          # on the nested Xwayland instead; hence no --expose-wayland here.
          gamescope.command = lib.getExe cfg.pcsx2.outputs.wrapper;
          entrypoint =
            if cfg.enableGamescope then
              lib.getExe cfg.gamescope.outputs.wrapper
            else
              noGamescopeUnsupported cfg.runtime cfg.name;
        })

        (lib.mkIf (cfg.runtime == "dolphin") {
          dolphin.isoPath = overlayExe;
          # Dolphin runs on gamescope's nested Xwayland, NOT its wayland
          # display: its keyboard/mouse ControllerInterface device is XInput2,
          # which only exists under X11, so a wayland Dolphin has no keyboard
          # at all (see lib/dolphin.nix). Rendering works either way -- the
          # two pre-helper games were tested on wayland -- but input does not,
          # so --expose-wayland is deliberately NOT set here.
          gamescope.command = lib.getExe cfg.dolphin.outputs.wrapper;
          entrypoint =
            if cfg.enableGamescope then
              lib.getExe cfg.gamescope.outputs.wrapper
            else
              noGamescopeUnsupported cfg.runtime cfg.name;
        })

        (lib.mkIf (cfg.runtime == "azahar") {
          azahar.romPath = overlayExe;
          # Kept off gamescope's wayland display for the same reason the
          # other Qt emulators here are (see lib/azahar.nix), so
          # --expose-wayland is deliberately not set.
          gamescope.command = lib.getExe cfg.azahar.outputs.wrapper;
          entrypoint =
            if cfg.enableGamescope then
              lib.getExe cfg.gamescope.outputs.wrapper
            else
              noGamescopeUnsupported cfg.runtime cfg.name;
        })

        (lib.mkIf cfg.n2n.enable {
          # Host-side netns plumbing on bwrap's GENERIC hooks (bwrap.nix
          # knows nothing of n2n). All inert until $N2N_SUPERNODE is set;
          # the in-sandbox edge launcher is sourced into the inner command
          # above.
          #
          # Fully EVENT-DRIVEN — no poll/sleep anywhere. Readiness rides
          # the fds the primitives already expose:
          #   * bwrap --info-fd      -> blocking-read the in-ns child-pid
          #   * slirp4netns --ready-fd -> blocking-read "network is up"
          #   * slirp4netns --exit-fd  -> slirp self-terminates when the
          #     wrapper dies (its write end auto-closes). THIS IS THE
          #     ENTIRE TEARDOWN: no reap function, no cleanupHook, no
          #     trap folding.
          # All FIFOs live in $STROM_CONTROL_DIR, which the existing
          # generic EXIT trap in bwrap.nix already rm -rf's.
          bwrap.extraPackages = [
            cfg.n2n.connectorPackage
            pkgs.jq
          ];

          # Before launch: give the sandbox its own netns + tun +
          # CAP_NET_ADMIN, and capture the in-ns child-pid via --info-fd
          # (the outer bwrap is in the parent netns, so $BWRAP_PID is the
          # wrong target). Only the info FIFO is opened here — bwrap MUST
          # inherit its write end. It is opened read+write (<>) so the
          # open() never blocks on a missing peer; the wrapper only reads.
          # The slirp ready/exit FIFOs are deliberately NOT opened until
          # postLaunchHook (after bwrap forks) so the sandbox never inherits
          # the host-side control fds. No supernode -> scrub N2N_SUPERNODE so
          # the in-sandbox launcher stays inert and the sandbox keeps host
          # net.
          bwrap.extraPreHook = ''
            if [ -n "''${N2N_SUPERNODE:-}" ]; then
              mkfifo -m 0600 \
                "$STROM_CONTROL_DIR/n2n-info" \
                "$STROM_CONTROL_DIR/n2n-slirp-ready" \
                "$STROM_CONTROL_DIR/n2n-slirp-exit" \
                "$STROM_CONTROL_DIR/n2n-ready.fifo"
              exec {STROM_N2N_INFO_FD}<>"$STROM_CONTROL_DIR/n2n-info"
              BWRAP_ARGS="''${BWRAP_ARGS:-} --unshare-net --cap-add CAP_NET_ADMIN --dev-bind /dev/net/tun /dev/net/tun --setenv N2N_SUPERNODE $N2N_SUPERNODE --info-fd $STROM_N2N_INFO_FD"
              # Resolve the supernode's host part to an IP HERE on the host --
              # the sandbox netns has no working DNS, so the in-ns edge cannot
              # resolve a hostname (n2n's supernode2sock fails with EAI_AGAIN).
              # Host-side is one clean lookup with no in-netns mgmt-port/retry
              # plumbing. `dig +short` prints address lines (keep the first
              # IPv4); an IP literal passes straight through. ALWAYS set when
              # N2N_SUPERNODE is set: the edge uses it for -l, and
              # n2n.defaultRoute additionally pins a route to it.
              __strom_sn="''${N2N_SUPERNODE%%:*}"
              if printf '%s' "$__strom_sn" | grep -qE '^[0-9.]+$'; then
                __strom_sn_ip="$__strom_sn"
              else
                __strom_sn_ip=$(${pkgs.dnsutils}/bin/dig +short "$__strom_sn" A 2>/dev/null \
                  | grep -m1 -E '^[0-9.]+$' || true)
              fi
              [ -n "$__strom_sn_ip" ] \
                && BWRAP_ARGS="$BWRAP_ARGS --setenv STROM_N2N_SUPERNODE_IP $__strom_sn_ip"
            else
              BWRAP_ARGS="''${BWRAP_ARGS:-} --unsetenv N2N_SUPERNODE"
            fi
          '';

          # After launch: a LINEAR sequence of blocking reads, no loops on
          # the network state, no sleep.
          #   1. Block-read the child-pid bwrap wrote to the info fd. bwrap
          #      pretty-prints a multi-line JSON object then keeps the fd
          #      open, so we read lines until the closing brace (an
          #      event-driven blocking read, NOT a poll) and feed the blob
          #      to jq.
          #   2. Start slirp4netns with --ready-fd / --exit-fd. slirp NATs
          #      the netns to the real network so the in-ns edge can reach
          #      the supernode (pasta can't: it rewrites the UDP source and
          #      n2n rejects the ACK). Every FIFO end is opened STRICTLY
          #      single-direction (slirp gets ready write-only + exit
          #      read-only in its own subshell; the wrapper gets ready
          #      read-only + exit write-only). Single-direction opens are
          #      essential: a <> open would give the wrapper a self-write
          #      dup that masks the ready EOF and the exit POLLHUP, and the
          #      reads/teardown would hang. Both helper subshells open by
          #      PATH so they never inherit the sibling direction.
          #   3. Block-read slirp's ready fd ONCE — slirp writes "1" when
          #      tap0 + the default route are up, then closes it.
          #   4. Write one byte to the in-sandbox readiness FIFO the edge
          #      launcher is blocking on; it then brings up edge0.
          #
          # Teardown: the wrapper holds the exit-fd WRITE end for its whole
          # lifetime; when the wrapper exits by ANY path that fd closes,
          # slirp gets POLLHUP on its read end and terminates on its own.
          # THIS IS THE ENTIRE TEARDOWN — no kill, no reap, no trap, no
          # cleanupHook. The FIFOs live in $STROM_CONTROL_DIR, which the
          # existing generic EXIT trap in bwrap.nix already removes.
          bwrap.postLaunchHook = ''
            if [ -n "''${N2N_SUPERNODE:-}" ]; then
              __strom_n2n_json=
              while IFS= read -r __strom_n2n_line <&"$STROM_N2N_INFO_FD"; do
                __strom_n2n_json="$__strom_n2n_json$__strom_n2n_line"
                case "$__strom_n2n_line" in "}") break ;; esac
              done
              exec {STROM_N2N_INFO_FD}<&-
              __strom_n2n_child=$(printf '%s' "$__strom_n2n_json" | jq -r '."child-pid"' 2>/dev/null)
              if [ -n "$__strom_n2n_child" ] && [ "$__strom_n2n_child" != null ]; then
                (
                  # slirp's own fds: exit read-only THEN ready write-only.
                  # Opened by path here so this subshell never holds the
                  # sibling (write) end of exit nor the (read) end of ready.
                  # Order mirrors the wrapper's opens below so each FIFO's
                  # two ends rendezvous in lockstep (exit pair first, then
                  # ready pair) — opening them in opposite orders on the two
                  # sides would deadlock.
                  exec {__strom_exit_rd}<"$STROM_CONTROL_DIR/n2n-slirp-exit"
                  exec {__strom_ready_wr}>"$STROM_CONTROL_DIR/n2n-slirp-ready"
                  exec ${cfg.n2n.connectorPackage}/bin/slirp4netns --configure --disable-dns \
                    --ready-fd "$__strom_ready_wr" \
                    --exit-fd "$__strom_exit_rd" \
                    "$__strom_n2n_child" tap0 >&2
                ) &
                # Rendezvous with slirp's opens, same order (exit then
                # ready). The exit WRITE end is held for the wrapper's whole
                # lifetime — its close is the teardown trigger (never
                # referenced again on purpose).
                # shellcheck disable=SC2034
                exec {STROM_N2N_SLIRP_EXIT_FD}>"$STROM_CONTROL_DIR/n2n-slirp-exit"
                exec {STROM_N2N_SLIRP_READY_FD}<"$STROM_CONTROL_DIR/n2n-slirp-ready"
                # Block until slirp writes "1"; its close then EOFs our read.
                IFS= read -r _ <&"$STROM_N2N_SLIRP_READY_FD" || true
                exec {STROM_N2N_SLIRP_READY_FD}<&-
                # Release the in-sandbox edge launcher (it opened the read
                # end of this FIFO <>, so this write does not block).
                echo ready > "$STROM_CONTROL_DIR/n2n-ready.fifo"
              else
                echo "n2n: could not read child-pid from bwrap --info-fd; edge will have no network" >&2
              fi
            fi
          '';
        })

        (lib.mkIf (cfg.runtime == "custom") (
          let
            nativeCommand =
              if cfg.runScript != null then
                "${pkgs.writeShellScript "${cfg.name}-runscript" cfg.runScript}"
              else
                overlayExe;
          in
          {
            # Like native (HOME -> $STROM_GAMEDIR); FHS at /usr is on by
            # default for bare-soname dlopen of bundled libs.
            # `bwrap.fhsMultilib = true` opt-in for 32-bit games.
            bwrap.bind."$HOME" = "$STROM_GAMEDIR";
            bwrap.env = cfg.env;

            gamescope.command = nativeCommand;
            entrypoint =
              if cfg.enableGamescope then lib.getExe cfg.gamescope.outputs.wrapper else nativeCommand;
          }
        ))

        # Final derivation: bwrap.outputs.wrapper with pname/passthru/meta.
        {
          outputs.wrapper = cfg.bwrap.outputs.wrapper.overrideAttrs (old: {
            pname = cfg.name;
            passthru = (old.passthru or { }) // {
              runtime = cfg.runtime;
              ipfsSources = cfg.ipfsSources;
              inherit settingsSchema;
            };
            meta = (old.meta or { }) // gameMeta;
          });
        }
      ];
    };

  # Free-form meta (the wrapper-base meta schema only accepts
  # maintainers+platforms; games set description/mainProgram/...).
  gameMeta = gameSpec.meta or { };
  cleanedSpec = removeAttrs gameSpec [ "meta" ];

  configured = (wlib.wrapModule gameModule).apply cleanedSpec;

  # Instantiate the game from a spec and attach strom passthrus to its
  # wrapper derivation:
  #
  #   .override overrides  - re-instantiate the game with `overrides`
  #                          deep-merged into the spec (chainable), e.g.
  #                            strom.packages.<sys>.<game>.override {
  #                              proton.package = myProton;
  #                            }
  #   .no-gamescope        - the same game rendered directly to the host
  #                          display instead of nested in gamescope:
  #                            nix run .#<game>.no-gamescope
  #
  # Both are simply the game re-instantiated from a modified spec, so
  # they take the exact same `.apply` evaluation path as the base build.
  # That sidesteps the wrapper-module API entirely: no `.extend` (whose
  # results expose `.config.outputs` instead of `.outputs` and are not
  # re-extendable) and no mkForce — `recursiveUpdate` / `//` replace the
  # option in the spec, even one the game's own spec pins (enableGamescope).
  # The passthrus are lazy, so the recursion only unfolds as far as you
  # reach, and they ride every attr path to the wrapper
  # (packages.<sys>.<game>, legacyPackages.<sys>.games.<game>, ...).
  mkWrapper =
    spec:
    ((wlib.wrapModule gameModule).apply spec).outputs.wrapper.overrideAttrs (old: {
      passthru = (old.passthru or { }) // {
        override = overrides: mkWrapper (lib.recursiveUpdate spec overrides);
        no-gamescope = mkWrapper (spec // { enableGamescope = false; });
      };
    });
in
configured
// {
  outputs = configured.outputs // {
    wrapper = mkWrapper cleanedSpec;
  };
}
