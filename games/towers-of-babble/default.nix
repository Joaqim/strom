{
  self,
  lib,
  pkgs,
  fetchIpfs,
  _7zz,
}:

let
  # Operator-curated zip of an IGG / PCGamesTorrents pre-installed
  # repack (Towers.of.Babble.rar, 168,504,037 bytes, sha256
  # ecc9993236e5f0fd93e5cd72146ab4ccfda452c569525a986b23e29f95d8687d)
  # of the Windows build, Steam appid 4984400
  # (Towers of Babble, Everybody House Games, released 2026-11-10;
  # the appid comes from the emu's steam_settings/steam_appid.txt and
  # Steam appdetails resolves 4984400 to this exact name and
  # developer). Unity 6000.3.10f1 Mono, D3D12 Agility SDK
  # (D3D12/D3D12Core.dll), hdr-display-enabled=0 in boot.config;
  # app.info company "EHG", product "TowersOfBabble". The drop is a
  # root folder Towers.of.Babble/ holding a ready-to-run game/ tree
  # beside five site-debris files (README.txt, "_INSTALL
  # TUTORIAL.txt", IGG-GAMES.COM.url, PCGAMESTORRENTS.COM.url,
  # OneHack.Us.txt). The curated zip is the game/ tree alone under a
  # single root folder TowersOfBabble/ (the tom-the-postgirl IGG
  # precedent): 178,061,039 bytes, sha256
  # 34fd352a27cc75ea2137324fa0b93a10151b8d742ee702a673534f793de0d9ab,
  # 217 files, deflate members (26 stored). Per-file sha256
  # manifests of the untouched drop (222 lines) and of the curated
  # zip's extracted contents (217 lines) are byte-identical modulo the
  # five exclusions and the game/ -> TowersOfBabble/ rename. Steam
  # emu: GSE (Goldberg fork, gbe_fork) as
  # TowersOfBabble_Data/Plugins/x86_64/steam_api64.dll (10.7 MB, sha256
  # 1bc8731a...; no original Steamworks dll kept) with
  # steam_settings/ beside it (appid 4984400, build 26586714,
  # achievements, offline=0, overlay off). It replaces the Steamworks
  # API DLL itself, ships no steamclient64.dll, and is not subject to
  # the AGENTS.md lsteamclient-disable rule for steamclient-shipping
  # emu packs. No non-IPFS mirror of these bytes exists (the paid
  # Steam build is the only official source), so fallbackUrl stays
  # empty.
  src = fetchIpfs {
    cid = "bafybeihtkfci7hlvu2dcd2znxaylh7wdc2cw3zdx7v2wrudsjhmotwb5mm";
    fallbackUrl = "";
    hash = "sha256-NP01KifMdeohNzJPoLk6EBUbjXQu5wKmc1NPeT3g2as=";
    name = "towers-of-babble-igg-repack.zip";
  };
in
self.lib.mkGame { inherit lib pkgs; } {
  name = "towers-of-babble";

  inherit src;

  nativeBuildInputs = [ _7zz ];

  buildScript = ''
    mkdir -p "$out"
    7zz x -y -o"$TMPDIR/extract" "$src" > /dev/null
    cp -r "$TMPDIR/extract/TowersOfBabble/"* "$out"/
  '';

  runtime = "proton";

  executable = "TowersOfBabble.exe";

  # Unity persistentDataPath (app.info company "EHG", product
  # "TowersOfBabble") holds save.json, the game's own key-value save
  # store, plus its backups/ copies. GSE Saves is the emu's settings
  # root. The prefix registry key
  # HKCU\Software\EHG\TowersOfBabble carries only Unity's
  # Screenmanager and session values, so no registryLocations.
  saveLocations = [
    "AppData/LocalLow/EHG/TowersOfBabble"
    "AppData/Roaming/GSE Saves"
  ];

  meta = {
    description = "Towers of Babble (Everybody House Games 2026 single-player word tower-defense game, Unity 6 Mono via Proton; GSE Steam emu)";
    platforms = [ "x86_64-linux" ];
    mainProgram = "towers-of-babble";
  };
}
