#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.
#
# Local tests of templates/vpn-sync.sh, with fake aws, curl and systemctl on PATH and a temporary root.
# No AWS, no GitHub, no root needed. Needs bash, openssl 3 and ssh-keygen. Run: ./modules/vpn/tests/vpn-sync-test.sh

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${VPN_SYNC_SCRIPT:-$HERE/../templates/vpn-sync.sh}"
WORK="$(mktemp -d)"
trap '[ -n "${KEEP_WORK:-}" ] || rm -rf "$WORK"' EXIT

FAILS=0
PASSES=0

ok() {
  PASSES=$((PASSES + 1))
  echo "ok   - $1"
}

ko() {
  FAILS=$((FAILS + 1))
  echo "FAIL - $1"
}

check() {
  local desc="$1"
  shift

  if "$@"; then ok "$desc"; else ko "$desc"; fi
}

mode_of() {
  if stat -c %a "$1" >/dev/null 2>&1; then stat -c %a "$1"; else stat -f %Lp "$1"; fi
}

# --- fakes -------------------------------------------------------------------------------------------

mkdir -p "$WORK/bin"

cat >"$WORK/bin/aws" <<'EOF'
#!/usr/bin/env bash
# aws s3api get-object --bucket B --key K --region R FILE
key= out=
shift 2
while [ $# -gt 0 ]; do
  case "$1" in
    --key) key="$2"; shift 2 ;;
    --bucket | --region) shift 2 ;;
    *) out="$1"; shift ;;
  esac
done
if [ ! -f "$FAKE_BUCKET/$key" ]; then
  echo "An error occurred (AccessDenied) when calling the GetObject operation: Access Denied" >&2
  exit 254
fi
cp "$FAKE_BUCKET/$key" "$out"
echo '{"ContentLength": 1}'
EOF

cat >"$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
url= out=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --max-time | --retry) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
id="$(basename "$url")"
[ -f "$FAKE_GITHUB/$id" ] || exit 22
cp "$FAKE_GITHUB/$id" "$out"
EOF

cat >"$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_SYSTEMCTL_LOG"
case "$1" in
  is-active) [ -f "$FAKE_ACTIVE" ] ;;
  restart) [ -z "${FAKE_RESTART_FAIL:-}" ] || exit 1; touch "$FAKE_ACTIVE" ;;
  *) exit 0 ;;
esac
EOF

# snap installs the fake aws CLI under the name in VPN_SYNC_AWS_CLI, or fails when FAKE_SNAP_FAIL is set,
# as when the snap store cannot be reached.
cat >"$WORK/bin/snap" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_SNAP_LOG"
if [ -n "${FAKE_SNAP_FAIL:-}" ]; then
  echo "error: unable to contact snap store" >&2
  exit 1
fi
/bin/cp "$(dirname "$0")/aws" "$(dirname "$0")/$VPN_SYNC_AWS_CLI"
EOF

# cp fails on the files whose name contains FAKE_CP_FAIL, as with a full disk.
cat >"$WORK/bin/cp" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_CP_FAIL:-}" ]; then
  case "${*: -1}" in
    *"$FAKE_CP_FAIL"*) echo "cp: No space left on device" >&2; exit 1 ;;
  esac
fi
exec /bin/cp "$@"
EOF

chmod +x "$WORK/bin/"*

# --- PKI material --------------------------------------------------------------------------------------

