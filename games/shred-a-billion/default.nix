{
  self,
  lib,
  pkgs,
  fetchIpfs,
  _7zz,
}:

let
  # Operator-curated zip of an AnkerGames pre-installed repack
  # (https://ankergames.net/game/shred-a-billion; the site origin is
  # proven by the drop's own debris - "AnkerGames - Free Pre-installed
  # PC Games.url", "Read Me.txt", "Run Me!.bat") of the Windows build,
  # Steam appid 5472080 (SHRED A BILLION, ImSoTiredStudio, released
  # 2026-11-24; the appid comes from the RUNE emu ini and the online
  # fix's ogAppId, and Steam appdetails resolves 5472080 to this exact
  # name and developer). No Lutris entry exists yet (lutris.net/api
  # 404s on the slug and no search hit), so the slug is the Lutris
  # slugification of the Steam name (potato-please precedent). Unity
  # IL2CPP (GameAssembly.dll +
  # il2cpp_data/Metadata/global-metadata.dat), Burst
  # (lib_burst_generated.dll), D3D12 Agility SDK (D3D12/D3D12Core.dll),
  # hdr-display-enabled=0 in boot.config; app.info company
  # "LightTriadGames", product "SHRED A BILLION". Origin: the site zip
  # SHRED-A-BILLION-AnkerGames.zip, 233,910,413 bytes, sha256
  # 1469262c32bfc8ee019a0f213096dab7e96c86ae7be05708dd89668254a6f35e,
  # holding the game folder beside root-level site debris. The curated
  # zip of the drop minus exactly three exclusions ("AnkerGames - Free
  # Pre-installed PC Games.url", "Read Me.txt", "Run Me!.bat") is the
  # canonical artifact: 226,554,931 bytes, sha256
  # a8c64503b8def3196b4f1ae6e0ce4da7be0eb071c0889c947e2b0cf6f42731b9,
  # deflate members (13 stored), single root folder "SHRED A BILLION"
  # (34 files, 12 dir entries, _CommonRedist/ kept in-tree as in the
  # bodycam precedent); per-file sha256 manifests of the untouched drop
  # (SHRED-A-BILLION-AnkerGames-origin-drop.sha256, 37 lines) and of
  # the curated zip's extracted contents
  # (SHRED-A-BILLION-AnkerGames-zip-contents.sha256, 34 lines) are
  # byte-identical modulo those exclusions. Steam emu: RUNE family
  # (steam_api64.dll 1,098,392 B + steam_emu.ini at Plugins/x86_64/,
  # appid 5472080, LobbyEnabled=1, the Supporter Pack DLC 5473560
  # listed), original kept as steam_api64_o.dll (317,080 B, the
  # Steam API64 size Steamworks.NET.txt documents). It ships no
  # steamclient64.dll, so the AGENTS.md lsteamclient-disable rule for
  # steamclient-shipping emu packs does not apply. No non-IPFS mirror
  # of these bytes exists (the paid Steam build is the only official
  # source), so fallbackUrl stays empty.
  src = fetchIpfs {
    cid = "bafybeiasdwxd54d2hiqnpl7poefagwt275kgt2tr3ml2snn6yxsfqfqz3u";
    fallbackUrl = "";
    hash = "sha256-qMZFA7je8xlrTxrm4M5Np74OsHHAiJyUfisM9vQnMbk=";
    name = "shred-a-billion-ankergames-repack.zip";
  };

  # The operator's separate online-fix drop
  # (SHRED-A-BILLION-UCOnline2-Fix-AnkerGames.zip, 330,071 bytes,
  # sha256 1bf6af9341c3ab49abf88916e225ac11ad7539547050a326457bd684136e3bdf,
  # pinned as-is): a union-crax "UCOnline2" stack whose zip root maps
  # onto the game root - version.dll (181,248 B) proxy next to
  # ShredABillion.exe, union-crax.ini (AppId=480 Spacewar,
  # ogAppId=5472080, ForceOwnership, LocalSaves=true, DLC UnlockAll)
  # beside it, and a replacement
  # ShredABillion_Data/Plugins/x86_64/steam_api64.dll (522,096 B,
  # byte-identical to neither the RUNE dll nor the _o original) that
  # shadows the RUNE emu. No steamclient64.dll either.
  fix = fetchIpfs {
    cid = "bafybeie2r7md3cnt4lc7p5rlpst5y4vl2esuuu3pfznrnadtr5gdrw7bu4";
    fallbackUrl = "";
    hash = "sha256-G/avk0HDq0mr+IkW4iWsEa11OVRwUKMmRXvWhBNuO98=";
    name = "shred-a-billion-uconline2-fix.zip";
  };

  fixTree = pkgs.runCommandLocal "shred-a-billion-onlinefix" { nativeBuildInputs = [ _7zz ]; } ''
    mkdir -p "$out"
    7zz x -y -bso0 -bsp0 -o"$out" "${fix}"
  '';
