# smime-cert-from-mbox: save the signer's S/MIME certificate from a signed mail
# (mbox or .eml) for import into Evolution or Thunderbird.
#
# runtimeInputs is the script's COMPLETE tool set: ./test.nix runs it with
# nothing else on PATH, so a missing dependency fails `nix flake check` instead
# of a user's import. writeShellApplication also shellchecks it at build time.
{
  writeShellApplication,
  coreutils,
  gawk,
  openssl,
}:
writeShellApplication {
  name = "smime-cert-from-mbox";
  runtimeInputs = [
    coreutils # mktemp, mkdir, rm
    gawk # splitting mbox files and PEM bundles
    openssl # cms -verify / -cmsout, x509
  ];
  text = builtins.readFile ./smime-cert-from-mbox.sh;
  meta.description = "Save the signer's S/MIME certificate from a signed mail for import into a mail client";
}
