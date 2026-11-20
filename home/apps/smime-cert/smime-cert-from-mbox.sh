# smime-cert-from-mbox — save the signer's S/MIME certificate from signed mail
# so it can be imported into Evolution or Thunderbird.
#
# Packaged by writeShellApplication (./package.nix), which adds the shebang,
# `set -euo pipefail` and a PATH holding exactly the tools declared there.

usage() {
  cat <<'EOF'
Usage: smime-cert-from-mbox [-o DIR] [-k KEY] MAILFILE...

Save the signer's S/MIME certificate from signed emails, ready to import into a
mail client as a contact ("People") certificate.

MAILFILE is an mbox or a single .eml message; every message in it is checked.
  Evolution:   select the signed mail, File → Save as mbox…
  Thunderbird: open the signed mail, File → Save As → File… (.eml)

Options:
  -o DIR   write the certificates to DIR (default: the current directory)
  -k KEY   your own private key, to open mail that is encrypted as well as
           signed: the signature is inside the encryption. A PKCS#12 backup
           (.p12/.pfx) or a PEM key; the passphrase is asked once (the
           SMIME_KEY_PASSPHRASE variable overrides, for scripts).
             Evolution:   Preferences → Certificates → Your Certificates → Backup
             Thunderbird: Manage Certificates → Your Certificates → Backup
           Delete that backup again afterwards.
  -h       show this help

Each certificate is written as <email>.pem, and its subject, issuer, validity
and SHA-256 fingerprint are printed. A valid signature only proves the mail was
signed with that certificate, not whose it is: compare the fingerprint with the
sender over another channel before relying on it.

Import:
  Evolution:   Edit → Preferences → Certificates → Contact Certificates → Import
  Thunderbird: Settings → Privacy & Security → Manage Certificates → People → Import
EOF
}

die() {
  echo "smime-cert-from-mbox: $*" >&2
  exit 2
}

# One file per message, written as "$2"NNNN.eml. In an mbox every message
# starts with a "From " envelope line that is not part of the message and breaks
# the MIME parse, so it is dropped. A file that does not START with one is a
# single .eml and is taken whole — splitting it on a body line that happens to
# begin with "From " would corrupt it.
split_messages() {
  awk -v pfx="$2" '
    NR == 1 { mbox = /^From /; if (!mbox) out = sprintf("%s%04d.eml", pfx, ++n) }
    mbox && /^From / { if (out) close(out); out = sprintf("%s%04d.eml", pfx, ++n); next }
    { print > out }
  ' "$1"
}

# mbox writers escape body lines beginning with "From " as ">From " (mboxrd adds
# one more ">" per level). Only a second attempt: mboxo writers leave a genuine
# ">From " alone, so undoing it can be wrong too.
unescape_from() {
  awk '/^>+From / { sub(/^>/, "") } { print }' "$1"
}

# Split a PEM bundle into one file per certificate, written as "$2"NN.pem.
split_pem() {
  awk -v pfx="$2" '
    /-----BEGIN CERTIFICATE-----/ { out = sprintf("%s%02d.pem", pfx, ++n) }
    out { print > out }
    /-----END CERTIFICATE-----/ { close(out); out = "" }
  ' "$1"
}

# CMS content type of an S/MIME message (pkcs7-signedData, pkcs7-envelopedData,
# id-smime-ct-authEnvelopedData, …); empty if it is not S/MIME at all. awk stops
# at the first match, cutting short a -print that would dump the whole payload;
# the SIGPIPE that gives openssl is expected, hence the `|| true`.
cms_type() {
  openssl cms -cmsout -print -noout -inform SMIME -in "$1" 2>/dev/null |
    awk '/contentType:/ { print $2; exit }' || true
}

# Passphrases reach openssl on a file descriptor (-passin fd:3), never on the
# command line.
#
# Everything that reads the -k key loads OpenSSL's legacy provider too: .p12
# backups from NSS-based clients often use RC2-40/3DES, which OpenSSL 3 refuses
# otherwise ("unsupported") — a right passphrase would look wrong.
legacy=(-provider default -provider legacy)