in
self.lib.mkGame { inherit lib pkgs; } {
  imports = [
    (
      { config, lib, ... }:
      let
        inherit (lib) mkOption types;
      in
      {
        options.onlineFix = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Experimental online co-op path: replaces the repack's RUNE
            single-player emu with the online-fix stack and bridges the
            host Steam client for its activation. Requires the host Steam
            client running with Spacewar (appid 480) installed. The row
            also surfaces on Android, where the fix is untested.

            Everything the fix needs switches on together: the overlay
            lower above the base tree, the steamclient bridge and the
            WINEDLLOVERRIDES entry that loads the fix's native version.dll
            proxy ahead of wine's builtin (the bodycam winmm precedent).
          '';
        };

        config = {
          modLayers = lib.optional config.onlineFix {
            key = "onlineFix";
            value = "true";
            tree = fixTree;
          };

          steamBridge = config.onlineFix;

          env = lib.mkIf config.onlineFix {
            WINEDLLOVERRIDES = "version=n,b";
          };
        };
      }
    )
  ];

  name = "shred-a-billion";

  inherit src;

  nativeBuildInputs = [ _7zz ];

  buildScript = ''
    mkdir -p "$out"
    7zz x -y -o"$TMPDIR/extract" "$src" > /dev/null
    cp -r "$TMPDIR/extract/SHRED A BILLION/"* "$out"/
  '';

  runtime = "proton";

  executable = "ShredABillion.exe";

  # Unity persistentDataPath from app.info (company "LightTriadGames",
  # product "SHRED A BILLION"); observed created in the prefix on first
  # boot (Player.log, legacy_migration.txt, save.timelapse) during the
  # headless smoke. Settings are Unity PlayerPrefs in the prefix
  # registry, kept by registryLocations below. With onlineFix on,
  # union-crax LocalSaves writes uco_cloud/ and steam_appid.txt at the
  # game root, persisted by the overlay upper.
  saveLocations = [ "AppData/LocalLow/LightTriadGames/SHRED A BILLION" ];
  registryLocations = [ "Software\\LightTriadGames\\SHRED A BILLION" ];

  # RUNE Steam-Cloud emulation and the in-tree steam_emu.ini, relocated
  # to the state dir exactly as potato-please does (saveLocations is
  # hardcoded to drive_c/users/steamuser/ and cannot express the Public
  # path).
  preRun = ''
    __strom_rune="$STROM_COMPATDATA/0/pfx/drive_c/users/Public/Documents/Steam/RUNE/5472080"
    __strom_rune_dst="$STROM_GAMEDIR/rune-5472080"
    mkdir -p "$__strom_rune_dst"
    if [ -d "$__strom_rune" ] && [ ! -L "$__strom_rune" ]; then
      cp -an "$__strom_rune/." "$__strom_rune_dst/" 2>/dev/null || true
      rm -rf "$__strom_rune"
    fi
    mkdir -p "$(dirname "$__strom_rune")"
    ln -snf "$__strom_rune_dst" "$__strom_rune"

    __strom_ini="ShredABillion_Data/Plugins/x86_64/steam_emu.ini"
    __strom_ini_dst="$STROM_GAMEDIR/rune-5472080-steam-emu.ini"
    if [ ! -e "$__strom_ini_dst" ] && [ -f "$GAMEDIR/$__strom_ini" ]; then
      cp "$GAMEDIR/$__strom_ini" "$__strom_ini_dst"
    fi
    rm -f "$GAMEDIR/$__strom_ini"
    ln -snf "$__strom_ini_dst" "$GAMEDIR/$__strom_ini"
  '';

  meta = {
    description = "SHRED A BILLION (ImSoTiredStudio 2026 co-op shredding game, Unity IL2CPP via Proton; single-player on the repack's RUNE emu, experimental online fix opt-in)";
    platforms = [ "x86_64-linux" ];
    mainProgram = "shred-a-billion";
  };
}
