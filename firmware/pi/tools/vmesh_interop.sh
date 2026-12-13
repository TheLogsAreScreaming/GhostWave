#!/usr/bin/env bash
# vmesh_interop.sh: two ghostwaved daemons of different builds on the UDP
# virtual radio, to check that wire revisions interoperate (DESIGN §9.1.1).
#
#   A (0 km, binary 1) --- B (1.5 km, binary 2, SOS responder)
#
# A and B swap keys, send each other a DM, and A raises an SOS that B acks.
# Passes when both DMs arrive, both senders print DELIVERED and A prints
# SOSACK. The proof each receipt carried is printed; with OLD_EXPECT /
# NEW_EXPECT set to "old" or "new" the script also checks it:
#   new -> new: "proven: DM key" and "signed by its known key"
#   old -> new: the new node says "unproven: older node" / "unsigned: older node"
#   new -> old: the old node prints plain DELIVERED / SOSACK lines
#
# Usage: firmware/pi/tools/vmesh_interop.sh BIN_A BIN_B [A_KIND B_KIND]
#        A_KIND / B_KIND: "new" (revision 2) or "old" (revision 1); default new new
# Env:   VMESH_PORT (default 47720), VMESH_IF, VMESH_KEEP=1
set -u

bin_a=${1:?binary for A}
bin_b=${2:?binary for B}
kind_a=${3:-new}
kind_b=${4:-new}
work=$(mktemp -d "${TMPDIR:-/tmp}/vmesh-interop.XXXXXX")
port=${VMESH_PORT:-47720}
pids=""
t0=$(date +%s)
fail=0

cleanup() {
  for p in $pids; do kill "$p" 2>/dev/null; done
  wait 2>/dev/null
  if [ "${VMESH_KEEP:-0}" = 1 ]; then echo "logs kept in $work"; else rm -rf "$work"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM
say() { printf '[%3ss] %s\n' "$(( $(date +%s) - t0 ))" "$*"; }
lat_at() { awk -v k="$1" 'BEGIN { printf "%.7f", 46.87 + k * 0.0089932 }'; }

fdnum=3
start() {   # start NAME BIN KM [args...]
  local n=$1 b=$2 km=$3
  shift 3
  local args=(--radio udp --mcast "239.77.0.1:$port" --key "$work/$n.key" --name "$n"
              --lat "$(lat_at "$km")" --lon -113.99)
  [ -n "${VMESH_IF:-}" ] && args+=(--vif "$VMESH_IF")
  mkfifo "$work/$n.in"
  "$b" "${args[@]}" "$@" <"$work/$n.in" >"$work/$n.log" 2>&1 &
  pids="$pids $!"
  eval "exec $fdnum>\"\$work/\$n.in\""
  eval "fd_$n=$fdnum"
  fdnum=$((fdnum + 1))
}
cmd() { local n=$1 fd; shift; eval "fd=\$fd_$n"; echo "$*" >&"$fd"; }
has() { grep -q "$2" "$work/$1.log"; }
wait_for() {
  local end=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$end" ]; do has "$2" "$3" && return 0; sleep 1; done
  return 1
}
line() { grep -E "$2" "$work/$1.log" | head -1; }
expect() {   # expect NAME PATTERN WHAT
  if has "$1" "$2"; then say "  ok: $3"; else say "  FAIL: $3 (want /$2/ in $1)"; fail=1; fi
}

say "A: $kind_a ($bin_a)"
say "B: $kind_b ($bin_b)"
start A "$bin_a" 0; sleep 1
start B "$bin_b" 1.5 --responder
for n in A B; do wait_for 5 $n "^key " || { say "FAIL: $n did not start"; cat "$work/$n.log"; exit 1; }; done
id() { awk '/^ghostwaved node /{print $3; exit}' "$work/$1.log"; }
pub() { awk '/^key ed25519 /{print substr($3,1,64); exit}' "$work/$1.log"; }
ID_A=$(id A) ID_B=$(id B)
cmd A peer "$ID_B" "$(pub B)"
cmd B peer "$ID_A" "$(pub A)"
sleep 4
cmd A send "$ID_B" "from A"
sleep 3
cmd B send "$ID_A" "from B"
sleep 3
cmd A sos "interop check"
wait_for 40 A "DELIVERED to $ID_B" && wait_for 40 B "DELIVERED to $ID_A" && wait_for 40 A "SOSACK from $ID_B"

say "results"
for p in "A|DELIVERED to" "B|DELIVERED to" "A|SOSACK from" "A|MSG from" "B|MSG from"; do
  n=${p%%|*}; pat=${p#*|}
  l=$(line "$n" "^$pat")
  [ -n "$l" ] && echo "    $n: $l" || { echo "    $n: (no '$pat')"; fail=1; }
done
# what each side should have printed for the other's receipt
check_receipt() {   # check_receipt RECEIVER RECEIVER_KIND SENDER_KIND
  local r=$1 rk=$2 sk=$3
  if [ "$rk" = old ]; then
    expect "$r" "^DELIVERED to [0-9a-f]* id [0-9a-f]*\$" "$r (old) prints a plain receipt"
  elif [ "$sk" = new ]; then
    expect "$r" "^DELIVERED to .*(proven: DM key)" "$r gets a receipt proven with the DM key"
  else
    expect "$r" "^DELIVERED to .*(unproven: older node)" "$r accepts an older node's receipt, marked unproven"
  fi
}
check_receipt A "$kind_a" "$kind_b"
check_receipt B "$kind_b" "$kind_a"
if [ "$kind_a" = old ]; then
  expect A "^SOSACK from [0-9a-f]* for seq [0-9]*\$" "A (old) prints a plain SOS ack"
elif [ "$kind_b" = new ]; then
  expect A "^SOSACK from .*(signed by its known key)" "A checks B's signed SOS ack against B's key"
else
  expect A "^SOSACK from .*(unsigned: older node)" "A shows an older node's SOS ack, marked unsigned"
fi
if [ $fail = 0 ]; then say "PASS: $kind_a <-> $kind_b"; else say "FAIL: $kind_a <-> $kind_b"; VMESH_KEEP=1; exit 1; fi