pki() {
  local d="$WORK/pki"
  mkdir -p "$d"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/ca.key" -out "$d/ca.crt" -days 2 -subj "/CN=openvpn" 2>/dev/null
  for n in server1 server2; do
    openssl req -newkey rsa:2048 -nodes -keyout "$d/$n.key" -out "$d/$n.csr" -subj "/CN=server" 2>/dev/null
    openssl x509 -req -in "$d/$n.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial -out "$d/$n.crt" -days 2 2>/dev/null
  done
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/other-ca.key" -out "$d/other-ca.crt" -days 2 -subj "/CN=other" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -keyout "$d/foreign.key" -out "$d/foreign.csr" -subj "/CN=server" 2>/dev/null
  openssl x509 -req -in "$d/foreign.csr" -CA "$d/other-ca.crt" -CAkey "$d/other-ca.key" -CAcreateserial -out "$d/foreign.crt" -days 2 2>/dev/null

  # CRLs: crl1 and crl2 are valid (crl2 revokes a client), the others must be refused.
  openssl req -newkey rsa:2048 -nodes -keyout "$d/client.key" -out "$d/client.csr" -subj "/CN=client" 2>/dev/null
  openssl x509 -req -in "$d/client.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial -out "$d/client.crt" -days 2 2>/dev/null
  crl "$d/ca" crl1
  openssl ca -config "$d/ca.cnf" -revoke "$d/client.crt" 2>/dev/null
  crl "$d/ca" crl2
  openssl ca -config "$d/ca.cnf" -revoke "$d/server1.crt" 2>/dev/null
  crl "$d/ca" crl-server-revoked
  crl "$d/other-ca" crl-foreign
  crl "$d/ca" crl-expired -crl_lastupdate 20200101000000Z -crl_nextupdate 20200102000000Z
  echo "not a crl" >"$d/crl-garbage.pem"

  # SSH public keys.
  ssh-keygen -q -t ed25519 -N "" -C alice -f "$d/alice"
  ssh-keygen -q -t ed25519 -N "" -C bob -f "$d/bob"
}

# crl <ca> <name> [options]: writes <name>.pem, a CRL of the CA <ca>.crt with its current revocations.
crl() {
  local ca="$1" name="$2"
  shift 2
  if [ ! -f "$ca.cnf" ]; then
    : >"$ca.index"
    printf '[ca]\ndefault_ca=d\n[d]\ndatabase=%s.index\ncertificate=%s.crt\nprivate_key=%s.key\ndefault_md=sha256\ndefault_crl_days=3650\n' "$ca" "$ca" "$ca" >"$ca.cnf"
  fi
  openssl ca -config "$ca.cnf" -gencrl -out "$WORK/pki/$name.pem" "$@" 2>/dev/null
}

pki

# --- environment for each case -------------------------------------------------------------------------

setup() {
  CASE="$WORK/case-$1"
  mkdir -p "$CASE/bucket/pki/vpn" "$CASE/bucket/ssh" "$CASE/github" "$CASE/root/pki" "$CASE/home/sighup"

  export FAKE_BUCKET="$CASE/bucket"
  export FAKE_GITHUB="$CASE/github"
  export FAKE_SYSTEMCTL_LOG="$CASE/systemctl.log"
  export FAKE_ACTIVE="$CASE/active"
  export VPN_SYNC_ENV="$CASE/vpn-sync.env"
  export VPN_SYNC_PKI_DIR="$CASE/root/pki"
  export VPN_SYNC_HOME_ROOT="$CASE/home"
  export VPN_SYNC_GITHUB_URL="https://github.example"
  export VPN_SYNC_CHOWN=true
  export PATH="$WORK/bin:$PATH"

  printf 'BUCKET=b\nREGION=eu-west-1\nOPERATOR=sighup\n' >"$VPN_SYNC_ENV"
  : >"$FAKE_SYSTEMCTL_LOG"
}

bucket_pki() {
  local b="$FAKE_BUCKET/pki/vpn"
  cp "$WORK/pki/ca.crt" "$b/ca.crt"
  cp "$WORK/pki/${1:-server1}.crt" "$b/server.crt"
  cp "$WORK/pki/${1:-server1}.key" "$b/server.key"
  cp "$WORK/pki/crl1.pem" "$b/ca.crl"
  echo "ta-1" >"$b/ta.key"
}

bucket_users() {
  {
    echo "users:"
    for u in "$@"; do
      printf '  - name: %s\n    user_id: %s\n' "$u" "$u"
    done
  } >"$FAKE_BUCKET/ssh/ssh-users.yml"
}

run_sync() {
  RC=0
  bash "$SCRIPT" >"$CASE/out.log" 2>&1 || RC=$?
  cat "$CASE/out.log" >>"$CASE/all.log"
}

restarts() {
  grep -c '^restart ' "$FAKE_SYSTEMCTL_LOG" || true
}

# --- cases ---------------------------------------------------------------------------------------------

