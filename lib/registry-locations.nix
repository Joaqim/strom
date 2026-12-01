{
  writeShellApplication,
  gawk,
  coreutils,
}:
writeShellApplication {
  name = "strom-registry-locations";
  runtimeInputs = [
    gawk
    coreutils
  ];
  text = builtins.readFile ./registry-locations.sh;
}
