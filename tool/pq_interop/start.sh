#!/usr/bin/env bash
# Starts six throwaway OpenSSH servers on 127.0.0.1 for the post-quantum
# key exchange interop test (test/pq/interop_test.dart). Each is an sshd run
# as you (no root), key login only, logging at DEBUG3:
#
#   22331  KexAlgorithms mlkem768x25519-sha256 only
#   22332  KexAlgorithms curve25519-sha256 only
#   22333  mlkem768x25519-sha256 only, RekeyLimit 1M (rekeys mid-transfer)
#   22334  KexAlgorithms sntrup761x25519-sha512 only
#   22335  sntrup761x25519-sha512 only, RekeyLimit 1M
#   22336  KexAlgorithms sntrup761x25519-sha512@openssh.com only (the name
#          OpenSSH 8.5-9.8 offer)
#
# State (configs, host key, logs, pid files, a test blob) goes to
# $SSGO_PQ_STATE, default /tmp/ssgo-pq-interop. Stop them with stop.sh.
# Needs OpenSSH 9.9 or later (mlkem768x25519-sha256, and the bare
# sntrup761x25519-sha512 name).
set -euo pipefail
STATE="${SSGO_PQ_STATE:-/tmp/ssgo-pq-interop}"
AUTH_KEYS="${SSGO_PQ_AUTHORIZED_KEYS:-$HOME/ssgo-demo/lab/authorized_keys}"
mkdir -p "$STATE/files"
[ -f "$STATE/hostkey" ] || ssh-keygen -q -t ed25519 -N '' -f "$STATE/hostkey" -C ssgo-pq-interop
# 9 MiB of random data for the download half of the rekey test.
[ -f "$STATE/files/blob.bin" ] || head -c 9437184 /dev/urandom > "$STATE/files/blob.bin"

start() {
  local port=$1 kex=$2 extra=$3
  cat > "$STATE/sshd_$port.conf" <<CFG
Port $port
ListenAddress 127.0.0.1
HostKey $STATE/hostkey
PidFile $STATE/sshd_$port.pid
AuthorizedKeysFile $AUTH_KEYS
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
StrictModes no
PerSourcePenalties no
KexAlgorithms $kex
LogLevel DEBUG3
Subsystem sftp /usr/lib/openssh/sftp-server -d $STATE/files
$extra
CFG
  if [ -f "$STATE/sshd_$port.pid" ] && kill -0 "$(cat "$STATE/sshd_$port.pid")" 2>/dev/null; then
    echo "port $port already running (pid $(cat "$STATE/sshd_$port.pid"))"
    return
  fi
  : > "$STATE/sshd_$port.log"
  /usr/sbin/sshd -f "$STATE/sshd_$port.conf" -E "$STATE/sshd_$port.log"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -s "$STATE/sshd_$port.pid" ] && break
    sleep 0.2
  done
  echo "port $port started (pid $(cat "$STATE/sshd_$port.pid")), $kex"
}

start 22331 mlkem768x25519-sha256 ''
start 22332 curve25519-sha256 ''
start 22333 mlkem768x25519-sha256 'RekeyLimit 1M'
start 22334 sntrup761x25519-sha512 ''
start 22335 sntrup761x25519-sha512 'RekeyLimit 1M'
start 22336 sntrup761x25519-sha512@openssh.com ''
echo "state in $STATE"