echo "# files missing in the bucket"
setup missing
bucket_users alice
cp "$WORK/pki/alice.pub" "$FAKE_GITHUB/alice.keys"
run_sync
check "exit 0 on the first boot, before furyctl creates the PKI" [ "$RC" = 0 ]
check "nothing installed" [ ! -e "$VPN_SYNC_PKI_DIR/ca.crt" ]
check "OpenVPN not started" [ "$(restarts)" = 0 ]
check "the CA key is never requested" [ ! -e "$VPN_SYNC_PKI_DIR/ca.key" ]

echo "# files present"
setup present
bucket_pki
cp "$WORK/pki/ca.key" "$FAKE_BUCKET/pki/vpn/ca.key"
bucket_users alice bob
cp "$WORK/pki/alice.pub" "$FAKE_GITHUB/alice.keys"
printf '%s' "$(cat "$WORK/pki/bob.pub")" >"$FAKE_GITHUB/bob.keys"
run_sync
check "exit 0" [ "$RC" = 0 ]
for f in ca.crt ca.crl server.crt; do
  check "$f installed with mode 644" [ "$(mode_of "$VPN_SYNC_PKI_DIR/$f")" = 644 ]
done
for f in server.key ta.key; do
  check "$f installed with mode 600" [ "$(mode_of "$VPN_SYNC_PKI_DIR/$f")" = 600 ]
done
check "ca.key not installed" [ ! -e "$VPN_SYNC_PKI_DIR/ca.key" ]
check "OpenVPN started once" [ "$(restarts)" = 1 ]
check "authorized_keys has both users" grep -q " bob$" "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys"
check "authorized_keys keeps the v3 format" [ "$(head -1 "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys")" = "#### alice" ]
check "authorized_keys ends with a newline" [ -z "$(tail -c 1 "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys")" ]
check "authorized_keys mode 600" [ "$(mode_of "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys")" = 600 ]
check ".ssh mode 700" [ "$(mode_of "$VPN_SYNC_HOME_ROOT/sighup/.ssh")" = 700 ]

run_sync
check "no restart on a second run when nothing changed" [ "$(restarts)" = 1 ]

cp "$WORK/pki/crl2.pem" "$FAKE_BUCKET/pki/vpn/ca.crl"
run_sync
check "a changed CRL is installed" cmp -s "$VPN_SYNC_PKI_DIR/ca.crl" "$WORK/pki/crl2.pem"
check "a changed CRL does not restart OpenVPN" [ "$(restarts)" = 1 ]

for bad in crl-foreign crl-expired crl-garbage crl-server-revoked; do
  cp "$WORK/pki/$bad.pem" "$FAKE_BUCKET/pki/vpn/ca.crl"
  run_sync
  check "$bad is refused with exit 1" [ "$RC" = 1 ]
  check "$bad leaves the last valid CRL" cmp -s "$VPN_SYNC_PKI_DIR/ca.crl" "$WORK/pki/crl2.pem"
done
check "authorized_keys is still synced when the PKI fails" grep -q " bob$" "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys"
cp "$WORK/pki/crl2.pem" "$FAKE_BUCKET/pki/vpn/ca.crl"

rm -f "$FAKE_ACTIVE"
run_sync
check "OpenVPN is started again when it is not running" [ "$(restarts)" = 2 ]

