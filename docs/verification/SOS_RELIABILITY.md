# SOS reliability verification matrix

- No automatic SOS origination on reboot.
- Duplicate SOS sequence does not trigger duplicate user notification.
- Delayed acknowledgment refers to correct source and sequence.
- Missing acknowledgments trigger bounded retries, not endless TX.
- Cancel stops locally scheduled SOS retries.
- Partition and reconnect with four virtual nodes; verify relay and TTL behavior.
- Confirm SOS works with encryption enabled and malformed frames are rejected.
- Hardware validation remains mandatory.

## The intermittent vmesh failure (investigated 2026-12-13)

`firmware/pi/tools/vmesh.sh` failed now and then with an SOS (or the DM) not reaching C or D
before its 180 s deadline. Everything below is simulation on the UDP virtual radio; none of it
has been checked on radios.

**How it was reproduced.** `VMESH_SEED=N` fixes each daemon's router and virtual-radio random
draws (`--rng-seed`, `--vseed`), and `VMESH_VLOG=1` logs every frame each node sends, hears and
decodes, typed and timestamped on one shared clock, so the four logs merge into one timeline.
Wall-clock scheduling still varies, so a seed narrows a run down but does not replay it exactly.
Sixteen seeded runs, four at a time, all passed. In 3 of them B's first SOS offer to C was lost,
and the run passed only on the re-offer 60–75 s later.

**Why one lost offer matters.** After a lost offer, B probes C and re-offers after 60 s (plus up
to 25 % jitter), then after 120 s, 240 s and 480 s (DESIGN §8). Each offer and probe is one
frame. The first offer goes out about 20 s after B's walk ends, so the 180 s deadline has room
for the first re-offer but not the second: two losses in a row fail the run. That matches
failures "now and then" from a per-offer loss of roughly one in five.

**What lost the offers** (seed, then cause, read from the merged frame logs):

| Seed | Cause | Kind |
|---|---|---|
| 2, 11 | B's offer and B's own next frame (a DATA or an IDENT) sent back to back. C stamps each frame when its daemon drains the datagram; a millisecond more lag on the first made the two "overlap" by 1 ms, and within 6 dB the capture rule dropped both. One radio cannot overlap itself. | Simulator artifact |
| 8 | B beacons; C and D both answer within 0.2–2 s. B offered as soon as C's answer arrived, but D, out of B's hearing at 2.5 km, answered just after, and its beacon collided with the offer at C. | Protocol (hidden terminal) |
| 4 (after both fixes) | B sent the DM's DATA to D, D acknowledged at once, and B's offer followed 80 ms later. B could not hear D's ACK, so its CSMA check passed, and the ACK collided with the offer at C. | Protocol (hidden terminal) |

**Fixed.**
- The virtual radio no longer lets a transmitter's frames collide with each other: a new frame
  from the same sender ends that sender's previous one (`VirtualChannel::onAir`, `txId`). Two
  different senders overlapping by the same margin still collide (`tests/test_vchannel.cpp`).
- An SOS offer waits until neighbors have finished answering the carrier's last beacon: its
  airtime, 2 s of answer jitter, then one more beacon airtime (about 3 s at the Trail preset;
  DESIGN §8). `testSosOfferAfterBeaconAnswers` checks it over 12 seeds, and fails with the hold
  removed.

**Not fixed: the DATA → ACK hidden terminal (seed 4).** A destination answers a DM at once, and
a node that cannot hear the destination may transmit into its ACK. Fixing it means holding the
sender's next frame for the expected ACK, a change to the MAC for every frame, not just SOS. It
is left for a separate change. The re-offer still recovers it within about 60–75 s.

**After the fixes**, the same 16 seeds all passed again. One run needed a re-offer for a real
collision (seed 4 above). Two runs needed one because B's first offer went out mid-walk at the
edge of C's range, which is expected fading. The vmesh deadline still allows only one re-offer,
so a run that loses two offers in a row can still fail; it should now be rarer, but 32 runs
cannot measure a rate of a few percent. To look at one:

    VMESH_SEED=4 VMESH_VLOG=1 VMESH_KEEP=1 VMESH_IF=127.0.0.1 firmware/pi/tools/vmesh.sh

Hardware validation remains mandatory.
