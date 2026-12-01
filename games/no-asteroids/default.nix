{
  self,
  lib,
  pkgs,
  fetchIpfs,
  _7zz,
}:

let
  # Operator-curated zip of an AnkerGames pre-installed repack
  # (https://ankergames.net, per the drop's AnkerGames.url, readme.txt
  # and "Run Me!.bat") of the Windows build, Steam appid 5527800 (No
  # Asteroids, Unruled Games, released 2026-11-24; the appid comes
  # from the RUNE emu ini and Steam appdetails, which resolves 5527800
  # to this exact name and developer). Lutris has no entry yet (search
  # "no asteroids" returns zero results, /api/games/no-asteroids
  # 404s on 2026-12-01); no-asteroids is the Lutris-style slug, the
  # potato-please precedent. Electron 43.1.0 (Chrome 150.0.7871.47):
  # "No Asteroids.exe" + resources/app.asar, steamworks.js with koffi
  # under resources/app.asar.unpacked/node_modules. Origin: the site
  # zip No-Asteroids-AnkerGames.zip, 594,360,233 bytes, sha256
  # 7ed98949e63096ceec679b5802088aed7466f91c5373dc8d2a7028d2771597a7,
  # holding the game folder beside root-level site debris. The curated
  # zip of the drop minus exactly five exclusions (AnkerGames.url,
  # readme.txt, "Run Me!.bat", Redist/DXWebSetup.exe,
  # Redist/vc_redist.x64.exe) is the canonical artifact: 585,815,134
  # bytes, sha256
  # b8f42c3cd823d3f99cabc03612fb3846406003efd9d35c1ebfe7b1992fb6d0bb,
  # 7zz deflate members, single root folder "No Asteroids" (51 files);
  # per-file sha256 manifests of the untouched drop
  # (No-Asteroids-AnkerGames-origin-drop.sha256, 56 lines) and of the
  # curated zip's extracted contents
  # (No-Asteroids-AnkerGames-zip-contents.sha256, 51 lines) are
  # byte-identical modulo those exclusions. Steam emu: RUNE family
  # (steam_api64.dll 1,068,696 B + steam_emu.ini replacing the
  # steamworks.js Steamworks API DLL under
  # resources/app.asar.unpacked/node_modules/steamworks.js/dist/win64/,
  # original kept as steam_api64.rne beside it, appid 5527800, BuildId
  # 27037923). The 32-bit steam_api.dll there is the same 924,824 B
  # file (sha256 f21bd0a0...) potato-please ships, inert for a 64-bit
  # app. It ships no steamclient64.dll, so the AGENTS.md
  # lsteamclient-disable rule for steamclient-shipping emu packs does
  # not apply. No non-IPFS mirror of these bytes exists, so
  # fallbackUrl stays empty.
  src = fetchIpfs {
    cid = "bafybeib6ybo7ooxikjykyc4dqkw6m4cvu5lrd7zumccpsj7xaro6nx4jpq";
    fallbackUrl = "";
    hash = "sha256-uPQsPNgj0/mcq8A2Evs4RkBgA+/Z01wev+exmS+20Ls=";
    name = "no-asteroids-ankergames-repack.zip";
  };

  # The operator's separate online-fix drop
  # (No-Asteroids-UCOnline2-Fix-AnkerGames.zip, 232,915 bytes, sha256
  # c12bd4d9f906ba3c02a54f19dd576088e6528695afb94fd5a8bafd069ba7cb5f),
  # a UnionCrax "UCOnline2" stack: a 522,096 B steam_api64.dll (sha256
  # b55a7883...) at the same steamworks.js path, shadowing the RUNE
  # emu, plus union-crax.ini at the zip root (AppId=480 Spacewar,
  # ogAppId=5527800, ForceOwnership, LocalSaves, DLC UnlockAll). Its
  # zip root maps onto the game folder ("No Asteroids/"), the same
  # layout as the curated base. The dll resolves the real client's
  # steamclient64.dll, so it needs a running host Steam. Headless boot
  # with no host Steam running (2026-12-01): SteamAPI init fails, the
  # game falls back to its last account's store and still reaches the
  # title menu. The fix writes steam_appid.txt (480) and uco_cloud/
  # (its LocalSaves store) next to the exe, so both persist in the
  # per-game overlay upper; a later plain launch with them present
  # still initialised the RUNE emu and reached the menu.
  fix = fetchIpfs {
    cid = "bafkreigbfpknt6igxi6afjkpdhovoyei4zjinfnpxfh5lkf27udjxj6ll4";
    fallbackUrl = "";
    hash = "sha256-wSvU2fkGujwCpU8Z3VdgiOZShpWvuU/VqLr9Bpuny18=";
    name = "no-asteroids-uconline2-fix.zip";
  };

  fixTree = pkgs.runCommandLocal "no-asteroids-onlinefix" { nativeBuildInputs = [ _7zz ]; } ''
    mkdir -p "$out"
    7zz x -y -bso0 -bsp0 -o"$out" "${fix}"
  '';