echo "# server certificate renewed"
cp "$WORK/pki/server2.key" "$FAKE_BUCKET/pki/vpn/server.key"
run_sync
check "a new key with the old cert (renewal halfway) keeps the old pair" cmp -s "$VPN_SYNC_PKI_DIR/server.key" "$WORK/pki/server1.key"
check "a new key with the old cert does not restart OpenVPN" [ "$(restarts)" = 2 ]
check "a new key with the old cert exits 0" [ "$RC" = 0 ]
cp "$WORK/pki/crl1.pem" "$FAKE_BUCKET/pki/vpn/ca.crl"
run_sync
check "a CRL changed while the pair does not match is installed" cmp -s "$VPN_SYNC_PKI_DIR/ca.crl" "$WORK/pki/crl1.pem"
check "a CRL changed while the pair does not match keeps the old pair" cmp -s "$VPN_SYNC_PKI_DIR/server.key" "$WORK/pki/server1.key"
check "a CRL changed while the pair does not match does not restart OpenVPN" [ "$(restarts)" = 2 ]
cp "$WORK/pki/crl-garbage.pem" "$FAKE_BUCKET/pki/vpn/ca.crl"
run_sync
check "a bad CRL while the pair does not match is refused with exit 1" [ "$RC" = 1 ]
check "a bad CRL while the pair does not match leaves the last valid CRL" cmp -s "$VPN_SYNC_PKI_DIR/ca.crl" "$WORK/pki/crl1.pem"
cp "$WORK/pki/crl2.pem" "$FAKE_BUCKET/pki/vpn/ca.crl"
cp "$WORK/pki/server2.crt" "$FAKE_BUCKET/pki/vpn/server.crt"
run_sync
check "a complete new pair is installed" cmp -s "$VPN_SYNC_PKI_DIR/server.crt" "$WORK/pki/server2.crt"
check "a complete new pair restarts OpenVPN" [ "$(restarts)" = 3 ]

echo "# server certificate from another CA"
cp "$WORK/pki/foreign.crt" "$FAKE_BUCKET/pki/vpn/server.crt"
cp "$WORK/pki/foreign.key" "$FAKE_BUCKET/pki/vpn/server.key"
run_sync
check "a pair not signed by the CA is not installed" cmp -s "$VPN_SYNC_PKI_DIR/server.crt" "$WORK/pki/server2.crt"
check "a pair not signed by the CA exits 1" [ "$RC" = 1 ]

echo "# PKI no longer readable after it was installed"
cp "$WORK/pki/server2.crt" "$FAKE_BUCKET/pki/vpn/server.crt"
cp "$WORK/pki/server2.key" "$FAKE_BUCKET/pki/vpn/server.key"
rm "$FAKE_BUCKET/pki/vpn/ta.key"
run_sync
check "exit 1" [ "$RC" = 1 ]
check "the installed files stay" [ -f "$VPN_SYNC_PKI_DIR/ta.key" ]
echo "ta-2" >"$FAKE_BUCKET/pki/vpn/ta.key"

echo "# a file cannot be written"
FAKE_CP_FAIL=ta.key run_sync
check "exit 1" [ "$RC" = 1 ]
check "the old file stays" grep -q ta-1 "$VPN_SYNC_PKI_DIR/ta.key"
check "no restart after a failed install" [ "$(restarts)" = 3 ]
run_sync
check "the next run installs it" grep -q ta-2 "$VPN_SYNC_PKI_DIR/ta.key"

echo "# GitHub failure"
setup github
bucket_pki
bucket_users alice bob
cp "$WORK/pki/alice.pub" "$FAKE_GITHUB/alice.keys"
mkdir -p "$VPN_SYNC_HOME_ROOT/sighup/.ssh"
echo "previous" >"$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys"
run_sync
check "exit 1" [ "$RC" = 1 ]
check "authorized_keys unchanged" [ "$(cat "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys")" = previous ]
check "PKI still installed" [ -f "$VPN_SYNC_PKI_DIR/server.crt" ]

echo "# invalid public key"
setup badkey
bucket_pki
bucket_users alice bob
cp "$WORK/pki/alice.pub" "$FAKE_GITHUB/alice.keys"
printf '%s\ncommand="sh" not-a-key\n' "$(cat "$WORK/pki/bob.pub")" >"$FAKE_GITHUB/bob.keys"
mkdir -p "$VPN_SYNC_HOME_ROOT/sighup/.ssh"
echo "previous" >"$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys"
run_sync
check "exit 1" [ "$RC" = 1 ]
check "authorized_keys unchanged" [ "$(cat "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys")" = previous ]

echo "# invalid user id"
setup invalid
bucket_pki
bucket_users 'alice;rm'
mkdir -p "$VPN_SYNC_HOME_ROOT/sighup/.ssh"
echo "previous" >"$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys"
run_sync
check "exit 1" [ "$RC" = 1 ]
check "authorized_keys unchanged" [ "$(cat "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys")" = previous ]

