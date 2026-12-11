#!/usr/bin/env bash
# End-to-end tests on a fake 3-host Incus cluster. Needs root (tmpfs mounts, chown,
# bubblewrap), plus age, ssss, perl JSON and bwrap.
#
# Each host is a QSECRET_ROOT with var/lib/incus (marks an Incus host), etc/qsecret and run.
# tests/stubs/incus plays the cluster API, the qsecret profile (the store) and incus exec;
# tests/stubs/ssh plays the share key's forced command ($QT/forced). Instances are folders
# under $QT/inst.
set -uo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
[[ $(id -u) == 0 ]] || { echo "run as root" >&2; exit 2; }

QT=$(mktemp -d /var/tmp/qsecret-incus.XXXXXX)
export QT QSECRET_BIN=$REPO/qsecret PATH=$REPO/tests/stubs:$PATH
chmod +x "$REPO/qsecret" "$REPO"/tests/stubs/*
cleanup() {
  local m
  for m in "$QT"/inst/*/run; do mountpoint -q "$m" && umount "$m"; done
  rm -rf "$QT"
}
trap cleanup EXIT

NODES=(inc1 inc2 inc3)
mkdir -p "$QT"/{ips,down,enrollfail,tpmbroken,inst,profile}
touch "$QT/forced"
printf '%s\n' "${NODES[@]}" >"$QT/nodes"
i=0
for n in "${NODES[@]}"; do
  i=$(( i + 1 ))
  echo "$n" >"$QT/ips/10.0.1.$i"
  mkdir -p "$QT/node/$n"/{var/lib/incus,etc/qsecret,run}
done
down() { touch "$QT/down/$1"; }
up() { rm -f "$QT/down/$1"; }

# mk_inst <name> <host> <tmpfs|disk>
mk_inst() {
  mkdir -p "$QT/inst/$1/run"
  [[ $3 == tmpfs ]] && mount -t tmpfs -o size=1m tmpfs "$QT/inst/$1/run"
  echo "$2" >"$QT/inst/$1/location"
  touch "$QT/inst/$1/running"
}
inst_file() { echo "$QT/inst/$1/run/${2#/run/}"; }
store() { cat "$QT/profile/qsecret/user.qsecret.$1" 2>/dev/null; }

qs() { local n=$1; shift; QSECRET_ROOT=$QT/node/$n "$QSECRET_BIN" "$@"; }

