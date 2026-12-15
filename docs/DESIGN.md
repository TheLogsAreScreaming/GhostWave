# GhostWave — Protocol Design v0.1

> A LoRa mesh built for people who move through places with no coverage:
> hikers, SAR teams, hunters, overlanders, backcountry skiers.

Status: **draft / prototype**. Everything here is open to change until v1.0; the packet
`version` field exists so it can.

---

## 1. Goals and non-goals

### Goals (the four pillars)

| # | Pillar | User-visible promise |
|---|---|---|
| P1 | **Delay-tolerant delivery (DTN)** | "My message got through, even though nobody was in range when I sent it." |
| P2 | **Geographic routing** | "It keeps working when everyone is moving." |
| P3 | **Congestion control** (duplicate-free forwarding, 1-hop beacons, airtime budget) | "The mesh stays usable when it gets busy." |
| P4 | **SOS priority lane** | "An emergency always goes first and keeps trying." |

Plus, for adoption: a **bridge** to Meshtastic and MeshCore (out of scope for this
document; see §11).

### Non-goals (v1)

- Internet-scale routing. Target: 10–500 nodes per region.
- Voice/streaming. Text, position, small telemetry only.
- Per-link adaptive data rate (SX126x can only listen on one SF at a time; deferred to v2).
- Forward secrecy / group key rotation (deferred to v2; §9.4).

---

## 2. Roles and assumptions

- **Every node is equal** at the protocol level. There is no "repeater vs companion"
  split. A node with mains power and a good site is just a node that is always on and
  rarely moves — the routing naturally prefers it because it makes progress.
- Most nodes have **GPS**. Nodes without GPS can't act as GEO relays (no position to measure
  progress from), but they still send, receive and carry spray copies. They are routed
  *to* via their last-known position, which may be supplied manually (fixed install) or
  learned from neighbors.
- Default PHY preset **"Trail"**: 915 MHz (US) / 869.525 MHz (EU), SF9, BW125 kHz, CR 4/5,
  16-symbol preamble, explicit header, CRC on. One preset per region; all nodes on a
  channel share it.

---

## 3. Identity and addressing

- Each node owns an **Ed25519** keypair. The **node ID** is the first 4 bytes of
  `SHA-512(pubkey)`, read little-endian like every other ID on the wire. `0xFFFFFFFF` =
  broadcast. (Earlier drafts said SHA-256. SHA-512 is used because Ed25519 already needs it
  and Monocypher has no SHA-256; any 4-byte truncation of a good hash is equally strong.)
- A key whose ID is `0`, `0xFFFFFFFF`, or has low 16 bits `0` (short ID 0 means "anycast"
  in `next_hop`) is unusable: the node generates another key.
- The **short ID** (2 bytes) is the low 16 bits of the node ID and is used only for
  link-local fields (previous hop / next hop), where a collision costs one wasted
  transmission, not a misdelivery.
- Public keys are exchanged out of band (QR code) or via a signed `IDENT` packet (§4.5).

---

## 4. Packet format

All multi-byte integers are **little-endian**. Positions are packed as 24-bit fixed
point (see §4.2). The common header is **19 bytes**.

### 4.1 Common header

```
 off  size  field
 0    1     ver_type     bits 7..5 = version (1), bits 4..0 = packet type
 1    1     flags        bits 7..6 = priority (0 normal, 1 high, 2 SOS, 3 reserved)
                         bits 5..4 = route mode (0 GEO, 1 SPRAY, 2 UNICAST, 3 SCOPED_FLOOD)
                         bit  3    = has_src_pos
                         bit  2    = has_dst_pos
                         bit  1    = encrypted
                         bit  0    = has_fwd_pos
 2    1     hops         bits 7..4 = hops_left (0..15)
                         bits 3..0 = SPRAY/UNICAST: copies (log2); GEO: bit 0 = wide area
 3    4     src          node ID
 7    4     dst          node ID (0xFFFFFFFF broadcast)
 11   4     msg_id       random per message; (src, msg_id) is the dedup key
 15   2     prev_hop     short ID of the transmitter of THIS frame        (mutable)
 17   2     next_hop     short ID of intended receiver, 0 = anycast         (mutable)
```

Then, by flags:

```
 +6   fwd_pos   transmitter's position at TX time (always present on GEO frames)  (mutable)
 +7   dst_pos   target position + 1-byte age (present if has_dst_pos)            (mutable)
 +7   src_pos   source position + 1-byte age (present if has_src_pos)
 ...  payload
 +16  tag       AEAD tag (ChaCha20-Poly1305) if encrypted, else 4-byte CRC32-C MIC
```

**Mutable fields** (`hops`, `prev_hop`, `next_hop`, `fwd_pos`, `dst_pos`) change hop by hop
and are **excluded from the AEAD associated data**. So are the route-mode bits and the
`has_fwd_pos` / `has_dst_pos` flags, because custodians switch a message between GEO and
UNICAST and add `dst_pos` en route. Everything else is authenticated end to end (§9.1).

### 4.2 Position encoding (6 bytes + optional 1-byte age)

- `lat24 = round((lat + 90) / 180 * (2^24 - 1))` → ~1.2 m resolution
- `lon24 = round((lon + 180) / 360 * (2^24 - 1))` → ~2.4 m at the equator
- **age** (1 byte, log-ish): `0..59` = minutes, `60..119` = (n-59) hours, `120..253` =
  (n-117) days (3–136; 61–71 h rounds up to 3 days), `254` = older, `255` = unknown. This is the age of the position
  **observation**, so any node can tell which of two positions for the same node is
  fresher.

### 4.3 Packet types

| Type | Name | Purpose |
|---|---|---|
| 0x01 | `DATA` | Application payload (text, position, telemetry) |
| 0x02 | `ACK` | End-to-end delivery receipt; routed GEO back to `src_pos` |
| 0x03 | `LINK_ACK` | Hop-by-hop ack: UNICAST receipt, "I already have custody" to a retrying upstream, and "it arrived" from a GEO frame's final recipient. Body: acked type (1) + acked src (4); `msg_id` in the header; `next_hop` = who it's for. |
| 0x04 | `BEACON` | 1-hop presence: own position, velocity, location gossip, DTN summary |
| 0x05 | `IDENT` | Signed public key + name (sent on request or at low rate) |
| 0x06 | `SOS` | Emergency; see §8 |
| 0x07 | `SOS_ACK` | "Help acknowledged" from a responder |
| 0x1F | reserved for extension (next byte = extended type) |

### 4.4 Beacon body

```
 0   1    beacon_flags   bit0 has_gps, bit1 stationary, bit2 mains_power, bit3 gateway,
                         bit4 carrying_sos, bit5 seek (heard nobody: please answer, §6.2),
                         bit6 has_mac (body ends in a 4-byte MAC, §9.1),
                         bit7 has_telemetry (a telemetry trailer follows the gossip)
 1   2    velocity       u16 LE: heading (top 7 bits, 2.8° steps) + speed (low 9 bits, 0.1 m/s);
                         measured over ≥ 20 s of position fixes, 0 = stopped or not measured
 3   1    util           channel utilization this node measures, 0..255 = 0..100 %
 4   1    store_count    number of DTN messages carried
 5   8    dtn_summary    64-bit Bloom filter over carried (src,msg_id) keys, k = 2
                         (DTN store entries and held SOS frames)
 13  11×n gossip         up to 3 entries: node ID (4) + pos (6) + age (1)
  …  7       telemetry      only if has_telemetry: battery % (1, 0xFF unknown), battery mV
                            (u16 LE, 0 unknown), uptime s (u32 LE, 0xFFFFFFFF unknown)
  …  4       mac            only if has_mac (§9.1)
```

