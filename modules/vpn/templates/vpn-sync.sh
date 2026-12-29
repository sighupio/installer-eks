#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.
#
# vpn-sync keeps the bastion in sync with the VPN bucket and replaces the v3 cron jobs. It installs the
# OpenVPN server files from pki/vpn/, without the CA key that the instance profile cannot read, and it
# rebuilds the operator's authorized_keys from ssh/ssh-users.yml and the users' GitHub public keys.
# It runs as root from vpn-sync.timer. Every step is idempotent, so a run that finds something missing
# or half-written changes nothing and the next run retries. The PKI and the SSH keys are synced in two
# separate runs of this script, so that a failure in one does not stop the other, and set -e stops each
# of them at the first failed command.

set -euo pipefail
umask 077

# shellcheck source=/dev/null
. "${VPN_SYNC_ENV:-/etc/vpn-sync.env}"

: "${BUCKET:?BUCKET is not set}"
: "${REGION:?REGION is not set}"
: "${OPERATOR:?OPERATOR is not set}"

# Overridable for the tests only.
PKI_DIR="${VPN_SYNC_PKI_DIR:-/etc/openvpn/pki}"
HOME_ROOT="${VPN_SYNC_HOME_ROOT:-/home}"
GITHUB_URL="${VPN_SYNC_GITHUB_URL:-https://github.com}"
CHOWN="${VPN_SYNC_CHOWN:-chown}"
AWS_CLI="${VPN_SYNC_AWS_CLI:-aws}"
SNAP="${VPN_SYNC_SNAP:-snap}"
OPENVPN_UNIT="openvpn@server"

# Files that need an OpenVPN restart when they change. The CRL is read again at every new connection.
RESTART_FILES="ca.crt server.crt server.key ta.key"
# Written before one of those files is installed and removed after OpenVPN restarted, so a run that stops
# in between leaves the restart to the next run.
RESTART_MARKER="$PKI_DIR/.restart-needed"
PKI_FILES="$RESTART_FILES ca.crl"

log() {
  echo "vpn-sync: $*"
}

# fetch <key> <file>: downloads an object of the bucket. Fails on any error, missing object included
# (with only s3:GetObject, S3 answers AccessDenied for a missing object, not NotFound).
fetch() {
  "$AWS_CLI" s3api get-object --bucket "$BUCKET" --key "$1" --region "$REGION" "$2" >/dev/null
}

file_mode() {
  case "$1" in
    *.key) echo 600 ;;
    *) echo 644 ;;
  esac
}

# install_file <src> <dst> <mode>: atomic replace, same directory so that mv is a rename.
install_file() {
  local tmp
  tmp="$(dirname "$2")/.$(basename "$2").new"
  cp "$1" "$tmp"
  chmod "$3" "$tmp"
  mv -f "$tmp" "$2"
}

# sync_pki installs the OpenVPN server files. It fails when a file cannot be read or is not valid,
# except on the first boot of a new cluster, when furyctl may not have created the PKI yet, and while a
# renewal of the server certificate is halfway.
sync_pki() {
  local tmp f changed="" installed=no
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064 # tmp is local, so it is expanded now.
  trap "rm -rf '$tmp'" RETURN

  if [ -f "$PKI_DIR/ca.crt" ]; then
    installed=yes
  fi

  for f in $PKI_FILES; do
    # shellcheck disable=SC2310 # fetch is a single command and its failure is handled here.
    if ! fetch "pki/vpn/$f" "$tmp/$f" 2>"$tmp/error"; then
      if [ "$installed" = no ]; then
        log "pki/vpn/$f not readable yet, nothing installed: $(tr '\n' ' ' <"$tmp/error")"
        return 0
      fi

      log "pki/vpn/$f not readable, the installed files stay: $(tr '\n' ' ' <"$tmp/error")"
      return 1
    fi
  done

  # furyctl writes the server key first and its certificate second, so a run between the two, or after a
  # renewal that stopped there, sees a pair that does not match. Then the installed pair stays and the
  # other files are still checked and installed, so that a revocation is never held back by the pair.
  if [ "$(openssl x509 -noout -pubkey -in "$tmp/server.crt" 2>/dev/null)" != "$(openssl pkey -pubout -in "$tmp/server.key" 2>/dev/null)" ]; then
    if [ "$installed" = no ]; then
      log "server.crt and server.key do not match (renewal in progress?), nothing installed"
      return 0
    fi

    log "server.crt and server.key do not match (renewal in progress?), the installed pair stays"
    cp "$PKI_DIR/server.crt" "$tmp/server.crt"
    cp "$PKI_DIR/server.key" "$tmp/server.key"
  fi

  if ! openssl verify -CAfile "$tmp/ca.crt" "$tmp/server.crt" >/dev/null 2>&1; then
    log "server.crt is not signed by ca.crt, nothing installed"
    return 1
  fi

  # OpenVPN refuses every client when the CRL is not valid, so it must be signed by the CA and not
  # expired, and it must not revoke the server certificate.
  if ! openssl verify -crl_check -CAfile "$tmp/ca.crt" -CRLfile "$tmp/ca.crl" "$tmp/server.crt" >"$tmp/error" 2>&1; then
    log "ca.crl is not valid, nothing installed: $(tr '\n' ' ' <"$tmp/error")"
    return 1
  fi

  mkdir -p "$PKI_DIR"
  chmod 755 "$PKI_DIR"

  for f in $PKI_FILES; do
    if ! cmp -s "$tmp/$f" "$PKI_DIR/$f"; then
      case " $RESTART_FILES " in
        *" $f "*) touch "$RESTART_MARKER" ;;
      esac

      install_file "$tmp/$f" "$PKI_DIR/$f" "$(file_mode "$f")"
      changed="$changed $f"
    fi
  done

  if [ -n "$changed" ]; then
    log "updated:$changed"
  fi

  if [ -f "$RESTART_MARKER" ] || ! systemctl is-active --quiet "$OPENVPN_UNIT"; then
    log "restarting $OPENVPN_UNIT"
    systemctl enable --quiet "$OPENVPN_UNIT" || true
    systemctl restart "$OPENVPN_UNIT"
    rm -f "$RESTART_MARKER"
  fi
}