pass=0 failed=0
ok() { echo "ok   - $1"; pass=$(( pass + 1 )); }
bad() { echo "FAIL - $1"; failed=$(( failed + 1 )); }
expect_ok() { local d=$1; shift; if "$@" >"$QT/out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/       /' "$QT/out"; fi; }
expect_fail() {  # expect_fail <description> <text the error must contain> <command...>
  local d=$1 m=$2; shift 2
  if "$@" >"$QT/out" 2>&1; then bad "$d (should fail)"; sed 's/^/       /' "$QT/out"
  elif grep -q -- "$m" "$QT/out"; then ok "$d"
  else bad "$d (failed, but without \"$m\")"; sed 's/^/       /' "$QT/out"; fi
}
expect_eq() { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1: got [$2] want [$3]"; fi; }
expect_grep() { if grep -q -- "$2" "$QT/out"; then ok "$1"; else bad "$1: no \"$2\" in output"; sed 's/^/       /' "$QT/out"; fi; }

# --- init, add, push --------------------------------------------------------------------

expect_ok "status before init" qs inc1 status
if grep -q -i -e malformed -e json "$QT/out"; then bad "status before init has no JSON error"; sed "s/^/       /" "$QT/out"; else ok "status before init has no JSON error"; fi
touch "$QT/profile-broken"
expect_fail "init refuses when the store cannot be read" "could not read the Incus store" qs inc1 init --stdout
rm "$QT/profile-broken"
expect_eq "nothing was enrolled" "$(ls "$QT"/node/*/etc/qsecret/share.cred 2>/dev/null | wc -l)" 0

expect_ok "init writes backup and enrolls 3 hosts" sh -c "QSECRET_ROOT=$QT/node/inc1 $QSECRET_BIN init --stdout >$QT/backup1"
rcpt=$(store recipient | sed 's/^b64://' | base64 -d)
expect_eq "recipient is in the profile store" "${rcpt:0:4}" age1
expect_eq "backup holds the identity for the recipient" \
  "$(sed -n 's/^identity[^:]*: //p' "$QT/backup1" | age-keygen -y 2>/dev/null)" "$rcpt"
expect_eq "threshold is a majority (2 of 3)" "$(store threshold | sed 's/^b64://' | base64 -d)" 2
grep -q "threshold 2" "$QT/backup1" && ok "backup says threshold 2" || bad "backup says threshold 2"
expect_eq "every host has a share" "$(ls "$QT"/node/*/etc/qsecret/share.cred | wc -l)" 3
expect_fail "init twice is refused" "already initialized" qs inc1 init --stdout
expect_ok "check passes on a healthy cluster" qs inc1 check
expect_ok "status runs" qs inc2 status
expect_grep "status says incus" "platform:   incus"
expect_grep "status shows threshold 2" "threshold:  2"

mk_inst bao inc1 tmpfs
expect_ok "add a secret" sh -c "printf seal-v1 | QSECRET_ROOT=$QT/node/inc1 $QSECRET_BIN add bao-seal bao /run/qsecret/bao-seal.key 100:1000 0400"
expect_eq "no plaintext in the store" "$(grep -rl seal-v1 "$QT/profile" | wc -l)" 0
expect_ok "push delivers" qs inc1 push
f=$(inst_file bao /run/qsecret/bao-seal.key)
expect_eq "delivered content" "$(cat "$f" 2>/dev/null)" seal-v1
expect_eq "owner and mode" "$(stat -c '%u:%g %a' "$f" 2>/dev/null)" "100:1000 400"
expect_ok "push again changes nothing" qs inc1 push
expect_eq "no delivery on the second run" "$(grep -c delivered "$QT/out")" 0
expect_ok "push on a host that does not run the instance is a no-op" qs inc2 push
expect_eq "nothing delivered from there" "$(grep -c delivered "$QT/out")" 0

addq() { local v=$1; shift; printf '%s' "$v" | qs inc1 add "$@"; }
expect_fail "a numeric target is not an Incus instance name" "bad instance, dest" addq x num 100 /run/qsecret/x
expect_fail "path traversal" "bad instance, dest" addq x trav bao /run/../etc/x
expect_ok "replace with -f" addq seal-v2 -f bao-seal bao /run/qsecret/bao-seal.key 100:1000 0400
expect_ok "push after replace" qs inc1 push
expect_eq "changed secret is delivered again" "$(cat "$f")" seal-v2

# --- hosts down, quorum, kill switch, TPM -----------------------------------------------

redeliver() { local h=${1:-inc1}; rm -f "$f" "$f.version"; qs "$h" push >"$QT/out" 2>&1; cat "$f" 2>/dev/null; }

down inc3
expect_eq "one host down: still delivers (2 of 3)" "$(redeliver)" seal-v2
down inc2
expect_eq "two hosts down (no database majority): nothing delivered" "$(redeliver)" ""
up inc2; up inc3

printf 'b64:MQ==' >"$QT/profile/qsecret/user.qsecret.disabled"
expect_eq "kill switch: nothing delivered" "$(redeliver)" ""
rm "$QT/profile/qsecret/user.qsecret.disabled"
expect_eq "kill switch off: delivered" "$(redeliver)" seal-v2

touch "$QT/tpmbroken/inc2"
expect_fail "check fails with a broken TPM" "no share" qs inc1 check
expect_grep "check names the host" "inc2: no share"
expect_eq "broken TPM on one host: still delivers" "$(redeliver)" seal-v2
rm "$QT/tpmbroken/inc2"

good=$(qs inc3 share 2>/dev/null | cut -d' ' -f2)
stale="${good%%-*}-$(rev <<<"${good#*-}")"
printf '%s\n' "$stale" | qs inc3 enroll "$rcpt" >/dev/null 2>&1
expect_fail "check fails with a wrong share" "share does not work" qs inc1 check
expect_eq "wrong share on one host: still delivers" "$(redeliver)" seal-v2

# --- instance moves to another host -----------------------------------------------------

echo inc2 >"$QT/inst/bao/location"
expect_eq "old host no longer delivers" "$(redeliver inc1)" ""
expect_eq "new host delivers" "$(redeliver inc2)" seal-v2
echo inc1 >"$QT/inst/bao/location"

mk_inst disky inc3 disk
expect_ok "add a secret for an instance whose /run is not tmpfs" addq v dsk disky /run/qsecret/x
expect_fail "push refuses a non-tmpfs /run" "not tmpfs" qs inc3 push
expect_eq "nothing written to disk" "$(ls "$QT/inst/disky/run" 2>/dev/null)" ""
qs inc1 remove dsk >/dev/null 2>&1

# --- the share key's forced command -----------------------------------------------------

sv() { SSH_ORIGINAL_COMMAND=$1 qs inc2 serve; }
expect_fail "serve refuses any other command" "refused over the share key" sv "rm -rf /"
expect_fail "serve refuses export" "refused over the share key" sv "export bao-seal"
expect_fail "serve refuses enroll with a bad recipient" "refused over the share key" sv "enroll x; id"
expect_ok "serve releases the share" sv share

# --- export, reshare, rotate, remove ----------------------------------------------------

expect_eq "export one secret" "$(qs inc1 export bao-seal 2>/dev/null)" seal-v2
expect_eq "export public files" "$(qs inc1 export 2>/dev/null | tar -tz | grep -c -e recipient -e secrets/bao-seal.age)" 2

expect_ok "reshare" sh -c "QSECRET_ROOT=$QT/node/inc1 $QSECRET_BIN reshare --stdout >$QT/backup2"
expect_ok "check after reshare (stale share replaced)" qs inc1 check
expect_eq "deliver after reshare" "$(redeliver)" seal-v2

expect_ok "rotate" sh -c "QSECRET_ROOT=$QT/node/inc1 $QSECRET_BIN rotate --stdout >$QT/backup3"
rcpt2=$(store recipient | sed 's/^b64://' | base64 -d)
[[ $rcpt2 != "$rcpt" ]] && ok "rotate makes a new key pair" || bad "rotate makes a new key pair"
expect_eq "no staged files left after rotate" "$(find "$QT/profile/qsecret" -name '*.rot' -o -name '*recipient.next' | wc -l)" 0
expect_ok "check after rotate" qs inc1 check
expect_eq "deliver after rotate (secret re-encrypted)" "$(redeliver)" seal-v2

expect_ok "remove a secret" qs inc1 remove bao-seal
expect_eq "its keys are gone from the store" "$(find "$QT/profile/qsecret" -name '*bao-seal*' | wc -l)" 0

expect_fail "install.sh points Incus hosts to the README" "This is an Incus host" \
  env QSECRET_ROOT="$QT/node/inc1" bash "$REPO/install.sh" --check

# --- test hooks are refused on a real Incus host ----------------------------------------

if [[ ! -e /var/lib/incus ]]; then
  mkdir -p /var/lib/incus
  expect_fail "qsecret refuses QSECRET_ROOT on a real Incus host" "tests only" qs inc1 status
  rmdir /var/lib/incus
else
  echo "skip - /var/lib/incus exists here, not testing the real-host guard"
fi

echo
echo "$pass passed, $failed failed"
exit $(( failed == 0 ? 0 : 1 ))