**Telemetry trailer.** Optional, added in client protocol 1.12. It is shorter than a gossip entry,
so firmware that predates it reads the gossip exactly as before and skips the trailer as a partial
entry (its loop needs 11 whole bytes); its flag bit was always ignored. A receiver finds it as
`(body − 13) mod 11` bytes after the gossip, which must be at least 7. A later version may lengthen
it up to 10 bytes and older readers take the first 7; it must never reach 11. A beacon without it
clears what the receiver held for that node. It is covered by the MAC like the rest of the body,
but not encrypted: anyone in range can read a node's battery and uptime (as with an SOS's battery).

A beacon is anycast (`next_hop = 0`), except when an SOS holder checks an offer it made (§8) or
a node asks a peer it knows only from IDENT (§6.2): then `next_hop` is that neighbor, which
answers with its own beacon.

The beacon's own position is in `fwd_pos`. Size with 3 gossip entries: 19 + 6 + 13 + 33 + 4 =
**75 bytes**, or 79 with a MAC, 86 with telemetry too. (The simulator models 64 B; the 11 extra bytes don't change any conclusion.)

### 4.5 IDENT body

```
 0   32   pubkey        sender's Ed25519 public key
 32  64   signature     Ed25519 (RFC 8032) over "ghostwave-ident-v1" || pubkey || name
 96  0..9 name          UTF-8, not NUL-terminated; length = body length - 96
```

Header: route mode UNICAST, `hops_left` 0 (one hop, never forwarded), no positions, CRC MIC
(not encrypted). `dst` = broadcast announces the sender; `dst` = a node ID *requests* that
node's IDENT (and announces the sender to everyone in range, since the body is the same).
With a 9-byte name the frame is 19 + 105 + 4 = **128 bytes**, the maximum frame.

The receiver accepts an IDENT only if the body length is 96..105, `src` = node ID of
`pubkey` (§3), and the signature verifies. There is no timestamp: the key is the identity, so
replaying someone's IDENT only repeats it. Then:

- **Unknown `src`:** trust on first use. Store `X25519(pubkey)` (the birational map, §9.1) as
  that peer's DM key and report the name to the app.
- **Known `src`, same key:** update the name if it changed.
- **Known `src`, different key:** keep the old key and raise a key-change warning to the app,
  which can accept the new key explicitly. An honest node can't trigger this (its ID is a hash
  of its key), so it means a brute-forced 32-bit ID collision (§9.2) or a mis-pinned key.
- If `dst` is us, answer with a **broadcast** IDENT after 0.1–1 s of jitter (at most one
  per 15 s), so every neighbor lacking our key learns it from the same frame.

When to send:
- **On request:** a node that hears a BEACON from a neighbor whose key it lacks requests that
  neighbor's IDENT after 0.5–5 s of jitter, unless the neighbor's IDENT arrives first. It asks
  the same neighbor at most every 10 minutes (bounded tables: 8 pending, 32 recently asked).
- **At a low rate:** one broadcast 1–15 s after start, then every `identIntervalMs` (default
  1 h, +0–10 % jitter), stretched by `util / utilTarget` on a busy channel. `0` = only on request.
- IDENT is own traffic and spends airtime budget (§6.1).

Keys pinned by the host (QR code, key file) override learned ones and are never evicted.
Learned keys are evicted oldest-first when the peer table (`peerCapacity`, default 64) is full.

---

## 5. Routing

### 5.1 Location knowledge

Each node keeps a **location table**: `node ID → (position, observation time, source)`.
It learns from:

1. Beacons (direct, freshest).
2. Beacon gossip entries (epidemic, gradually spreads positions across the mesh).
3. `src_pos` / `dst_pos` / `fwd_pos` fields of any frame it overhears.

When forwarding a frame, a node whose table holds a **fresher** position for `dst` than
the frame's `dst_pos` **rewrites `dst_pos`**. Stale targets get corrected in flight
as they approach the area.

### 5.2 Contention-based geographic forwarding (GEO mode)

GhostWave uses *receiver-based* geographic forwarding. Senders don't pick a next hop from a
neighbor table that might be stale. They transmit **anycast** (`next_hop = 0`), and the
receivers decide among themselves:

1. Transmitter T sends the frame with `fwd_pos = T's position`.
2. Every receiver R computes **progress** `p = d(fwd_pos, dst_pos) − d(R, dst_pos)`.
3. If `p < 150 m`, R stays silent.
4. **Forwarding area.** If T has ≥ 10 fresh neighbors, the first attempt is *narrow*:
   only receivers inside a circle of diameter D = 2.5 km, starting at T and pointing at the
   target, may contend. Any two such nodes are close enough to hear each other, so the
   hidden-terminal problem can't fork the packet into parallel chains. Retries, and any
   sender with fewer neighbors, set the `wide` bit and drop this restriction.
5. R computes a **score** `s = 1 − clamp(p · q / R_max, 0, 1)`. Here
   `q = clamp((RSSI − sensitivity)/10 dB, 0.2, 1)` penalizes marginal links, and `R_max` is the
   preset's *maximum* range (6 km for Trail). Normalizing by typical range saturates the score
   for masted nodes, so every candidate fires at once.
6. R schedules its forward after `(s·K + W)·airtime(frame) + U(0, 120 ms)`, with K = 3.
   **Destination-first window:** W = K + 1 when the target is within 0.4·R_max of T
   (it probably heard T directly, so let it ack first), otherwise W = 0.
7. Before transmitting, R does **CAD**. R **cancels** if it hears *any* other node forward the
   frame first, even one with less progress. The first forwarder has custody, and a second
   one would fork the chain.
8. T treats hearing a forward with progress ≥ 75 m, a `LINK_ACK`, or the E2E ACK as an
   **implicit ack**. Without one it retries: up to 3 tries if it knows a closer neighbor,
   otherwise 2, and a failed narrow attempt always gets one wide retry. After that, it
   moves the frame to its **DTN store** (§5.4).
9. A custodian that hears its upstream *retrying* (because the implicit ack was lost) sends
   a `LINK_ACK` so the upstream stops. The final recipient of a GEO frame does the same.
   Candidates that overhear that `LINK_ACK` cancel.

Why this beats both incumbents for mobile nodes:
- No neighbor table needs to be correct at send time. Whoever is *actually* in range and
  closer right now takes it.
