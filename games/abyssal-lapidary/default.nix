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
  # and "Run Me!.bat") of the Windows build, Steam appid 3797790
  # (Abyssal Lapidary, Light Worm, released 2026-12-09 per Steam
  # appdetails; the appid comes from the RUNE emu ini and appdetails
  # resolves 3797790 to this exact name and developer). Lutris slug
  # abyssal-lapidary (id 371838, via IGDB). Unreal Engine 5.7.4
  # (UTF-16 strings "Unreal Engine 5.7.4" and
  # "++UE5+Release-5.7-CL-51494982", compiler msvc-1944), IoStore
  # staged build: GCMC/Content/Paks/GCMC-Windows.pak 106 MB +
  # GCMC-Windows.ucas 4,943,642,144 B + .utoc + global .ucas/.utoc,
  # no GCMC/Config/ dir (config baked into the pak, normal for staged
  # IoStore builds). Game version 1.0.7 (in-game announcements
  # catalog.json, release_main_1_0_7); shipping exe build time
  # 2026-12-17T16:40:57Z (Manifest_NonUFSFiles_Win64.txt). D3D12
  # Agility SDK staged at GCMC/Binaries/Win64/D3D12/x64/ (D3D12Core.dll
  # 4,544,000 B + d3d12SDKLayers.dll 5,104,632 B), so D3D12/SM6 RHI;
  # DLSS (nvngx_dlss.dll 54,778,992 B + nvngx_dlssd.dll 28.6 MB) +
  # Streamline + GFSDK_Aftermath + VoxelPro (Embree3 +
  # tbb12.dll/tbbmalloc.dll beside the exe). Origin: the site zip
  # Abyssal-Lapidary-AnkerGames.zip, 5,338,345,924 bytes, sha256
  # 78cbff628f105b5bb2e91160d1dcb01d54017eb82fb9a944134bae85fcb3383c,
  # holding the game folder beside root-level site debris. The
  # curated zip of the drop minus the debris (AnkerGames.url 46 B,
  # readme.txt 446 B, "Run Me!.bat" 897 B and the whole Redist/ tree,
  # 15 files 142,298,506 B: DirectX dxwebsetup.exe, "Install all.bat",
  # Office Runtime 2010 vstor, VC++ 2005/2008/2010/2012/2013/2022
  # x64+x86; the game tree's own Engine/Extras/Redist is UE-standard
  # and kept verbatim) is the canonical artifact: 5,188,499,321
  # bytes, sha256
  # bcc94438c9cc7a6a2e0a962687d33f86cd8253d50a3528aa5a11daf9f121c2eb,
  # single root folder "Abyssal Lapidary" (71 files, 60 dir entries,
  # 5,467,478,007 bytes), deflate members (two stored: the 3 B
  # Engine/Config/StagedBuild_GCMC.ini and a 24 MB ending movie);
  # per-file sha256 manifests of the untouched drop
  # (Abyssal-Lapidary-AnkerGames-origin-drop.sha256, 89 lines) and of
  # the curated zip's extracted contents
  # (Abyssal-Lapidary-AnkerGames-zip-contents.sha256, 71 lines) are
  # byte-identical modulo those exclusions. Steam emu: RUNE family
  # (steam_api64.dll 1,068,696 B + steam_emu.ini at
  # Engine/Binaries/ThirdParty/Steamworks/Steamv161/Win64/ replacing
  # the Steamworks API DLL, pristine original kept as steam_api64.rne
  # 330,296 B beside it, appid 3797790, BuildId 27480323, Language
  # english, Offline=0, LobbyEnabled=1, Overlays=1, SelfProtect=0,
  # DLCUnlockall=0, UserName=AnkerGames; emu-injection trio mtimes
  # 2026-11-09, repack staging 2026-12-20). The 32-bit
  # steam_api.dll/steam_api.rne pair is the same 924,824 B file
  # (sha256 f21bd0a0...) potato-please ships, inert for a 64-bit
  # game. It ships no steamclient64.dll and no winmm proxy, no
  # OnlineFix/UCOnline/union-crax stack, no EOSSDK, no
  # EasyAntiCheat, so the AGENTS.md lsteamclient-disable rule for
  # steamclient-shipping emu packs does not apply. The root GCMC.exe
  # (307,976 B) is the plain UE bootstrapper
  # (BootstrapPackagedGame-Win64-Shipping); no anti-cheat, EAC or
  # EOS markers exist anywhere in the tree, and the site bat launches
  # the shipping exe GCMC/Binaries/Win64/GCMC-Win64-Shipping.exe
  # (183,004,424 B) directly, so this recipe does the same (bodycam's
  # nested-shipping-exe launch shape). No non-IPFS mirror of these
  # bytes exists (the paid Steam build is the only official source),
  # so fallbackUrl stays empty.
  src = fetchIpfs {
    cid = "bafybeibasj3zme5rjhv67lxtabe66u4f3kvrzzy6vmidsdu6szazk7nrie";
    fallbackUrl = "";
    hash = "sha256-vMlEOMnMemouCpYmh9M/hs2CU9UKNSiqWhHa+fEhwus=";
    name = "abyssal-lapidary-ankergames-repack.zip";
  };