# True if the -k key opens with passphrase $1 (a PEM/DER key or a PKCS#12).
key_opens() {
  openssl pkey "${legacy[@]}" -in "$key" -noout -passin fd:3 3<<<"$1" 2>/dev/null ||
    openssl pkcs12 "${legacy[@]}" -in "$key" -noout -passin fd:3 3<<<"$1" 2>/dev/null
}

# Make sure key_pass opens the -k key: tried as known so far (none at all
# unless SMIME_KEY_PASSPHRASE is set — a PEM key may have none), else asked on
# the terminal once. The outcome is remembered for the remaining messages.
unlock_key() {
  case $key_state in
  open) return 0 ;;
  failed) return 1 ;;
  esac
  key_state=failed
  if key_opens "${key_pass-}"; then
    key_state=open
    return 0
  fi
  if [ -n "${key_pass+set}" ]; then
    echo "smime-cert-from-mbox: the passphrase does not open $key" >&2
    return 1
  fi
  if ! (: </dev/tty) 2>/dev/null; then
    echo "smime-cert-from-mbox: $key needs a passphrase, but there is no terminal to ask on; set SMIME_KEY_PASSPHRASE" >&2
    return 1
  fi
  IFS= read -rs -p "Passphrase for $key: " key_pass </dev/tty || key_pass=""
  echo >&2
  if ! key_opens "$key_pass"; then
    echo "smime-cert-from-mbox: wrong passphrase for $key" >&2
    return 1
  fi
  key_state=open
}

# Decrypt message $1 to $2 with the unlocked key. The plaintext stays in $work
# (mode 0700), which is removed on exit.
decrypt() {
  openssl cms -decrypt "${legacy[@]}" -inform SMIME -in "$1" -inkey "$key" -passin fd:3 \
    -out "$2" 3<<<"${key_pass-}" 2>/dev/null
}

fingerprint() {
  local fp
  fp=$(openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null) || return 1
  echo "${fp#*=}"
}

# Write one certificate to $outdir as <email>.pem (falling back to its CN) and
# describe it. $2 says whether the message signature checked out.
save_cert() {
  local cert=$1 status=$2 fp email subj name dest
  fp=$(fingerprint "$cert")
  email=$(openssl x509 -in "$cert" -noout -email)
  name=${email%%$'\n'*}
  if [ -z "$name" ]; then
    subj=$(openssl x509 -in "$cert" -noout -subject -nameopt RFC2253)
    if [[ $subj =~ CN=([^,]+) ]]; then name=${BASH_REMATCH[1]}; fi
  fi
  name=${name:-certificate}
  name=${name//[^A-Za-z0-9@._+-]/_}

  dest=$outdir/$name.pem
  # Never overwrite a different certificate: a second one for the same address
  # (renewed, or a second key) gets its fingerprint appended.
  if [ -e "$dest" ] && [ "$(fingerprint "$dest" || true)" != "$fp" ]; then
    local short=${fp//:/}
    dest=$outdir/$name-${short:0:12}.pem
  fi
  if [ -e "$dest" ] && [ "$(fingerprint "$dest" || true)" = "$fp" ]; then
    echo "  $dest: already saved (same certificate)"
    return 0
  fi

  openssl x509 -in "$cert" -out "$dest"
  echo "  saved $dest ($status)"
  openssl x509 -in "$dest" -noout -subject -issuer -email -dates -fingerprint -sha256 |
    awk '{ print "    " $0 }'
  if ! openssl x509 -in "$dest" -noout -checkend 0 >/dev/null; then
    echo "    WARNING: this certificate has expired"
  fi
}

# Find and save the signer certificate(s) of one message. $3 is the nesting
# depth: an encrypted message is decrypted and its content processed again.
process_message() {
  local msg=$1 label=$2 depth=${3:-0} d ct try bundle="" status="" c bc
  d=$(mktemp -d "$work/msg.XXXXXX")

  ct=$(cms_type "$msg")
  case $ct in
  "")
    if [ "$depth" -gt 0 ]; then
      echo "$label: encrypted but not signed, so no certificate inside"
    else
      echo "$label: not an S/MIME message, skipped"
    fi
    return 0
    ;;
  *EnvelopedData | *envelopedData)
    # Encrypted (signed-then-encrypted is the usual order): any signature and
    # its certificate are inside, unreadable without the recipient's key.
    if [ -z "$key" ]; then
      echo "$label: encrypted; the signature is inside, pass your own key with -k to open it"
      return 0
    fi
    if [ "$depth" -ge 2 ]; then
      echo "$label: encrypted more than twice over, skipped"
      return 0
    fi
    if ! unlock_key; then
      echo "$label: encrypted, and $key could not be opened, skipped"
      return 0
    fi
    if ! decrypt "$msg" "$d/decrypted.eml"; then
      echo "$label: could not decrypt: not encrypted to $key"
      return 0
    fi
    process_message "$d/decrypted.eml" "$label (decrypted)" $((depth + 1))
    return 0
    ;;
  esac

  # -noverify skips the certificate CHAIN check (whose CA vouches for it), not
  # the signature: success means this message was signed with the key of the
  # certificate written to signers.pem.
  unescape_from "$msg" >"$d/unescaped.eml"
  for try in "$msg" "$d/unescaped.eml"; do
    if openssl cms -verify -inform SMIME -noverify -in "$try" \
      -signer "$d/signers.pem" -out /dev/null 2>/dev/null; then
      bundle=$d/signers.pem status="signature verified"
      break
    fi
  done

  if [ -z "$bundle" ]; then
    # The signature does not check out (altered message, or mangled on export).
    # The certificates embedded in the message can still be read, but nothing
    # ties them to this signature any more, and they may include CAs.
    if openssl cms -cmsout -inform SMIME -in "$msg" -noout \
      -certsout "$d/embedded.pem" 2>/dev/null && [ -s "$d/embedded.pem" ]; then
      bundle=$d/embedded.pem status="signature NOT verified"
      echo "$label: signature does not verify; using the certificates embedded in the message"
    else
      echo "$label: signed, but the signature carries no certificate, skipped"
      return 0
    fi
  else
    echo "$label: $status"
  fi

  split_pem "$bundle" "$d/cert-"
  for c in "$d"/cert-*.pem; do
    [ -e "$c" ] || continue
    if [ "$bundle" = "$d/embedded.pem" ]; then
      bc=$(openssl x509 -in "$c" -noout -ext basicConstraints 2>/dev/null) || bc=""
      case $bc in *CA:TRUE*) continue ;; esac # an issuing CA, not the sender
    fi
    save_cert "$c" "$status"
    found=1
  done
}