in
self.lib.mkGame { inherit lib pkgs; } {
  imports = [
    (
      { config, lib, ... }:
      {
        options.onlineFix = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Experimental online-multiplayer path: replaces the repack's RUNE
            single-player emu with the UnionCrax online fix and bridges the
            host Steam client for it. Requires the host Steam client running
            with Spacewar (appid 480) installed. Untested online.

            Everything the fix needs switches on together: the fix tree as
            an overlay lower above the base (its steam_api64.dll shadows
            the RUNE one, union-crax.ini lands next to the exe) and the
            steamclient bridge (the bodycam precedent).
          '';
        };

        config = {
          modLayers = lib.optional config.onlineFix {
            key = "onlineFix";
            value = "true";
            tree = fixTree;
          };

          steamBridge = config.onlineFix;
        };
      }
    )
  ];

  name = "no-asteroids";

  inherit src;

  nativeBuildInputs = [ _7zz ];

  buildScript = ''
    mkdir -p "$out"
    7zz x -y -o"$TMPDIR/extract" "$src" > /dev/null
    cp -r "$TMPDIR/extract/No Asteroids/"* "$out"/
  '';

  runtime = "proton";

  executable = "No Asteroids.exe";

  # Electron userData (--user-data-dir=C:\users\steamuser\AppData\
  # Roaming\No Asteroids): observed created on the headless boot,
  # holding accounts.json, Local Storage/leveldb and the game's own
  # launch logs; its launch log reports the game's "store" being
  # bound to the emu account there. The in-game save write itself is
  # unobserved pending the operator playthrough.
  saveLocations = [ "AppData/Roaming/No Asteroids" ];

  # The RUNE emu keeps its Steam-Cloud emulation (per steam_emu.ini:
  # %SystemDrive%\Users\Public\Documents\Steam\RUNE\5527800) under
  # drive_c/users/Public, which saveLocations cannot express (its
  # relocation loop is hardcoded to drive_c/users/steamuser/); the
  # potato-please copy-out-and-symlink mechanism applies, and the
  # in-tree steam_emu.ini gets the same treatment.
  preRun = ''
    __strom_rune="$STROM_COMPATDATA/0/pfx/drive_c/users/Public/Documents/Steam/RUNE/5527800"
    __strom_rune_dst="$STROM_GAMEDIR/rune-5527800"
    mkdir -p "$__strom_rune_dst"
    if [ -d "$__strom_rune" ] && [ ! -L "$__strom_rune" ]; then
      cp -an "$__strom_rune/." "$__strom_rune_dst/" 2>/dev/null || true
      rm -rf "$__strom_rune"
    fi
    mkdir -p "$(dirname "$__strom_rune")"
    ln -snf "$__strom_rune_dst" "$__strom_rune"

    __strom_ini="resources/app.asar.unpacked/node_modules/steamworks.js/dist/win64/steam_emu.ini"
    __strom_ini_dst="$STROM_GAMEDIR/rune-5527800-steam-emu.ini"
    if [ ! -e "$__strom_ini_dst" ] && [ -f "$GAMEDIR/$__strom_ini" ]; then
      cp "$GAMEDIR/$__strom_ini" "$__strom_ini_dst"
    fi
    rm -f "$GAMEDIR/$__strom_ini"
    ln -snf "$__strom_ini_dst" "$GAMEDIR/$__strom_ini"
  '';

  meta = {
    description = "No Asteroids (Unruled Games 2026 co-op asteroid-mining game, dig a 5,000,000 m3 asteroid apart before it hits Earth, Electron 43 via Proton; single-player on the repack's RUNE emu, experimental UnionCrax online fix opt-in)";
    platforms = [ "x86_64-linux" ];
    mainProgram = "no-asteroids";
  };
}