# sync_ssh rebuilds authorized_keys from the GitHub keys of the users. As in v3, it is
# conservative, and if any user's keys cannot be fetched or are not valid authorized_keys stays as it is.
sync_ssh() {
  local tmp home ids id key failed=no
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064 # tmp is local, so it is expanded now.
  trap "rm -rf '$tmp'" RETURN

  # shellcheck disable=SC2310 # fetch is a single command and its failure is handled here.
  if ! fetch "ssh/ssh-users.yml" "$tmp/ssh-users.yml" 2>"$tmp/error"; then
    log "ssh/ssh-users.yml not readable, authorized_keys unchanged: $(tr '\n' ' ' <"$tmp/error")"
    return 1
  fi

  home="$HOME_ROOT/$OPERATOR"
  if [ ! -d "$home" ]; then
    log "home of $OPERATOR not found, authorized_keys unchanged"
    return 1
  fi

  # The installer writes the file with one "    user_id: <id>" line per user.
  ids="$(sed -n 's/^[[:space:]-]*user_id:[[:space:]]*["'\'']\{0,1\}\([^"'\'' ]*\).*$/\1/p' "$tmp/ssh-users.yml")"

  : >"$tmp/authorized_keys"

  for id in $ids; do
    if ! printf '%s' "$id" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$'; then
      log "invalid GitHub user id '$id'"
      failed=yes
      continue
    fi

    if ! curl -fsS --max-time 10 --retry 2 "$GITHUB_URL/$id.keys" -o "$tmp/$id.keys"; then
      log "cannot fetch the keys of $id"
      failed=yes
      continue
    fi

    # Every line must be a public key, so that nothing else ends up in authorized_keys.
    while IFS= read -r key || [ -n "$key" ]; do
      [ -n "$key" ] || continue
      printf '%s\n' "$key" >"$tmp/key.pub"

      if ! ssh-keygen -l -f "$tmp/key.pub" >/dev/null 2>&1; then
        log "invalid public key of $id"
        failed=yes
      fi
    done <"$tmp/$id.keys"

    {
      echo "#### $id"
      cat "$tmp/$id.keys"
      # GitHub does not always end the list with a newline.
      [ -z "$(tail -c 1 "$tmp/$id.keys")" ] || echo
    } >>"$tmp/authorized_keys"
  done

  if [ "$failed" = yes ]; then
    log "errors found, authorized_keys unchanged as in the conservative behaviour"
    return 1
  fi

  mkdir -p "$home/.ssh"
  chmod 700 "$home/.ssh"
  "$CHOWN" "$OPERATOR:" "$home/.ssh"

  if ! cmp -s "$tmp/authorized_keys" "$home/.ssh/authorized_keys"; then
    cp "$tmp/authorized_keys" "$home/.ssh/.authorized_keys.new"
    chmod 600 "$home/.ssh/.authorized_keys.new"
    "$CHOWN" "$OPERATOR:" "$home/.ssh/.authorized_keys.new"
    mv -f "$home/.ssh/.authorized_keys.new" "$home/.ssh/authorized_keys"
    log "authorized_keys updated"
  fi
}

case "${1:-}" in
  pki)
    sync_pki
    exit 0
    ;;
  ssh)
    sync_ssh
    exit 0
    ;;
esac

# cloud-init installs the aws CLI only once, at the first boot. When that failed, for example because the
# snap store could not be reached, every run tries again, so the VPN instance recovers on its own.
if ! command -v "$AWS_CLI" >/dev/null 2>&1; then
  log "the aws CLI is missing, installing it"

  if ! "$SNAP" install aws-cli --classic; then
    log "the aws CLI could not be installed, nothing synced"
    exit 1
  fi
fi

rc=0
bash "$0" pki || rc=1
bash "$0" ssh || rc=1
exit "$rc"