outdir=. key="" key_state=""
while getopts ':o:k:h' opt; do
  case $opt in
  o) outdir=$OPTARG ;;
  k) key=$OPTARG ;;
  h)
    usage
    exit 0
    ;;
  :) die "option -$OPTARG needs an argument" ;;
  *) die "unknown option -$OPTARG (see -h)" ;;
  esac
done
shift $((OPTIND - 1))
if [ $# -eq 0 ]; then
  usage >&2
  exit 2
fi
for f in "$@"; do
  [ -f "$f" ] && [ -r "$f" ] || die "cannot read $f"
done
if [ -n "$key" ] && ! [ -r "$key" ]; then die "cannot read key $key"; fi
if [ -n "${SMIME_KEY_PASSPHRASE+set}" ]; then key_pass=$SMIME_KEY_PASSPHRASE; fi
mkdir -p -- "$outdir"

work=$(mktemp -d)
trap 'rm -rf -- "${work:?}"' EXIT

found=0
for mailfile in "$@"; do
  d=$(mktemp -d "$work/file.XXXXXX")
  split_messages "$mailfile" "$d/msg-"
  msgs=("$d"/msg-*.eml)
  if [ ! -e "${msgs[0]}" ]; then
    echo "$mailfile: no messages found"
    continue
  fi
  for m in "${msgs[@]}"; do
    label=$mailfile
    if [ ${#msgs[@]} -gt 1 ]; then
      i=${m##*msg-}
      label="$mailfile, message $((10#${i%.eml}))"
    fi
    process_message "$m" "$label"
  done
done

if [ "$found" -eq 0 ]; then
  echo "No S/MIME signer certificate found." >&2
  exit 1
fi
cat <<'EOF'

Import the .pem file as a contact certificate:
  Evolution:   Edit → Preferences → Certificates → Contact Certificates → Import
  Thunderbird: Settings → Privacy & Security → Manage Certificates → People → Import
EOF