echo "# no users"
setup nousers
bucket_pki
bucket_users
mkdir -p "$VPN_SYNC_HOME_ROOT/sighup/.ssh"
echo "previous" >"$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys"
run_sync
check "exit 0" [ "$RC" = 0 ]
check "authorized_keys emptied, as in v3" [ ! -s "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys" ]

echo "# pair that does not match on the first boot"
setup firstmismatch
bucket_pki
cp "$WORK/pki/server2.key" "$FAKE_BUCKET/pki/vpn/server.key"
bucket_users
run_sync
check "exit 0" [ "$RC" = 0 ]
check "nothing installed" [ ! -e "$VPN_SYNC_PKI_DIR/ca.crt" ]
check "OpenVPN not started" [ "$(restarts)" = 0 ]

echo "# aws CLI missing, as when its installation at the first boot failed"
setup noawscli
bucket_pki
bucket_users alice
cp "$WORK/pki/alice.pub" "$FAKE_GITHUB/alice.keys"
export FAKE_SNAP_LOG="$CASE/snap.log" VPN_SYNC_AWS_CLI=aws-from-snap FAKE_SNAP_FAIL=yes
run_sync
check "exit 1 when the aws CLI cannot be installed" [ "$RC" = 1 ]
check "the failed installation is logged" grep -q "the aws CLI could not be installed" "$CASE/out.log"
check "nothing installed" [ ! -e "$VPN_SYNC_PKI_DIR/ca.crt" ]
check "OpenVPN not started" [ "$(restarts)" = 0 ]
unset FAKE_SNAP_FAIL
run_sync
check "the next run installs the aws CLI with snap" grep -q "^install aws-cli --classic$" "$FAKE_SNAP_LOG"
check "the next run exits 0" [ "$RC" = 0 ]
check "the next run installs the PKI" cmp -s "$VPN_SYNC_PKI_DIR/server.crt" "$WORK/pki/server1.crt"
check "the next run starts OpenVPN" [ "$(restarts)" = 1 ]
check "the next run syncs authorized_keys" grep -q " alice$" "$VPN_SYNC_HOME_ROOT/sighup/.ssh/authorized_keys"
run_sync
check "snap is not run again once the aws CLI is there" [ "$(grep -c . "$FAKE_SNAP_LOG")" = 2 ]
unset FAKE_SNAP_LOG VPN_SYNC_AWS_CLI

echo "# run stopped after a file that needs a restart, before the restart"
setup lostrestart
bucket_pki
bucket_users
run_sync
cp "$WORK/pki/server2.key" "$FAKE_BUCKET/pki/vpn/server.key"
cp "$WORK/pki/server2.crt" "$FAKE_BUCKET/pki/vpn/server.crt"
cp "$WORK/pki/crl2.pem" "$FAKE_BUCKET/pki/vpn/ca.crl"
FAKE_CP_FAIL=.ca.crl.new run_sync
check "the run that stops exits 1" [ "$RC" = 1 ]
check "the run that stops has installed the new pair" cmp -s "$VPN_SYNC_PKI_DIR/server.crt" "$WORK/pki/server2.crt"
check "the run that stops leaves the restart marker" [ -f "$VPN_SYNC_PKI_DIR/.restart-needed" ]
run_sync
check "the next run restarts OpenVPN" [ "$(restarts)" = 2 ]
check "the next run removes the marker" [ ! -e "$VPN_SYNC_PKI_DIR/.restart-needed" ]
run_sync
check "a run after the restart does not restart again" [ "$(restarts)" = 2 ]
cp "$WORK/pki/server1.key" "$FAKE_BUCKET/pki/vpn/server.key"
cp "$WORK/pki/server1.crt" "$FAKE_BUCKET/pki/vpn/server.crt"
FAKE_RESTART_FAIL=yes run_sync
check "a failed restart exits 1" [ "$RC" = 1 ]
check "a failed restart keeps the marker" [ -f "$VPN_SYNC_PKI_DIR/.restart-needed" ]
run_sync
check "the run after a failed restart restarts OpenVPN" [ "$(restarts)" = 4 ]
check "the run after a failed restart removes the marker" [ ! -e "$VPN_SYNC_PKI_DIR/.restart-needed" ]

echo
echo "$PASSES passed, $FAILS failed"
[ "$FAILS" = 0 ]
