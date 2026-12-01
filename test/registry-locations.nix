# Round-trip check for mkGame's `registryLocations`
# (lib/registry-locations.sh, wired by lib/proton.nix).
#
# Runs the real strom-registry-locations tool against synthetic
# user.reg files, without wine, and asserts:
#
#   1. save copies the listed key and its subkeys (escaped backslashes,
#      spaces, an escaped "]" in a name, multi-line hex values) and
#      nothing else: not a sibling sharing the key as a name prefix,
#      not an unrelated key.
#   2. restore into a fresh prefix (no user.reg) writes a valid header
#      plus exactly the saved sections; a second restore adds nothing.
#   3. launch against a prefix that already holds the key leaves
#      user.reg untouched (prefix wins) and refreshes the saved copy
#      from it; save with the key absent keeps the previous copy.
#   4. matching is case-insensitive, like the registry.
#
# Plus, at evaluation time through the real mkGame lib: a proton game
# with registryLocations runs the tool from proton's pre/post hooks,
# and a non-proton game with registryLocations fails evaluation.
{
  lib,
  pkgs,
  mkGame,
}:
let
  tool = pkgs.callPackage ../lib/registry-locations.nix { };
  fixture =
    runtime:
    mkGame {
      name = "registry-locations-fixture";
      dataArchive = {
        cid = "bafybeifixturesyntheticregistrylocationscid";
        sha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
        size = 1;
        fileName = "fixture.zip";
        rootFolder = "Fixture";
      };
      inherit runtime;
      executable = "game.exe";
      saveLocations = [ ];
      registryLocations = [ "Software\\Fixture Vendor\\Game One" ];
      meta = {
        description = "registryLocations fixture";
        platforms = [ "x86_64-linux" ];
      };
    };
  proton = (fixture "proton").proton;
  hooksOk =
    lib.hasInfix "strom-registry-locations launch" proton.preHook
    && lib.hasInfix "strom-registry-locations save" proton.postHook
    && lib.hasInfix "'Software\\Fixture Vendor\\Game One'" proton.preHook;
  nonProtonRejected =
    !(builtins.tryEval (builtins.deepSeq (fixture "custom").bwrap.overlay.lowers true)).success;
in
lib.throwIfNot hooksOk
  "registry-locations: proton pre/post hooks do not run strom-registry-locations with the listed key"
  (
    lib.throwIfNot nonProtonRejected
      "registry-locations: a non-proton game with registryLocations evaluated without error"
      (
        pkgs.runCommand "registry-locations-check" { nativeBuildInputs = [ pkgs.diffutils ]; } ''
          set -euo pipefail
          t=${tool}/bin/strom-registry-locations
          key='Software\Fixture Vendor\Game One'
          fail() { echo "registry-locations: $*" >&2; exit 1; }

          mkdir pfx state fresh
          cat > pfx/user.reg <<'EOF'
          WINE REGISTRY Version 2
          ;; All keys relative to \\User\\S-1-5-21-0-0-0-1000

          #arch=win64

          [Software\\Fixture Vendor\\Game One] 1796119860
          #time=1dd817c43d25c2e
          "settings_h1"=hex:7b,22,61,22,\
            3a,31,7d,00

          [Software\\Fixture Vendor\\Game One\\Sub Key \] x] 1796119861
          "v"=dword:00000001

          [Software\\Fixture Vendor\\Game One Two] 1796119862
          "sibling"="no"

          [Software\\Wine] 1796119863
          "Version"="win10"
          EOF
          cp pfx/user.reg pfx/user.reg.orig

          # 1. save
          $t save pfx/user.reg state/r.reg "$key"
          grep -qF '[Software\\Fixture Vendor\\Game One] 1796119860' state/r.reg || fail "save missed the key"
          grep -qF '[Software\\Fixture Vendor\\Game One\\Sub Key \] x]' state/r.reg || fail "save missed the subkey"
          grep -qF '  3a,31,7d,00' state/r.reg || fail "save dropped a continuation line"
          ! grep -qF 'Game One Two' state/r.reg || fail "save took a name-prefix sibling"
          ! grep -qF 'Software\\Wine' state/r.reg || fail "save took an unrelated key"
          cmp pfx/user.reg pfx/user.reg.orig || fail "save modified user.reg"

          # 2. restore into a fresh prefix, twice
          $t restore fresh/user.reg state/r.reg "$key"
          head -n1 fresh/user.reg | grep -qx 'WINE REGISTRY Version 2' || fail "fresh user.reg lacks the header"
          grep -c '^\[' fresh/user.reg | grep -qx 2 || fail "fresh restore wrote the wrong number of sections"
          grep -qF '"settings_h1"=hex:7b,22,61,22,\' fresh/user.reg || fail "fresh restore lost the value"
          cp fresh/user.reg fresh/once
          $t restore fresh/user.reg state/r.reg "$key"
          cmp fresh/user.reg fresh/once || fail "second restore was not a no-op"

          # 3. prefix wins on launch; save keeps the old copy when absent
          sed -i 's/"v"=dword:00000001/"v"=dword:00000002/' pfx/user.reg
          cp pfx/user.reg pfx/live
          $t launch pfx/user.reg state/r.reg "$key"
          cmp pfx/user.reg pfx/live || fail "launch modified a prefix that holds the key"
          grep -qF '"v"=dword:00000002' state/r.reg || fail "launch did not refresh the saved copy from the prefix"
          printf 'WINE REGISTRY Version 2\n\n[Software\\\\Wine] 1\n"Version"="win10"\n' > pfx/user.reg
          cp state/r.reg state/before
          $t save pfx/user.reg state/r.reg "$key"
          cmp state/r.reg state/before || fail "save with the key absent changed the saved copy"
          $t launch pfx/user.reg state/r.reg "$key"
          grep -qF '"v"=dword:00000002' pfx/user.reg || fail "launch did not restore into a prefix lacking the key"
          grep -qF '"Version"="win10"' pfx/user.reg || fail "restore lost existing user.reg content"

          # 4. case-insensitive key match
          mkdir ci
          $t save pfx/user.reg ci/r.reg 'software\FIXTURE VENDOR\game one'
          grep -qF '[Software\\Fixture Vendor\\Game One]' ci/r.reg || fail "case-insensitive match failed"

          touch $out
        ''
      )
  )