in
self.lib.mkGame { inherit lib pkgs; } {
  name = "abyssal-lapidary";

  inherit src;

  nativeBuildInputs = [ _7zz ];

  # Curated-zip layout follows the AnkerGames precedent: one root
  # game folder ("Abyssal Lapidary/" with GCMC/ + Engine/ + the RUNE
  # emu under Engine/Binaries/ThirdParty/Steamworks/Steamv161/Win64/
  # + the D3D12 Agility SDK dir at GCMC/Binaries/Win64/D3D12/) and
  # nothing else at the zip root; the site debris never entered this
  # zip. Members are deflate-compressed (two stored: the 3 B
  # Engine/Config/StagedBuild_GCMC.ini and a 24 MB ending movie); 7zz
  # extracts cleanly (the zip-contents manifest was built from a full
  # extraction).
  buildScript = ''
    mkdir -p "$out"
    7zz x -y -o"$TMPDIR/extract" "$src" > /dev/null
    cp -r "$TMPDIR/extract/Abyssal Lapidary/"* "$out"/
  '';

  runtime = "proton";

  executable = "GCMC/Binaries/Win64/GCMC-Win64-Shipping.exe";

  # UE5 writes saves and settings under %LOCALAPPDATA%\GCMC\Saved
  # (drive_c/users/steamuser/AppData/Local/GCMC/Saved); the headless
  # boot ladder observed every game write inside Saved (Config/
  # Windows GameUserSettings.ini + UserSettings.ini, analytics
  # counters + ga.sqlite3, CrashReportClient config, Logs) and
  # nothing beside it. The engine-level AppData/Local/UnrealEngine/
  # 5.7/.../Manifest.ini is version bookkeeping, not game state, and
  # stays out (bodycam precedent).
  saveLocations = [ "AppData/Local/GCMC/Saved" ];

  # The RUNE emu keeps its Steam-Cloud emulation (per steam_emu.ini:
  # %SystemDrive%\Users\Public\Documents\Steam\RUNE\3797790) at
  # drive_c/users/Public/Documents/Steam/RUNE/3797790, which
  # saveLocations cannot express: its relocation loop is hardcoded to
  # drive_c/users/steamuser/. Apply the same copy-out-and-symlink
  # mechanism from preRun for the Public path (tape-to-tape
  # precedent). The in-tree steam_emu.ini gets the same treatment
  # (can-em-all precedent): copy it out to the state dir and symlink
  # back, so the emu's runtime writes to its ini land in the
  # persistent state dir directly instead of depending on overlay
  # copy-up next to the read-only store tree.
  preRun = ''
    __strom_rune="$STROM_COMPATDATA/0/pfx/drive_c/users/Public/Documents/Steam/RUNE/3797790"
    __strom_rune_dst="$STROM_GAMEDIR/rune-3797790"
    mkdir -p "$__strom_rune_dst"
    if [ -d "$__strom_rune" ] && [ ! -L "$__strom_rune" ]; then
      cp -an "$__strom_rune/." "$__strom_rune_dst/" 2>/dev/null || true
      rm -rf "$__strom_rune"
    fi
    mkdir -p "$(dirname "$__strom_rune")"
    ln -snf "$__strom_rune_dst" "$__strom_rune"

    __strom_ini="Engine/Binaries/ThirdParty/Steamworks/Steamv161/Win64/steam_emu.ini"
    __strom_ini_dst="$STROM_GAMEDIR/rune-3797790-steam-emu.ini"
    if [ ! -e "$__strom_ini_dst" ] && [ -f "$GAMEDIR/$__strom_ini" ]; then
      cp "$GAMEDIR/$__strom_ini" "$__strom_ini_dst"
    fi
    rm -f "$GAMEDIR/$__strom_ini"
    ln -snf "$__strom_ini_dst" "$GAMEDIR/$__strom_ini"
  '';

  # No gamescope overrides: fullscreen and resolution behavior are
  # unverified pending the operator playthrough.

  meta = {
    description = "Abyssal Lapidary (Light Worm 2026 gothic gem-cutting management sim, appraise raw ores, cut exquisite gems and craft jewelry for strange clients in a Victorian-inspired underground metropolis, UE 5.7.4 via Proton; RUNE Steam emu)";
    platforms = [ "x86_64-linux" ];
    mainProgram = "abyssal-lapidary";
  };
}
