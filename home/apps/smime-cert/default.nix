{
  config,
  lib,
  pkgs,
  ...
}:
{
  options.dynamic.smimeCert.enable =
    lib.mkEnableOption "smime-cert-from-mbox (S/MIME signer certificate from a signed mail)"
    // {
      default = true;
    };

  config = lib.mkIf config.dynamic.smimeCert.enable {
    home.packages = [ (pkgs.callPackage ./package.nix { }) ];
  };
}