- No learned path can go stale (MeshCore's direct-path failure mode).
- One transmission per hop instead of one per node (Meshtastic flood).

### 5.3 SPRAY mode (destination location unknown)

If the source has no position for `dst`, it uses **binary spray-and-wait** with L = 8 copies.

- Holder with `c > 1` copies meets a neighbor (via its beacon) not in its `given` set
  → sends a `UNICAST` frame carrying `⌊c/2⌋` copies. After the neighbor's `LINK_ACK`, the holder keeps `⌈c/2⌉`.
- Holder with `c = 1` only delivers directly to `dst`.
- **Any holder that learns `dst`'s position switches the message to GEO mode.** Spray finds
  the right area, then geo routing takes it the rest of the way.

### 5.4 DTN store (store-carry-forward)

Each node has a **custody store** (firmware: 64 entries × ≤ 200 bytes = 12.8 KB).

- Entries enter on: GEO void (no progress after retries), SPRAY custody, UNICAST receipt.
- **Re-attempt triggers:**
  - a beacon from a neighbor closer to `dst_pos` by ≥ 150 m,
  - a beacon from `dst` itself (→ UNICAST direct delivery),
  - learning `dst`'s position (SPRAY → GEO),
  - own movement ≥ 250 m (re-check the neighbor table).
- Min 30 s between attempts per entry.
- **Purge** on overheard E2E `ACK`, on TTL expiry (default 6 h, SOS 24 h), or on eviction
  (lowest priority first, then oldest).
- The `dtn_summary` Bloom filter in beacons lets a spray holder skip handing copies to a
  neighbor that already carries the message. A filter with more than 32 of its 64 bits set is
  ignored for this: about one message in four would look held when it is not. Delivery to `dst`
  is never filtered. Store-carry GEO retries are not either: they go to whichever neighbor is
  best, and the resend is how the sender learns a neighbor took the message.

### 5.5 End-to-end ACK

`dst` replies with an `ACK` (40 bytes) in GEO mode toward the data's `src_pos`. Any node
that overhears the ACK purges its copy of that message from its store and pending queues.
ACKs are not stored in DTN. From wire revision 2 the ACK carries an 8-byte receipt MAC that
only the originator can check (§9.1.2).

### 5.6 Loops and limits

- `hops_left` starts at 15.
- GEO progress is strictly positive per hop, so loops can only form if `dst_pos` is rewritten
  mid-flight. `hops_left` bounds that case.
- Dedup cache: 256 entries of `(src, msg_id)` with a 1 h lifetime.

---

## 6. Channel access

**CSMA with CAD:** before every transmission, run channel-activity detection. If the channel is
busy, back off for a random 50–600 ms. Priority frames go first in the queue.

### 6.0 Why not GPS-timed slots (tested and rejected for v1)

v0.1 of this doc proposed slotted ALOHA aligned to GPS time, with every 8th slot reserved for
SOS. In simulation it was **worse than CSMA in every scenario**:

- trail: +36% airtime per delivered message
- busy: 37% delivered within 60 s, against 99.7% with CSMA

Slotted ALOHA beats *pure* ALOHA. But LoRa CAD gives real carrier sense, and lining every
start up within a 40 ms window throws that away. GPS time remains available for a future
SOS "quiet window" scheme, which needs its own evaluation.

### 6.1 Airtime budget

Every node runs a token bucket on the traffic it **originates** (its messages, ACKs and
beacons). Relayed traffic is exempt, because throttling relays throttles everyone else's
messages:

- rate = `max(2 %, 30 % / (fresh_neighbors + 1))` of airtime
- depth = 8 s of airtime
- regional duty-cycle cap enforced on top (EU 869.525: 10 %)
- **SOS frames bypass the fair-share bucket** but never the regulatory cap.

The simulation's scenarios have no misbehaving or chatty nodes, so the budget showed no
measurable effect either way. It stays as a fairness guard, but it is **not yet a proven
benefit**.

### 6.2 Adaptive beaconing

- Beacon when moved ≥ 250 m, or every 15 min. Never more often than every 60 s.
- Both intervals stretch by `measured_util / 25 %` when the channel is busier than 25 %.
- Position traffic is **1-hop** only. Positions spread by gossip, not by flooding.
- **Recovery from a lost exchange.** A node's beacon and any early answers are one exchange, and
  a collision can lose all of them. Waiting for the 15-min beacon then stalls whatever the node
  carries, so a node retries a beacon nobody answered:
  - **When.** After its first beacon at boot if it knows no neighbor; after a beacon sent for a
    ≥ 250 m move while it holds a stored message or SOS; and while it holds one with no fresh
    neighbor at all. Stationary nodes with neighbors never retry.
  - **How.** Up to 3 retries per episode, about 20, 60 and 140 s after the trigger (25 % jitter on
    each gap), carrying `seek` (bit 5). Hearing any neighbor's beacon ends the episode. A node
    still moving (> 20 m between checks) waits without spending a retry, since its next move
    beacon does the job. Retries pause while channel utilization is over 25 %.
  - **Answers.** Every node hearing `seek` beacons early, at a random point in a window of
    2 beacon airtimes × (fresh neighbors + 2), capped at 8 s, and ≥ 10 s since its last beacon.
    A fixed 0.2–2 s window is too tight at SF9, where a beacon is 464 ms on air.
  - **Bound.** A token bucket shared by all of these: 3 tokens, one back per 15 min. So at most 3
    extra beacons in a burst and 4 per hour after that. A retry also resets the 15-min timer, so
    an isolated holder sent 11 beacons in 2 h against 9 without recovery in the host test.
  - **IDENT.** IDENT is 1-hop, so hearing one proves its sender is in range even if its beacons
    are lost. A node holding a message that hears IDENT from a peer with no fresh neighbor entry
    sends a beacon with `next_hop` = that peer (0.5–3 s later, one token).

---

## 7. Reliability summary

| Situation | What happens |
|---|---|
| Connected path exists | GEO forwarding, ~1 transmission per hop, E2E ACK |
| Path breaks mid-flight | Custodian stores it, re-attempts when topology changes |
| Destination moved | Fresher `dst_pos` rewritten en route; DTN catches the rest |
| Destination location unknown | Spray-and-wait until someone knows where it is, then GEO |
| Network partitioned | Carried by moving nodes until the partition heals |

---

## 8. SOS lane

- `SOS` packet: type 0x06, priority 2, mode SCOPED_FLOOD, hops 15, `dst` = broadcast,
  **never encrypted** (anyone in range must be able to help). Position + age travel in
  `src_pos`. Payload: `seq` (2), accuracy (1, 4 m steps, 0xFF unknown), battery % (1), free text
  (≤ 60 B).
- The originator re-sends every 5 min with a fresh position, an incrementing `seq` and a fresh
  `msg_id`. A newer `seq` supersedes older ones in every store (one entry per originator).
- **Scoped flood:** a node that hears a new `seq` rebroadcasts it once after a random
  0–2 airtimes + 120 ms, and cancels if it hears the same `seq` twice meanwhile. Relays
  re-flood a *superseding* `seq` at most every 15 min per originator (they still store each
  one). In simulation, re-flooding every 5-min update tripled SOS airtime with no gain in reach.
- Every node that hears an SOS **stores it for 24 h** and offers it to every new neighbor it
  meets (one not heard for 20 min) whose beacon Bloom filter lacks that `(src, msg_id)`. An offer
  restarts the scoped flood (hops 15) in the neighbor's partition, after jitter, and is
  cancelled if another holder offers first. Expiry is checked both during periodic cleanup
  and when an SOS arrives, so an expired entry cannot suppress a newly received sequence. A beacon carries `carrying_sos`. A node that sees it
  from a new neighbor beacons early (0.2–2 s later, ≥ 10 s since its last beacon), so the
  carrier gets the Bloom filter it needs without waiting up to 15 min.
- **Lost offers are re-offered.** An offer is one frame, and a hidden terminal (a third node that
  can't hear the offerer) can collide with it. A beacon from a *known* neighbor (heard within
  20 min) that still carries no SOS (`carrying_sos` = 0) and whose Bloom filter lacks the seq
  gets a re-offer: at least 60 s after the last offer, then 120, 240 and 480 s (capped at
  15 min), and not within 60 s of the holder hearing the seq, while its scoped flood may still
  get there. A neighbor that carries an SOS but is one seq behind isn't re-offered: relays
  re-flood superseding seqs only every 15 min by design, and in simulation re-offering to those
  neighbors tripled beacons and SOS frames.
- **Offers wait for beacon answers.** Neighbors answer a carrier's beacon with their own,
  0.2–2 s after hearing it, and the carrier offers as soon as one answer shows a filter that
  lacks the SOS. Another neighbor out of the carrier's hearing may still be about to answer,
  and its beacon then collides with the offer at the node it was for. So an offer waits until
  the answers to the carrier's last beacon are done: its airtime, 2 s of answer jitter (a seek's
  window for a seek beacon) and one more beacon airtime. A neighbor that lacks the carrier's key
  also asks for its IDENT 0.5–5 s after hearing that beacon, so the hold runs to 5 s plus an
  IDENT's airtime: about 5.8 s at the Trail preset, small next to the 60 s a lost offer costs.
  Offers also wait, checked when the offer would go out, for answers that a node the
  carrier hears may send while sitting next to the neighbor being offered, out of the
  carrier's hearing:
  - to the last DATA or ACK the carrier sent or heard: the next hop's LINK_ACK or the
    destination's ACK (sent at once), or a geo relay of it (after up to 2 airtimes of
    contention jitter); the longer of the two, about 2 s for an 83-byte DM. A heard frame
    counts too: a neighbor relaying the carrier's DM to its destination draws an ACK the
    carrier may not hear;
  - to the last beacon the carrier heard: the sender's other neighbors may answer it within
    2 s, and that beacon is often the one that prompted the offer (about 2.6 s);
  - to an IDENT the carrier sent to ask a node for its key: the answer comes 0.1–1 s later.

  These were the causes of the intermittent vmesh failure
  ([SOS_RELIABILITY.md](verification/SOS_RELIABILITY.md)). An offer waits for these answers at
  most 10 s past its own ready time, so steady traffic cannot keep it off the air. Other frames
  are not held: only an offer is a single frame whose loss costs a minute or more. Traffic the carrier cannot
  predict (an IDENT ask prompted by a frame other than our beacon, an answer held back by a
  rate limit, a third node's own traffic) can still collide; the probe and re-offer recover it.
- **Weak links are re-checked sooner.** A beacon decoded less than 10 dB (two fading standard
  deviations) above the demodulation floor most likely rode a lucky fade, and an offer sent
  back over that link is likely lost. The margin is the SNR over the SF's limit (about −2.5 dB
  per SF step: −12.5 dB at SF9), or the RSSI over the configured sensitivity when the radio
  reports no SNR. The offer still goes out, since it costs one frame and may get through, but
  the next re-offer and its probe come after 15 s (plus up to 25 % jitter) instead of 60 s,
  when a walking carrier is likely in better range. And a beacon that still lacks the seq is
  proof the last offer was lost: when it is at least 6 dB stronger than the beacon that offer
  was made on, the carrier offers again at once (3 s after the last offer went out, so a beacon
  that crossed it in flight doesn't count). Each neighbor gets at most two such quick re-checks,
  and they don't count among the four re-offers; after them the normal 60/120/240/480 s backoff
  applies, so a link that stays at the edge isn't hammered. A quick re-check also skips the
  "not within 60 s of hearing the seq" rule: the neighbor's beacon already shows the flood
  didn't reach it, and at worst it drops a duplicate.
- **Probes.** A stationary neighbor beacons only every 15 min. So each offer to a neighbor
  carrying no SOS, or offer held back by those gaps, schedules a **probe**: a beacon with
  `next_hop` = that neighbor, sent when a re-offer becomes allowed plus up to 25 % jitter. The
  neighbor answers with an early beacon (0.2–2 s, ≥ 10 s since its last). Probes stop after four
  re-offers. They are dropped once the neighbor's filter has the seq, it carries an SOS, or it is
  heard relaying ours. At most 8 are pending.
- **The first holder rechecks.** A node that gets an SOS for the first time from an offer
  addressed to it is the only holder in its partition, and its relay is a single frame. It
  schedules a probe for each fresh neighbor except the sender (60 s plus up to 25 % jitter); a
  neighbor heard relaying the SOS drops out. Before this, one lost relay left that neighbor
  without the SOS until its next 15-min beacon.
- A node holding no SOS also beacons early for a *known* neighbor carrying SOS, once per distinct
  Bloom filter it shows. This covers a carrier that left, picked up an SOS elsewhere and came
  back within 20 min, which isn't "new" to anyone.
- Before these rules, one lost offer, or a carrier returning to known neighbors, stalled the SOS
  for 15–20 min. The 4-node UDP demo showed it in about 1 run in 8, and host tests now reproduce
  both cases.
- **Early re-send by the originator.** The originator's first frame of a seq is the only copy
  until someone relays it, and a half-duplex neighbor that is transmitting at that moment (say,
  forwarding a DM the originator just sent) misses it. Without this rule, nobody got the SOS
  until the 5-min repeat. So after sending a seq, if the originator has a fresh neighbor (heard
  within 20 min) and hears no copy of that seq (same `src`/`seq`, any `prev_hop`: a relay or an
  offer), and no neighbor beacon whose Bloom filter holds it, within 15 s plus 0–5 s jitter, it
  re-sends the same frame (same `seq` and `msg_id`, so holders drop it as a duplicate). If there's
  still no echo, it re-sends once more 30 s (+ jitter) later, for at most two early re-sends per
  seq. Each echo wait starts when its frame actually leaves the queue, including a retry held
  behind a busy channel. A failed radio transmission still schedules a bounded retry. Once any of its seqs has
  been heard back, the rule is off until `stopSos`/`startSos`. At that point a neighbor holds the
  SOS, and a later seq that is lost only leaves a stale position until the next repeat. Relays
  don't re-flood superseding seqs within 15 min anyway, so their silence would mean nothing.
  With no fresh neighbor there's nothing to re-send to, and a newcomer gets an offer instead.
- **Stop and restart.** `stopSos` cancels the originator's queued original or early retry
  and disables further periodic origination. An update or five-minute refresh also cancels
  the previous queued originator frame before enqueueing the newer seq. Restarting after
  a stop resets echo suppression; the existing 60 s origination rate limit still applies.
  Stop is not a network-wide recall: stored SOS entries and carrier offers retain their
  existing 24 h TTL, and relaying other originators' SOS is unaffected.
- SOS jumps every transmit queue and bypasses fair-share budgets.
- Any node marked `responder` (or a gateway) replies with `SOS_ACK` (type 0x07, scoped flood,
  payload = acked `seq`; from wire revision 2 also an Ed25519 signature and the responder's key,
  §9.1.2) to each new `seq`. Phones show a big "help acknowledged by X" banner.
  `SOS_ACK` is flooded but not stored.
- Rate limit: a node may originate at most 1 SOS per 60 s, so nobody can wedge the
  channel accidentally.

---

## 9. Security

### 9.1 v1 (prototype)

- **DMs:** X25519 ECDH between the Ed25519-derived keys, then a KDF, then ChaCha20-Poly1305
  (RFC 8439, 16-byte tag replacing the 4-byte MIC). The KDF is
  `BLAKE2b-256(shared || min(pubA, pubB) || max(pubA, pubB) || "ghostwave-dm-v1")`, not
  HKDF, because the Monocypher core has BLAKE2b but no SHA-256/HKDF.
  Our X25519 secret is the first 32 bytes of `SHA-512(Ed25519 seed)` (the RFC 8032 signing
  scalar before clamping, which X25519 clamps the same way); a peer's X25519 public key is
  the Edwards→Montgomery map of its Ed25519 key (`crypto_eddsa_to_x25519`). Both sides
  derive the same DM key. Peer keys come from IDENT (§4.5, trust on first use) or are pinned
  by the host.
  The nonce is `src (4 LE) || msg_id (4 LE) || 0 (4)`.
  The associated data is the 19-byte header with byte 2, `prev_hop`, `next_hop`, the mode
  bits and the `has_fwd_pos` / `has_dst_pos` flags zeroed, followed by `src_pos` + age when present.
- **Channels:** pre-shared 256-bit key, same AEAD. The sender uses the DM key if it has the
  peer's key, otherwise the channel key. The receiver tries the DM key, then the channel key.
  Relays forward ciphertext they can't read. A frame that fails authentication is dropped
  without touching the dedup cache, so a forgery can't block the real frame.
  `requireEncryption` drops plaintext DATA.
- Only DATA is encrypted. ACK, LINK_ACK, BEACON and SOS keep the CRC32-C MIC. IDENT is
  signed (Ed25519) instead. From wire revision 2, receipts also carry a MAC and SOS_ACK a
  signature (§9.1.2).
- **Beacons:** a node with a channel key sets `has_mac` and appends a 4-byte MAC: keyed
  BLAKE2b, truncated, over `src`, `msg_id`, `next_hop`, `fwd_pos` and the body before the MAC.
  It is cheap and stops casual spoofing, nothing stronger: 32 bits can be brute-forced on the
  air given enough attempts, and a captured beacon can be replayed. Beacons still carry the
  CRC MIC, so nodes without the key decode them normally. By default a wrong or missing MAC is
  only counted, because a node with another channel key (or none) is still a usable relay.
  With `requireBeaconMac` (`--require-beacon-mac`) and a channel key, such beacons are dropped.
- **Replay:** dedup cache plus the per-source msg_id window.
- Library: Monocypher 4.0.2 core plus its optional SHA-512/Ed25519 add-on
  (`monocypher-ed25519`), vendored and pinned in `firmware/third_party/monocypher` (hashes in
  its README), used on both MCU and Linux. The add-on is used instead of Monocypher's default
  EdDSA (BLAKE2b-based) so signatures are plain RFC 8032 Ed25519 that any library can check;
  the host tests include the RFC 8032 §7.1 vector. The RFC 8439 test vector in the host tests
  checks that it interoperates with libsodium's `crypto_aead_chacha20poly1305_ietf`.
- **Nonce uniqueness (wire revision 2, §9.1.1).** The nonce is unique only while `(src, msg_id)`
  is, under each key. Up to revision 1, `msg_id` was a random 32-bit value from a non-cryptographic
  generator. That had two faults:
  - Collisions became likely after ~65 k messages per source (birthday bound).
  - ghostwaved seeded that generator from the node ID alone, so every restart of a Pi node
    replayed the same `msg_id` sequence. The first DM after each restart reused the first nonce
    of the previous run under the same key: ChaCha20 keystream reuse, which leaks the XOR of two
    plaintexts, and Poly1305 key reuse, which allows forgeries. MCU boards seeded it from the
    hardware RNG and had only the birthday problem.

  From revision 2, every sealed DATA frame (DMs and channel messages) takes its `msg_id` from a
  per-node counter:
  - It counts up by one per sealed frame; DMs and channel messages share it.
  - The node saves a high-water mark 128 ids ahead **before** using any id below it:
    `<key file>.msgid` on ghostwaved (written to a temporary file, fsynced, renamed); `msgid`
    in NVS on ESP32; `/gw/msgid` (temporary file and rename) on nRF52. After a restart the
    counter resumes at the saved mark, so at most 128 ids are skipped and none is reused.
  - If the mark cannot be saved, the node refuses to send encrypted messages (and counts
    `msgIdSaveFail`) rather than risk reusing an id.
  - With no saved mark (first boot after the update, or a port without storage), the counter
    starts at a random 31-bit point. That is no worse than revision 1, and only for the ids
    used before the first mark is written.
  - It stops at 0xFFFFFFFE instead of wrapping: about 4 billion messages, far beyond a node's life.
  - ghostwaved now seeds its generator from the OS random source; `--rng-seed N` fixes it
    only to replay a virtual-mesh run.
  - Unencrypted frames (BEACON, SOS, ACK, DIAG) keep random `msg_id`s: no nonce depends on them.

  The nonce construction and the frame format are unchanged, so revision 1 nodes open revision 2
  frames, and the reverse, with no negotiation (host test `testMsgIdCounter` opens a revision 2
  frame with the revision 1 nonce built by hand).

  Remaining limits:
  - Uniqueness is per `src`. Two nodes that share a channel key and hold colliding 32-bit node
    IDs (§9.2) could repeat a nonce under that key.
  - Restoring a key file onto a second machine (or deleting `.msgid` while keeping the key)
    can repeat ids. Never run two nodes from one identity.
  - **This change needs an independent cryptographic review before it is relied on.**

### 9.1.1 Wire revisions within version 1

The header's 3-bit version field stays 1, and `decode()` drops any other value. Bumping it would
split a mixed mesh into two meshes that cannot relay for each other. Changes that older nodes can
still parse and relay are therefore numbered as **wire revisions** of version 1 (`kWireRevision`
in `packet.h`):

| Revision | Changes | Older nodes |
|---|---|---|
| 1 | the original v1 | — |
| 2 | Sealed DATA `msg_id` from a saved counter (§9.1). ACK and the destination's LINK_ACK carry an 8-byte receipt MAC; SOS_ACK carries an Ed25519 signature and the responder's key (§9.1.2). | Parse, relay and open every revision 2 frame. They ignore the receipt MAC and the SOS_ACK signature, so they gain no protection from them. |

The client protocol reports how each receipt was proven from minor 18 (`Delivered.proof`,
`SosAckReceived.proof`, docs/CLIENT_PROTOCOL.md). `firmware/pi/tools/vmesh_interop.sh` runs a
revision 1 build against a revision 2 build in all four pairings.

### 9.1.2 Authenticated receipts (wire revision 2)

Before revision 2, ACK, LINK_ACK and SOS_ACK carried only the CRC, so anyone in range could show
"delivered" for a message that never arrived, stop the sender's retries, or show a false "help
acknowledged".

**Message receipts.**
- The destination of a sealed DATA frame appends an 8-byte MAC to its end-to-end ACK. It
  appends the same MAC to the LINK_ACK it sends when the frame was handed straight to it, since
  that link ack can be the sender's only receipt. The LINK_ACK payload becomes
  `type, src (4), mac (8)`.
- The MAC is keyed with the key that opened the frame: the DM key, or the channel key when the
  sender had no DM key and fell back to it. It is BLAKE2b-64, keyed with
  `BLAKE2b-256(key, "ghostwave-ack-key-v2")`, over
  `"ghostwave-ack-v2" || acker || originator || msg_id`. The subkey keeps the AEAD key
  for the AEAD alone.
- The originator checks a receipt for its own message **before** changing any state. A
  receipt that fails is dropped and counted in `ackForged`: it reports nothing, and the
  message stays in the store for its retries. The proof is reported to the app:
  - `2` (full): MAC under the DM key.
  - `1` (partial): MAC under the channel key, which every channel member could forge.
  - `0` (none): no MAC, as a revision 1 node sends.
- A message can be reported twice: first unproven (an older node's link ack), then once
  more if a better-proven receipt follows.

**Downgrade.** A forger could strip the MAC and pose as an older node. Two limits apply:
- Once a peer has sent one valid DM-key MAC, MAC-less receipts from that peer are refused.
  This flag is held in RAM only, so the downgrade window reopens after a restart.
- `requireAckMac` (`ghostwaved --require-ack-mac`) refuses every MAC-less receipt. Use it
  once every node in the mesh runs revision 2.

**What it does not cover.**
- Relays hold no key, so they still purge their DTN copies on any ACK they overhear. A forged
  ACK can still cost a relay's copy, but it no longer fakes the receipt or stops the source's
  own retries.
- A LINK_ACK from a relay (not the destination) remains unauthenticated: hop-by-hop links share
  no key.
- 64 bits resist online guessing over LoRa. A captured receipt is valid only for its own
  `msg_id`, which never repeats (§9.1).

**SOS acknowledgements.** SOS is unencrypted on purpose, so that any stranger can help, and a
responder may never have exchanged keys with the person in trouble. There is no shared key to
MAC with, so the SOS_ACK is signed instead:
- The payload is `seq (2) || Ed25519 signature (64) || responder's Ed25519 key (32)`, a
  121-byte frame. The signature covers
  `"ghostwave-sosack-v2" || responder || SOS source || seq`.
- The key travels in the frame so the source can check it without having heard the
  responder's IDENT. The key must hash to the responder's node ID. If the source already
  holds a key for that node (pinned, or learned by IDENT), the frame's key must match it.
- An SOS_ACK with a bad signature or a mismatched key is dropped (`sosAckForged`). An
  unsigned one, from a revision 1 responder, is still shown, marked unverified: hiding a
  possibly real acknowledgement is worse for someone in trouble.
- The source reports the proof:
  - `2`: signed by the key it already held for that node.
  - `1`: signed by a key new to it.
  - `0`: unsigned.

The trade-off: a signature proves *which key* acknowledged, and stops anyone from
acknowledging in the name of a known contact (a pinned SAR team, a trip partner). It cannot
prove that an unknown responder is a genuine helper, because anyone can make a key. The app
must present a proof `1` acknowledgement as "acknowledged by an unknown node", not as help on
the way. The cost is airtime: about 4.8 times the old 25-byte SOS_ACK, sent up to three times
per responder per seq. The 32-bit node-ID collision attack (§9.2) also applies to proof `1`
acknowledgements.

**Both changes need an independent cryptographic review before they are relied on.**


### 9.2 Known weaknesses in v1

- Node IDs are 32 bits, so finding a key whose ID collides with a chosen victim's takes
  ~2^32 Ed25519 key generations (hours on a GPU). IDENT's trust on first use stops this from
  replacing a key a node already holds (it raises a key-change warning instead), but a node that
  first hears the attacker's IDENT, or has evicted the victim's learned key, will trust the
  attacker. Pin keys (QR code) for contacts that matter; a longer ID is a v2 question.
- IDENT names carry no timestamp, so an old signed IDENT can be replayed to revert a peer's
  name (never its key).

- `fwd_pos`/`dst_pos` are unauthenticated hop-to-hop, so a malicious node can attract or
  blackhole traffic (true of every LoRa mesh today). Mitigation planned: neighbor
  reputation from implicit-ack success rate.
- Location gossip leaks positions to everyone on the channel. A per-node **privacy mode**
  should publish only a coarse (1 km) position and accept spray-only delivery.
- Receipts (wire revision 2, §9.1.2): the end-to-end ACK and the destination's LINK_ACK carry a
  MAC, and SOS_ACK is signed. Relays still cannot check receipts and purge their copies on any
  ACK, and relay LINK_ACKs stay unauthenticated. Revision 1 nodes, and forgers posing as them,
  send no MAC unless `requireAckMac` is set.

### 9.3 Group channels (v1.1)

A group channel is a name plus a pre-shared 256-bit key. Everyone who holds the key can read and
write it, so the key is shared like a password, in person: the app shows it as a QR code
(`ghostwave-ch:<name>:<key hex>`). This is separate from the single network channel key above,
which stays the unicast fallback and the beacon MAC key.

- **Frame:** `DATA` with `dst` = broadcast and mode `SCOPED_FLOOD`, sealed with the channel key
  (same AEAD and nonce as §9.1). `hops_left` starts at `channelHops` (default 3), so a message
  reaches members up to four radio hops from the sender. The 128-byte frame leaves 86 bytes of
  text after the header, the sender position and the tag.
- **Which channel:** the frame names none. A receiver tries each key it holds (a node joins up to
  8) and delivers the message under the first one that opens it. Non-members learn nothing but
  the sender and the frame size. Hosts tell channels apart by a 32-bit ID derived from the key,
  `SHA-512("ghostwave-chan-v1" || key)[0..3]`. The ID never goes on the air.
- **Relaying:** every node relays a channel frame once, member or not, after a random delay of up
  to two frame airtimes plus jitter. Like the SOS flood (§8), a pending relay is cancelled once two
  copies have been heard. Duplicates are dropped by `(src, msg_id)`.
- **Best effort:** no store-and-forward, no end-to-end receipt. To cover a lost first frame, the
  sender treats a neighbor's relay of its frame as an implicit ack. Without one, and with a
  neighbor heard in the last five minutes, it sends the same frame again after about 4 s and
  then about 8 s (at most twice). Receivers drop the copies.
- **Limits:** no membership control or key rotation (§9.4). Removing someone means making a new
  channel. Channel frames spend the originator's airtime budget like any own traffic (§6.1).

### 9.4 v2

Sender-key group rotation (remove a lost device from a channel), and a double-ratchet
for DMs once a session exists.

---

## 10. Client protocol (phone ↔ node)

Specified in [CLIENT_PROTOCOL.md](CLIENT_PROTOCOL.md), schema in `proto/ghostwave.proto`
(protocol version 1).

- Transports: TCP (Pi daemon, `ghostwaved --client-tcp`); BLE (a GhostWave GATT service) on
  the nRF52 boards and, from firmware dev.10, the ESP32 boards; USB serial on the MCU boards
  (dev.19). All carry the same frames ([CLIENT_PROTOCOL.md](CLIENT_PROTOCOL.md) §1).
- Framing: `0x94 0xC3 len_lo len_hi version` + protobuf `ToRadio`/`FromRadio`, at most
  180 bytes a frame so one frame fits one BLE write. The same framing idea as Meshtastic,
  so existing serial tooling is easy to adapt, but the schema is ours.
- The node side is a small hand-written protobuf codec in `firmware/core`, shared by the
  daemon and the MCU firmware; apps generate code from the `.proto`.
- Events that arrive with no client connected are held (64, in RAM) and replayed on the
  next `Hello`.

---

## 11. Bridge (v1.x)

A Pi with two radios (or one radio + MQTT) translates:
- GhostWave DATA ↔ Meshtastic TEXT_MESSAGE_APP on a configured channel
- GhostWave DATA ↔ MeshCore channel/DM via a companion-protocol link

Identity mapping is explicit (the user pairs contacts). The bridge never forwards SOS
*into* other meshes without user opt-in.

---

## 12. Regulatory

- US 902–928 MHz: Part 15.247 allows up to 1 W only for frequency hopping (≥ 50
  channels when the 20 dB BW is < 250 kHz) or for digital modulation with a 6 dB BW
  ≥ 500 kHz. A single fixed BW125 channel meets neither test. High-power fixed-channel
  LoRa is a grey area that existing hobby projects live in; otherwise you fall back to
  Part 15.249's much lower field-strength limit. **Action item: have a compliance
  consultant choose the rule path (likely a hopping or hybrid mode) before selling
  hardware.** Firmware must cap the E22P's 30 dBm output per preset.
- EU 869.4–869.65 MHz: 500 mW ERP, 10 % duty cycle. Enforced in the MCU firmware (`region eu868`):
  a sliding hour of airtime, counted in RAM, so a reboot forgets it. At the cap, frames wait up to a
  minute and are then dropped until airtime frees up. As §6.1 says, this includes SOS. The Pi
  daemon `ghostwaved` has no duty-cycle limiter: on EU frequencies it is not compliant as it stands.

---

## 13. Open questions

1. `R_max` and the forwarding-area diameter D per preset: measure them in the field. Make them
   adaptive (for example, D from the median distance at which neighbors still hear each other).
2. Privacy vs. routing: simulated in §14 (keep cells ≤ 1 km if `fwd_pos` is coarsened too). Still
   needs a field check; no radio has run this.
3. Spray copy count L vs. network size: simulated in §14 (keep L = 8; L = 4 at about 80+ nodes).
   Still needs a field check.
4. The forwarding area helps dense meshes a lot but costs sparse ones some latency (§14).
   The 10-neighbor gate is a first guess.
5. Bridge identity model.
6. The client protocol (§10) is implemented on the Pi daemon and the MCU boards. Implemented since v0.1: ChaCha20-Poly1305
   AEAD for DATA (DM + channel keys), the SOS lane (§8), IDENT (§4.5, including the Pi daemon,
   which generates an Ed25519 identity; peer key files are optional and `--legacy-x25519` keeps
   an old X25519 key, with no IDENT sent), Ed25519 → X25519 secret-key conversion and
   velocity in beacons (sent and stored; no forwarding decision uses it yet), the beacon
   MAC (§9.1) and Bloom-filter use for spray hand-offs (§5.4).
7. SOS cost: in backcountry with 6 concurrent SOS events the lane still spends ~3× flood3's SOS
   airtime. Per-15-min Bloom keys cut it by a fifth and channel load is not what limited reach
   (§14, simulation only). The firmware keeps per-`msg_id` keys until someone adopts that.

---

## 14. Simulation results (sim/ghostsim.py, 3 seeds each)

Same mobility, traffic and radio model for every protocol: SF9/BW125, path-loss exponent 3.5,
5 dB fading, capture, half-duplex, CAD. Baselines are *simplified models* of Meshtastic
(managed flood) and MeshCore (repeater flood + learned paths), not their firmware.

| Scenario | Protocol | Delivered | ≤ 60 s | Median latency | Airtime / delivered msg |
|---|---|---|---|---|---|
| **trail** (8 km, 50 nodes) | flood (hop 3) | 99.9 % | 99.9 % | 1.0 s | 21.9 s |
| | path-learning | 100 % | 100 % | 0.8 s | **5.4 s** |
| | **GhostWave** | 100 % | 99.8 % | 1.0 s | 5.7 s |
| **backcountry** (25 km, 40 nodes) | flood (hop 3) | 45.9 % | 44.3 % | 1.8 s | 25.5 s |
| | flood (hop 7) | 62.9 % | 60.2 % | 2.5 s | 30.2 s |
| | path-learning | 21.0 % | 21.0 % | 0.9 s | 7.8 s |
| | **GhostWave** | **98.7 %** | 54.4 % | 26 s | 25.7 s |
| **busy** (5 km, 120 nodes) | flood (hop 3) | 90.9 % | 11.4 % | 419 s | 22.0 s |
| | path-learning | 95.7 % | 50.5 % | 54 s | 10.1 s |
| | **GhostWave** | **100 %** | **99.7 %** | **1.4 s** | **4.2 s** |

Ablations (which pillar does the work):

| Variant | trail air/msg | backcountry delivered | busy ≤ 60 s |
|---|---|---|---|
| GhostWave | 5.7 s | 98.7 % | 99.7 % |
| without DTN | 5.7 s | **49.1 %** | 99.9 % |
| without forwarding area | 6.8 s | 98.3 % (≤60 s: 64.5 %) | **85.2 %** |
| without airtime budget | 5.7 s | 97.9 % | 99.9 % |
| with GPS slots | 7.8 s | 98.3 % | **37.3 %** |

**Takeaways**
- **DTN is the backcountry win.** It doubles delivery in partitioned terrain. The price: about half
  of those messages arrive after a minute or more, because someone had to carry them.
- **Duplicate-free geographic forwarding is the busy-mesh win.** It uses 5× less airtime than flooding
  and 2.4× less than path-learning, with sub-2 s latency, while flooding collapses.
- In a well-connected mesh with good fixed repeaters, **MeshCore-style path-learning is
  already excellent**. GhostWave matches it there. It doesn't beat it.
- GPS slots were rejected (§6.0). The airtime budget is unproven (§6.1).

### SOS reach (`--sos`, backcountry, 10 seeds × 6 SOS events)

Each SOS starts at a random mobile node at a random time and is re-sent every 5 min until the end
of the run. Metric: time until **any fixed node** holds it. flood* sends it as a plain hop-limited
flood. Results in `sim/results/backcountry.sos.txt` (`--seeds 10 --kinds`).

| Protocol | Reached | ≤ 60 s | Median | p90 | Worst | SOS airtime / run |
|---|---|---|---|---|---|---|
| flood (hop 3) | 100 % | 83 % | 1 s | 301 s | 3001 s | 455 s |
| flood (hop 7) | 100 % | 92 % | 1 s | 5 s | 2101 s | 769 s |
| **GhostWave** | 100 % | 87 % | 1 s | 100 s | 2272 s | 1491 s |

Most SOS events reach a fixed node within seconds whatever the protocol. Against flood3, the epidemic store
cuts the p90 to a third and the worst case by a quarter. flood7's wider instant flood still wins the p90 at half the
airtime, so the SOS lane is **not yet a clear win** on this metric (§13 item 7). Its
other job is getting the SOS to every node and keeping it there for 24 h. This metric doesn't
measure that.

Re-offers to known neighbors (§8) changed these numbers mostly by reshuffling the random
stream: the probe jitter draws from the same RNG, so every seed plays out differently. Over 50
seeds (300 events) they lifted reach within 60 s from 89.3 % to 90.0 % and within 300 s from
93.0 % to 94.3 %, and cut the p90 from 83 s to 56 s. The tail beyond 15 min, where a carrier has
to cross a partition, didn't change (worst case 1800 s before, 2272 s after). SOS airtime and
beacon counts stayed within 1 %. A first version also re-offered to neighbors one seq behind,
which tripled beacons and SOS frames, because relays re-flood superseding seqs only every
15 min by design. The rule now applies only to neighbors carrying no SOS at all.

The originator's early re-send (§8), over the same 50 seeds (`SOS_RESEND_MAX` 0 vs 2, every
other rule unchanged): reach within 60 s rose from 90.0 % to 95.0 % (within 30 s from 88.7 % to
94.3 %), and the p90 fell from 56 s to 16 s. The worst case is still a partition crossing (2272 s
before, 1904 s after). SOS airtime rose 1.1 % (1428 to 1444 s per run) and total frames 0.02 %. On
`trail` (dense, 50 seeds) every event already arrives within 4 s, and nothing changed beyond
noise (SOS airtime −0.3 %). As above, part of any difference comes from the reshuffled RNG
stream.

### Open questions from §13 (`sim/open_questions.py`)

**These are model results only. Nothing here has run on real radios.** The model is flat
(log-distance path loss, 5 dB fading, no terrain) with random-waypoint movement. Treat comparisons as
relative and absolute numbers as unvalidated. Seeds and exact commands are below; full tables are in
`sim/results/open-questions/report.md`, per-seed rows in the CSVs beside it. "±" is an approximate
95 % interval on the mean across seeds. Reproduce with
`python3 open_questions.py --study geo spray sos sos2 load` then `--report`.

#### Position coarseness vs. GEO (10 seeds; busy 5)

Positions are snapped to the centre of a square grid cell before going on air. Two scopes:

- **all**: beacon position, gossip, `src_pos` and `fwd_pos` are all coarse.
- **far**: only what travels beyond one hop (gossip and `src_pos`) is coarse. Neighbors still get
  exact beacon and `fwd_pos`, so anyone in radio range still learns the exact position.

| Grid cell | trail ≤ 60 s (all) | backcountry delivered / ≤ 60 s (all) | busy ≤ 60 s (all) | air/msg vs exact (all; trail / backcountry / busy) |
|---|---|---|---|---|
| exact | 99.9 % | 98.9 % / 56.9 % | 99.8 % | 5.6 / 26.1 / 4.1 s |
| 1 km | 99.9 % | 98.8 % / 56.8 % | 99.6 % | 5.6 / 26.8 / 4.5 s |
| 2 km | 99.9 % | 98.6 % / 55.9 % | **92.4 ±13.9 %** | 5.9 / 27.7 / 6.2 s |
| 3 km | 99.8 % | 98.6 % / 53.8 % | **83.7 ±12.4 %** | 6.5 / 28.3 / 8.5 s |
| 5 km | 98.7 % | 97.4 % / 51.2 % | 94.1 % (see below) | 7.9 / 31.3 / 3.7 s |
| 8 km | **77.5 %** | 95.4 % / **44.2 %** | 94.4 % (see below) | 8.1 / 39.6 / 3.7 s |

- With **all** coarse, GEO holds up to a **1 km** cell in all three scenarios. Busy starts to break at
  2 km, where 5 seeds disagree a lot. Sparse scenarios tolerate 3 km. Beyond that air/msg climbs and
  delivery leans on DTN.
- Busy at 5–8 km looks better than at 3 km, but only because the cell is as big as the whole 5 km map:
  everyone shares a position and frames fall back on destination-first and DTN. Don't read it as a pass.
- DTN hides the damage. Without DTN (`nodtn`), trail at 8 km delivers 74.1 % against 99.8 % exact, and
  backcountry 41.2 % against 51.2 %.
- With **far** only, there was no measurable loss up to 8 km: backcountry 98.5 % / 55.5 %, trail 98.6 %
  within 60 s, busy 98.9 %, mostly within the seed noise of exact.

**Recommended:** a privacy setting of up to **1 km (all)** or up to about **5 km (far)**. Don't coarsen
SOS `src_pos` (rescue needs it). **Not simulated:** real attacks on privacy, and cell-crossing beacons.

#### Spray copy count L vs. network size (10 seeds; 160 nodes 5)

Network sizes 20–160, either at backcountry density (`density*`: area grows) or in a fixed 25 km square
(`area*`: density grows). Run with normal gossip and with gossip off (a worst case that forces far more
traffic into spray).

| Scenario, gossip on | L = 1 | L = 2 | L = 4 | **L = 8** | L = 16 | L = 32 |
|---|---|---|---|---|---|---|
| density40 delivered | 98.1 % | 98.4 % | 98.7 % | **98.9 %** | 98.0 % | 99.1 % |
| density40 spray median | 1628 s | 893 s | 708 s | **415 s** | 475 s | 480 s |
| density40 air/msg | 19.9 s | 22.8 s | 24.5 s | **26.1 s** | 29.5 s | 31.0 s |
| density80 delivered | 88.5 % | 95.0 % | 95.2 % | **96.1 %** | 95.9 % | 95.9 % |
| density80 air/msg | 28.1 s | 38.2 s | 44.2 s | **54.9 s** | 66.1 s | 81.4 s |
| density160 delivered | 61.7 % | 81.7 % | 86.5 % | **88.7 %** | 87.1 % | 82.1 % |
| density160 air/msg | 35.8 s | 54.6 s | 73.9 s | **107.1 s** | 148.2 s | 201.3 s |

- **L = 1 is bad** wherever spray matters (with gossip off, density40 delivers 83.0 % and density80 57.5 %).
- **L > 8 never helps** delivery and costs airtime fast. At 160 nodes with gossip off, L = 32 collapses
  (density160 75.2 %, area160 74.5 %, against 85.7 % and 99.5 % at L = 8).
- **L = 4 vs L = 8:** delivery is within the seed noise everywhere. At 80 nodes L = 4 uses about 20 %
  less airtime per message (31 % at 160). At 40 nodes it saves 6 % but the median spray latency is 708 s
  against 415 s. So L = 8 earns its cost in small networks and doesn't in large ones.
- Spray is a minority path with gossip on in small networks (9 % of messages at 20 nodes, 19 % at 40) and
  the majority at 160 (64 %). At density160 delivery is limited by channel saturation, not L.

**Recommended:** keep the default **L = 8**. Use **L = 4 at about 80 or more nodes**. A node can't count the
network; if automation is wanted, the location-table size is a possible proxy, untested here.

**Over-issuing copies.** At origination, both the sim and `firmware/core/src/router.cpp` hand `copies / 2`
to every neighbor in a loop, decrementing only when each `LINK_ACK` returns. With several neighbors
more than L copies leave. Reserving copies at send time (`strict_spray`, gossip-off runs) saved about 10 %
air/msg at density40 and 13 % at density80 with L = 8. Delivery didn't change (98.6 %, 95.8 %); spray latency
was about 6–30 % higher, within noise at density80 but not clearly so at density40. **Recommended firmware
fix**, not applied here.

#### SOS airtime and the flood7 gap (backcountry, 6 events per seed)

Shortlist over 100 seeds (600 events). `≤ 5 min nodes` = mean share of other nodes that heard the SOS
within 5 minutes. `Fix age` = time-averaged age of the newest position held by any fixed node.

| Variant | ≤ 60 s | p90 | p99 | Worst | SOS air / run | ≤ 5 min nodes | Fix age |
|---|---|---|---|---|---|---|---|
| flood3 | 87.3 % | 300 s | 901 s | 3001 s | 438 ±15 s | 38 % | 213 s |
| flood7 | 88.0 % | 300 s | 900 s | 2101 s | 758 ±24 s | 52 % | 199 s |
| **GhostWave (today)** | 95.3 % | 6 s | 423 s | 1904 s | 1412 ±42 s | 79 % | 251 s |
| **Bloom key per 15 min** | 96.3 % | 4 s | 419 s | 1966 s | **1122 ±32 s** | 77 % | 274 s |
| Bloom key per 30 min | 94.5 % | 7 s | 601 s | 2024 s | 910 ±28 s | 75 % | 302 s |
| 15 min + relay gap 30 min | 94.7 % | 11 s | 900 s | 2683 s | 1041 ±31 s | 77 % | 312 s |
| 15 min + no periodic re-offer | 95.8 % | 17 s | 600 s | 2612 s | 898 ±23 s | 77 % | 288 s |

- **Coarser Bloom keys help.** Per 15 min (key `(src, seq / 3)`) cuts SOS airtime by 21 %, with no
  measurable reach loss. The cost is 23 s older fixes at fixed nodes. It does **not** reach parity: the
  lane is still 2.6× flood3 and 1.5× flood7, but it reaches about twice flood3's nodes within 5 min.
- Per 30 min saves 36 % but the p99 worsens from 423 s to 601 s and fixes are 51 s older. The
  combinations saved more but worsened the p90 or p99. Not recommended.
- **Things that did not help** (30 seeds): relay gap 5 min costs +18 % airtime and gains nothing; a
  relay gap of 30 min alone saves 7 %; `SOS_DUP_CANCEL = 1` saves 4 %, cuts reach ≤ 60 s to 90.6 %;
  leaving DTN entries out of the Bloom filter changes nothing, so Bloom saturation isn't the cost.
- Worst-case times are decided by a few events crossing partitions and move a lot with the seed.
  With 30 seeds flood7's ≤ 60 s was 91.7 %, with 100 it is 88.0 %. Its p90 flips between 4 s and 300 s
  because about 10 % of events wait for the next 5-minute repeat. Don't over-read a small gap.

**Is GhostWave's channel load the cause of the flood7 gap? No.** Background messages at ×0, ×0.5, ×1 and
×2 (30 seeds; ×0 leaves only beacons or position broadcasts):

| Reach ≤ 60 s | ×0 | ×0.5 | ×1 | ×2 |
|---|---|---|---|---|
| GhostWave | 95.6 % | 97.8 % | 96.1 % | 94.4 % |
| flood7 | 91.7 % | 85.6 % | 91.7 % | 86.7 % |
| flood3 | 90.0 % | 88.9 % | 87.2 % | 88.9 % |

GhostWave's reach doesn't improve when its load is removed. Only ×2 shows a slight drop, inside the noise
of 30 seeds. Also, the gap in the older table above no longer holds: since the early re-send (§8),
GhostWave leads flood7 at ≤ 60 s (95.3 % vs 88.0 % over 100 seeds), with the p90 at 6 s vs flood7's
300 s. The price is airtime, and flood7's fix age is 52 s fresher, because it re-floods every update.

**Recommended firmware change (not made here):** key SOS entries in the beacon Bloom filter by
`(src, seq / 3)` rather than `msg_id`. Keep everything else in §8 as is. One side effect to check on
hardware: a neighbor holding an earlier seq in the same 15-min bucket also counts as an echo of our
current seq for the early re-send.
