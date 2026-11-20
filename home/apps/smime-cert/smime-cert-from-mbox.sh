# smime-cert-from-mbox — save the signer's S/MIME certificate from signed mail
# so it can be imported into Evolution or Thunderbird.
#
# Packaged by writeShellApplication (./package.nix), which adds the shebang,
# `set -euo pipefail` and a PATH holding exactly the tools declared there.

usage() {
  cat <<'EOF'
Usage: smime-cert-from-mbox [-o DIR] MAILFILE...

Save the signer's S/MIME certificate from signed emails, ready to import into a
mail client as a contact ("People") certificate.

MAILFILE is an mbox or a single .eml message; every message in it is checked.
  Evolution:   select the signed mail, File → Save as mbox…
  Thunderbird: open the signed mail, File → Save As → File… (.eml)

Options:
  -o DIR   write the certificates to DIR (default: the current directory)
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

# Find and save the signer certificate(s) of one message.
process_message() {
  local msg=$1 label=$2 d try bundle="" status="" c bc
  d=$(mktemp -d "$work/msg.XXXXXX")

  if ! openssl cms -cmsout -inform SMIME -in "$msg" -noout 2>/dev/null; then
    echo "$label: not an S/MIME message, skipped"
    return 0
  fi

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
      echo "$label: S/MIME but carries no certificate (encrypted rather than signed?), skipped"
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

outdir=.
while getopts ':o:h' opt; do
  case $opt in
  o) outdir=$OPTARG ;;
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
