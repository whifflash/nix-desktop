# Behavioural test for smime-cert-from-mbox, run by `nix flake check`.
#
# Builds a throwaway CA, signs mails with it, and runs the script with an EMPTY
# PATH apart from its own runtimeInputs — a tool missing from ./package.nix
# fails here rather than on a user's machine. openssl below is only for making
# the fixtures; the script under test does not see it.
{
  runCommand,
  openssl,
  smime-cert-from-mbox,
}:
runCommand "smime-cert-from-mbox-test" { nativeBuildInputs = [ openssl ]; } ''
  set -euo pipefail
  fp() { openssl x509 -in "$1" -noout -fingerprint -sha256; }
  fail() { echo "FAIL: $*" >&2; exit 1; }

  # ── fixtures: CA → alice, bob (end-entity certs carrying an email address) ──
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout ca.key -out ca.pem -days 2 -subj "/CN=Test CA" \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign 2>/dev/null
  for who in alice bob; do
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
      -keyout $who.key -out $who.csr -subj "/CN=$who" 2>/dev/null
    printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=emailProtection\nsubjectAltName=email:%s@example.org\n' \
      $who >$who.ext
    openssl x509 -req -in $who.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
      -days 2 -extfile $who.ext -out $who.pem 2>/dev/null
  done

  # Detached (multipart/signed). The second body line is the case an mbox
  # writer escapes to ">From …", which breaks the signature until undone.
  printf 'Hello from alice\nFrom here on, mbox writers escape this line.\n' >alice.txt
  openssl cms -sign -text -in alice.txt -signer alice.pem -inkey alice.key \
    -certfile ca.pem -from alice@example.org -to me@example.org -subject detached -out alice.eml
  # Opaque (application/pkcs7-mime).
  printf 'Hello from bob\n' >bob.txt
  openssl cms -sign -nodetach -text -in bob.txt -signer bob.pem -inkey bob.key \
    -certfile ca.pem -from bob@example.org -to me@example.org -subject opaque -out bob.eml
  printf 'From: nobody@example.org\nSubject: plain\n\nnot signed\n' >plain.eml
  sed 's/Hello from alice/Hullo from alice/' alice.eml >tampered.eml

  {
    echo "From alice@example.org Thu Nov 20 10:00:00 2026"
    sed 's/^From />From /' alice.eml
    echo
    echo "From nobody@example.org Thu Nov 20 10:01:00 2026"
    cat plain.eml
    echo
    echo "From bob@example.org Thu Nov 20 10:02:00 2026"
    cat bob.eml
  } >inbox.mbox

  # Fixture sanity: the escaping really breaks alice's signature, so case 1
  # only passes if the script's unescape retry works.
  grep -q '^>From here on' inbox.mbox || fail "fixture: body line not escaped"
  sed 's/^From />From /' alice.eml >alice-escaped.eml
  if openssl cms -verify -inform SMIME -noverify -in alice-escaped.eml -out /dev/null 2>/dev/null; then
    fail "fixture: escaped message should not verify as-is"
  fi

  run() {
    env -i PATH=/var/empty HOME="$PWD" TMPDIR="$TMPDIR" \
      ${smime-cert-from-mbox}/bin/smime-cert-from-mbox "$@"
  }

  # ── 1. mbox: escaped detached signature, unsigned mail, opaque signature ──
  run -o out1 inbox.mbox >log1 || { cat log1; fail "mbox run exited non-zero"; }
  cat log1
  [ "$(fp out1/alice@example.org.pem)" = "$(fp alice.pem)" ] || fail "alice cert wrong or missing"
  [ "$(fp out1/bob@example.org.pem)" = "$(fp bob.pem)" ] || fail "bob cert wrong or missing"
  [ "$(ls out1 | wc -l)" -eq 2 ] || fail "expected exactly 2 certificates in out1"
  [ "$(grep -c 'message [13]: signature verified$' log1)" -eq 2 ] || fail "both signatures should verify"
  grep -q 'message 2: not an S/MIME message' log1 || fail "unsigned mail not reported"

  # ── 2. tampered .eml (no envelope line): fallback to embedded certs, CA dropped ──
  run -o out2 tampered.eml >log2 || { cat log2; fail "tampered run exited non-zero"; }
  cat log2
  [ "$(fp out2/alice@example.org.pem)" = "$(fp alice.pem)" ] || fail "fallback missed alice"
  [ "$(ls out2 | wc -l)" -eq 1 ] || fail "fallback must skip the CA certificate"
  grep -q 'signature NOT verified' log2 || fail "fallback not flagged as unverified"

  # ── 3. nothing signed → exit 1, nothing written ──
  if run -o out3 plain.eml >log3 2>&1; then fail "unsigned input should exit 1"; fi
  [ ! -e out3 ] || [ -z "$(ls out3)" ] || fail "unsigned input wrote files"

  # ── 4. re-run into the same directory: nothing overwritten or duplicated ──
  run -o out1 inbox.mbox >log4
  [ "$(grep -c 'already saved' log4)" -eq 2 ] || fail "re-run should report already saved"
  [ "$(ls out1 | wc -l)" -eq 2 ] || fail "re-run duplicated certificates"

  # ── 5. CLI contract ──
  run -h | grep -q '^Usage: smime-cert-from-mbox' || fail "-h"
  if run >/dev/null 2>&1; then fail "no arguments should fail"; fi

  touch $out
''
