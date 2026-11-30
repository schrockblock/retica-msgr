import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCA
@testable import ReTiCATransport
@testable import ReTiCANode
@testable import ReTiCAMsgrCore

// Both sides of every message-size threshold the APP reaches (stale-route plan Task 9, app tier).
// ReTiCA's MessageSizeBoundaryTests / MessageSizeBoundaryOfflineTests are the library tier; this
// file runs the edges a person can reach from ReTiCAMsgr's composer on two (or more) real app stores
// in AppWorld: a text for the small edges, a picked file (`ComposedMessage`) for the large ones.
//
// Every size is `LXMessage.packed.count` as the app builds it at Send, without any stamp ("+ stamp":
// the recipient demands a delivery stamp, which adds `.bin(32)` = 34 B, LXMessage.swift:110-115).
// Every cell first checks that the sent row's `wireSize` is that size (the builder reached the edge
// through the composer). Each cell asserts, through the apps' outputs: what the person sees on both
// sides (the sender's row status, the recipient's chat showing it exactly once, its file intact);
// the method, read from every packet the sender wrote on every medium (`AppWorld.
// packetsWrittenOnEveryMedium`: a DATA packet to the recipient, a link packet, a Resource's
// advertisements, parts and hashmap updates, a copy to the node); and its cost, exactly (packets,
// link requests, parts, segments, HMUs, uploads), and that nothing more is sent or reported for
// 90 s (online) or 300 s (off) after. Expectations are literals (derived once in
// `theEdgesAreWhereTheCodePutsThem`, which re-derives each from the production constant), so a
// changed constant moves the scenario and not its oracle.
//
// THRESHOLDS (each re-derived from code at ReTiCA fe4386c and ReTiCAMsgr 13a5bf6; the report has the
// arithmetic):
//  - opportunistic 399/400: one packet while the opportunistic payload (packed − 16, the destination
//    hash is the packet's) ≤ Packet.encryptedMDU 383 (LXMessage+Opportunistic.swift:24-25,
//    Packet.swift:19). Reference LXMessage.py:404-408.
//  - link packet 431/432: one link packet while packed ≤ Link.mdu 431 (LXMessage+Direct.swift:12,
//    Link.swift:14), else a Resource. Reference LXMessage.py:417-431.
//  - the propagated-copy cut, ReTiCA's rule (IS-13): the node copy is one link packet while its
//    container ≤ Link.mdu 431 (LXMFRouter.swift:1702, :1896), packed 303/304 (containers 430/446);
//    reference cuts at LINK_PACKET_MAX_CONTENT 319 (LXMessage.py:434, 445-446), packed 191/192
//    (containers 318/334): both are link packets in ReTiCA, a faster departure (IS-13, ruling S8, not
//    wrapped). Containers grow in 16-byte AES blocks, so no packed size reaches 431 or 319 exactly.
//  - the hashmap 74-part edge: an advertisement carries Resource.hashmapMaxLen 74 map hashes
//    (Resource.swift:10, ResourceTransfer.swift:139), parts of LinkSession.resourceSDU 464 B
//    (LinkSession.swift:53): an incompressible stream of 64 + 16·⌊(4 + D)/16⌋ ≤ 74 × 464 = 34,336 B,
//    D ≤ 34,283 (online); off, container 34,270/34,286, packed 34,143/34,144.
//  - the compressed 74-part edge: the same 74 parts of a stream bz2 HAS shrunk. The edge is in parts,
//    not bytes, so the cells sit mid-part on each side rather than a byte apart: an 80,000 B file of
//    r xorshift bytes then 'x' (`ComposedMessage.mixed`), r = 33,380 → 74 parts and r = 33,843 →
//    75 parts (+ 1 HMU). Each r is about 230 random bytes from the r where the part count changes
//    (33,152 / 33,609 / 34,077, found by bisection with the real builders and Bzip2), and a
//    randomized 64 B signature moves the bz2 output by at most ~41 B (review probe, 300 signatures),
//    so the count is the same on every run; `theEdgesAreWhereTheCodePutsThem` checks the margin.
//  - the PN per-transfer limit 256 KB (LXMFPropagation.swift:121, LXMFServiceNode.swift:126): IS-11
//    is FIXED at fe4386c (the sender's `.tooLargeForNode` check is gone, LXMFNode.swift:644; the node
//    checks a client's upload against its per-SYNC limit only, LXMFServiceNode.swift:151). Both sides
//    of `limit × 1000` against the container (where a reinstated check would sit): containers
//    256,000/256,016, packed 255,871/255,872, both stored and collected.
//  - the client pull cap: the library default is 1000 KB (LXMFNode.swift:767), and the `/get` sends
//    the client's `deliveryTransferLimitKB` (LXMFNode.swift:1842), which ReTiCAMsgr raises to
//    `AppDeliveryLimit.kilobytes` 65,536 (AppFeature.swift:720-721, PendingAttachment.swift:72-75,
//    ruling S15). The node serves an entry while 24 + Σ(stored + 16) ≤ the cap
//    (PropagationNode.swift:96-105; reference LXMRouter.py:1757-1768), the stored entry being the
//    container less its 16 B framing: packed 999,839/999,840 (containers 999,968/999,984). With
//    bob's phone at the library's 1000 KB (`AppWorld.phone(deliveryLimitKB:)`, as a client that
//    keeps reference's limit) the first is collected and the second kept by the node; with the app's
//    own limit both are collected. The cap is CUMULATIVE over the messages one `/get` collects
//    (PropagationNode.swift:96-107; LXMRouter.py:1750-1768), so the app's 65,536 KB is reached by
//    several waiting messages (seven of about 10 MB), not by one; that edge is n/a below, with its
//    reason (final review F-7).
//  - the split `/get` response (final review F-1, IS-31): with the app's cap every waiting message
//    is served in ONE response, `[request_id, [entries]]`, and a response over MAX_EFFICIENT_SIZE
//    1,048,575 B goes in segments (reference RNS Resource.py:117, :278-312, :787-797; the world's
//    node splits it the same way since ReTiCA 8a52ce6, `LinkSession.startReplySend`). `d` = 20 +
//    Σ (112 + 16·⌊(packed − 16)/16⌋ + its bin header) (`SplitMailboxCell.dataSize`): both sides,
//    1,048,575 / 1,048,576, then a 2 × 800 KB bundle and a short text behind a 1.5 MB file. Before
//    ReTiCA 8a52ce6 the receiver dropped every segment of a split response (IS-31).
//  - the reference delivery limit 1,000,000 B: a recipient refuses an advertisement whose data size
//    (uncompressed, ResourceAdvertisement.swift:7) exceeds its limit × 1000 (LinkSession.swift:830-831,
//    LXMFNode.swift:332-336, LXMFNode.bytes :770-773). A ReTiCAMsgr phone accepts above it (S15); a
//    reference app (the world's `Correspondent`, a library LXMFNode at its default 1000 KB, as
//    Sideband or MeshChat) refuses 1,000,001 (999,967 + stamp) and the sender is told Rejected.
//  - the app's own limit, 65,536,000 B: both sides, between two ReTiCAMsgr phones.
//  - the multi-segment edge: one segment while data ≤ LinkSession.maxEfficientSize 1,048,575
//    (LinkSession.swift:55, :1061); online 1,048,575/1,048,576; off, containers 1,048,560/1,048,576.
//  - the node's per-sync limit 10,240 KB (LXMFPropagation.swift:134, LXMFServiceNode.swift:138-144,
//    :151): the node refuses an upload whose advertised data size exceeds it (LinkSession.swift:
//    830-831). Both sides at a configured 70 KB (`AppWorld.propagationNode(limitsKB:)`, the node's
//    public limits, as a reference lxmd's are configurable): containers 70,000/70,016, packed
//    69,871/69,872. At the default 10,240 KB the refused side runs (container 10,240,016, packed
//    10,239,872); its accepted side is the same comparison (n/a below).
//  - the composer's size notes (informational, never blocking, `AttachmentSizeNote`,
//    PendingAttachment.swift): over 256,000 (a node stores it but passes it to no peer node, reference
//    LXMPeer.py:375; final review F-6), 1,000,000, 10,240,000 and 65,536,000 RAW file bytes. The
//    message packs 125 B more than its file plus the caption (header, signature, fields; the
//    `AttachmentSizeNote` comment says the note under-reports): a 1,000,000 B file, note overPeer
//    (not overDelivery), packs to 1,000,125 B, which a reference app refuses;
//    a 65,536,000 B file, note overNode, packs over the app's limit, which a ReTiCAMsgr phone refuses.
//    Never stricter than reference (the note is informational); recorded, and checked in
//    `theEdgesAreWhereTheCodePutsThem`.
//  - stamped variants: a ReTiCAMsgr recipient never demands a delivery stamp (the app announces
//    `stampCost: nil`, AppFeature.swift:1984, :3563), so phone-to-phone rows are unstamped. The app
//    stamps (a) every propagated copy (the world's node asks cost 1, AppWorld.swift:1073; its 32 B is
//    in every container above), and (b) a message to a recipient whose announce asks a cost
//    (LXMFNode.swift:1641): the reference-app rows "+ stamp" (cost 1), each edge 34 B lower.
//
// MATRIX. Every row below is a parameter-list entry; `theMatrixInTheHeaderIsTheParameterLists`
// fails when a list and this table disagree. Columns: threshold | size | payload | topology |
// expected. Payload: text (a typed text, 'x' filler), compressible (a file of 'x'), incompressible
// (a file of xorshift bytes), mixed (an 80,000 B file of r xorshift bytes then 'x'; size column:
// the packed size and r).
//
// Online, phone to phone (AppSizeOnline{Hub,LAN,Listener}):
// | opportunistic | 399 | text | hub | packet |
// | opportunistic | 400 | text | hub | link packet |
// | link packet | 431 | text | hub | link packet |
// | link packet | 431 | incompressible | hub | link packet |
// | link packet | 432 | text | hub | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | hub | Resource 2 parts |
// | hashmap | 34283 | incompressible | hub | Resource 74 parts |
// | hashmap | 34284 | incompressible | hub | Resource 75 parts, 1 HMU |
// | reference delivery limit | 1000000 | compressible | hub | Resource 1 part, bz2 |
// | reference delivery limit | 1000001 | compressible | hub | Resource 1 part, bz2 |
// | segment | 1048575 | compressible | hub | Resource 1 part, bz2 |
// | segment | 1048576 | compressible | hub | Resource 2 parts, 2 segments, bz2 |
// | app delivery limit | 65536000 | compressible | hub | Resource 63 parts, 63 segments, bz2 |
// | app delivery limit | 65536001 | compressible | hub | refused; first adv of 63 segments, bz2 |
// | hashmap (bz2) | 80136 (r 33380) | mixed | hub | Resource 74 parts, bz2 |
// | hashmap (bz2) | 80136 (r 33843) | mixed | hub | Resource 75 parts, 1 HMU, bz2 |
// | opportunistic | 399 | text | lan | packet |
// | opportunistic | 400 | text | lan | link packet |
// | link packet | 431 | text | lan | link packet |
// | link packet | 431 | incompressible | lan | link packet |
// | link packet | 432 | text | lan | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | lan | Resource 2 parts |
// | hashmap | 34283 | incompressible | lan | Resource 74 parts |
// | hashmap | 34284 | incompressible | lan | Resource 75 parts, 1 HMU |
// | reference delivery limit | 1000000 | compressible | lan | Resource 1 part, bz2 |
// | reference delivery limit | 1000001 | compressible | lan | Resource 1 part, bz2 |
// | segment | 1048575 | compressible | lan | Resource 1 part, bz2 |
// | segment | 1048576 | compressible | lan | Resource 2 parts, 2 segments, bz2 |
// | app delivery limit | 65536000 | compressible | lan | Resource 63 parts, 63 segments, bz2 |
// | app delivery limit | 65536001 | compressible | lan | refused; first adv of 63 segments, bz2 |
// | hashmap (bz2) | 80136 (r 33380) | mixed | lan | Resource 74 parts, bz2 |
// | hashmap (bz2) | 80136 (r 33843) | mixed | lan | Resource 75 parts, 1 HMU, bz2 |
// | opportunistic | 399 | text | listener | packet |
// | opportunistic | 400 | text | listener | link packet |
// | link packet | 431 | text | listener | link packet |
// | link packet | 431 | incompressible | listener | link packet |
// | link packet | 432 | text | listener | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | listener | Resource 2 parts |
// | hashmap | 34283 | incompressible | listener | Resource 74 parts |
// | hashmap | 34284 | incompressible | listener | Resource 75 parts, 1 HMU |
// | reference delivery limit | 1000000 | compressible | listener | Resource 1 part, bz2 |
// | reference delivery limit | 1000001 | compressible | listener | Resource 1 part, bz2 |
// | segment | 1048575 | compressible | listener | Resource 1 part, bz2 |
// | segment | 1048576 | compressible | listener | Resource 2 parts, 2 segments, bz2 |
// | app delivery limit | 65536000 | compressible | listener | Resource 63 parts, 63 segments, bz2 |
// | app delivery limit | 65536001 | compressible | listener | refused; first adv of 63 segments, bz2 |
// | hashmap (bz2) | 80136 (r 33380) | mixed | listener | Resource 74 parts, bz2 |
// | hashmap (bz2) | 80136 (r 33843) | mixed | listener | Resource 75 parts, 1 HMU, bz2 |
//
// Online, to a reference app on the hub (AppSizeToReferenceApp; a library LXMFNode at its defaults):
// | reference delivery limit | 1000000 | compressible | hub, reference app | Resource 1 part, bz2 |
// | reference delivery limit | 1000001 | compressible | hub, reference app | refused; first adv of 1 segment, bz2 |
// | opportunistic | 365 + stamp | text | hub, reference app | packet |
// | opportunistic | 366 + stamp | text | hub, reference app | link packet |
// | link packet | 397 + stamp | text | hub, reference app | link packet |
// | link packet | 398 + stamp | text | hub, reference app | Resource 1 part, bz2 |
// | reference delivery limit | 999966 + stamp | compressible | hub, reference app | Resource 1 part, bz2 |
// | reference delivery limit | 999967 + stamp | compressible | hub, reference app | refused; first adv of 1 segment, bz2 |
//
// Asleep, registered for pushes (AppSizeAsleep; the hub's dormant-interface push, AppWorld.recordPush):
// | push | 399 | text | hub, asleep | pushed (1 DATA), proved by the extension, shown from the push |
// | push | 400 | text | hub, asleep | no DATA pushed (1-5 link requests, each pushed); 542 → Resource 2 parts; collected |
//
// Off: the app quit, the node on the hub keeps it, the app relaunched collects it (AppSizeOff):
// | opportunistic | 399 | text | hub, off | 526 → Resource 2 parts; collected |
// | opportunistic | 400 | text | hub, off | 542 → Resource 2 parts; collected |
// | propagated cut (reference 319) | 191 | text | hub, off | 318 → link packet; collected |
// | propagated cut (reference 319) | 192 | text | hub, off | 334 → link packet; collected |
// | propagated cut | 303 | text | hub, off | 430 → link packet; collected |
// | propagated cut | 304 | text | hub, off | 446 → Resource 2 parts; collected |
// | hashmap | 34143 | compressible | hub, off | 34270 → Resource 74 parts; collected |
// | hashmap | 34144 | compressible | hub, off | 34286 → Resource 75 parts, 1 HMU; collected |
// | PN transfer limit | 255871 | compressible | hub, off | 256000 → Resource 552 parts, 7 HMU; collected |
// | PN transfer limit | 255872 | compressible | hub, off | 256016 → Resource 552 parts, 7 HMU; collected |
// | pull cap (library 1000 KB) | 999839 | compressible | hub, off | 999968 → Resource 2156 parts, 29 HMU; collected |
// | pull cap (library 1000 KB) | 999840 | compressible | hub, off | 999984 → Resource 2156 parts, 29 HMU; collected |
// | pull cap (library 1000 KB) | 999839 | compressible | hub, off, bob's limit 1000 KB | 999968 → Resource 2156 parts, 29 HMU; collected |
// | pull cap (library 1000 KB) | 999840 | compressible | hub, off, bob's limit 1000 KB | 999984 → Resource 2156 parts, 29 HMU; kept by the node |
// | segment | 1048431 | compressible | hub, off | 1048560 → Resource 2260 parts, 30 HMU; collected |
// | segment | 1048432 | compressible | hub, off | 1048576 → Resource 2261 parts, 2 segments, 30 HMU; collected |
// | PN sync limit | 69871 | compressible | hub, off, node's limits 64 / 70 KB | 70000 → Resource 151 parts, 2 HMU; collected |
// | PN sync limit | 69872 | compressible | hub, off, node's limits 64 / 70 KB | 70016 → refused at the advertisement; retried, Not sent |
// | PN sync limit | 10239872 | compressible | hub, off | 10240016 → refused at the advertisement; retried, Not sent |
//
// Off, a mailbox over 1 MB collected in one /get response (AppSizeSplitMailbox; final review F-1):
// | split mailbox | 1047776 + 130 + 130 + 130 | compressible + text + text + text | hub, off | /get response d 1048575, 1 segment; each shown once |
// | split mailbox | 1047728 + 130 + 130 + 176 | compressible + text + text + text | hub, off | /get response d 1048576, 2 segments; each shown once |
// | split mailbox | 800000 + 800000 | compressible + compressible | hub, off | /get response d 1600222, 2 segments; each shown once |
// | split mailbox | 1500000 + 130 | compressible + text | hub, off | /get response d 1500347, 2 segments; each shown once |
//
// The composer's notes (AppMessageSizeBoundaryTests.theComposersNotesChangeAtEachLimit):
// | composer note | 256000 B file | compressible | composer | none |
// | composer note | 256001 B file | compressible | composer | overPeer |
// | composer note | 1000000 B file | compressible | composer | overPeer |
// | composer note | 1000001 B file | compressible | composer | overDelivery |
// | composer note | 10240000 B file | compressible | composer | overDelivery |
// | composer note | 10240001 B file | compressible | composer | overNode |
// | composer note | 65536000 B file | compressible | composer | overNode |
// | composer note | 65536001 B file | compressible | composer | overApp |
//
// n/a cells, each with its reason:
//  - PN sync limit at the DEFAULT 10,240 KB, accepted side (packed 10,239,871, container
//    10,240,000): the same comparison as the 70 KB pair (LinkSession.swift:830-831, the limit from
//    the node's public state, LXMFServiceNode.swift:144-151), and the app's path to it does not depend
//    on the limit (no sender check since IS-11). Measured once (task-9-app-report.md): 1,386 s
//    alone, collected, and AppWorld's 600 s settle watchdog fires twice (the whole 22,071-part
//    Resource runs inside one zero-latency settle), so it cannot be a committed cell with the guard
//    unchanged. The default's refused side runs; `theEdgesAreWhereTheCodePutsThem` pins the default.
//  - Compression on the opportunistic and link-packet edges: no packet is compressed (bz2 only on a
//    Resource, ResourceTransfer.swift:119-121), and the choice is made on the packed size. The
//    431/432 rows run both kinds anyway, since a 432 Resource's parts differ by it.
//  - Incompressible payloads on the delivery-limit, app-limit and segment edges: all three compare
//    the UNcompressed size (`dataSize`, ResourceTransfer.swift:135; segments split before
//    compression, LinkSession.swift:1061-1075), so an incompressible file sits on the same edge and
//    costs up to ~141,000 parts a cell (64 MB).
//  - Compressible payloads on every off edge: the node copy is ciphertext (the container), which
//    bz2 cannot shrink, whatever the file holds.
//  - Off and asleep on the LAN and the listener: the world's only propagation node is a hub client
//    (AppWorld.propagationNode, AppWorld.swift:1065), as the app's default node is; and every off
//    edge is on the container or the link MDU, which no medium changes (no link MTU negotiation,
//    Link.swift:16-21).
//  - 431/432 off and asleep: both sides need a link, so the delivery copy is link requests either way
//    and the node copy a Resource either way (containers 558/574): the 400 rows.
//  - Off hashmap / limits / segments for an asleep recipient: a Resource needs a link, and the push
//    carries only DATA the extension can prove (PushServiceHandler; a pushed LINKREQUEST is not
//    answered, AppWorld does not model rns-push's silent link-request push): it ends on the node,
//    the off rows. The propagated cut asleep: 303/304 go opportunistically, so the push carries the
//    delivery copy (the 399 row) and the cut applies only to the node copy (the off rows).
//  - The app's 64 MB limit and the reference delivery limit, off: the node refuses any upload over its
//    per-sync limit, 10,240,000 B, first; the delivery limit is a direct-delivery rule.
//  - The pull cap at the app's own 65,536 KB. It IS reachable (final review F-7): the cap counts
//    every message one `/get` collects (PropagationNode.swift:96-107), so seven waiting messages of
//    about 10 MB (each under the node's 10,240 KB per-sync limit) pass 65,536,000 B. Not a cell
//    because each accepted ~10 MB upload takes about 1,386 s and fires the 600 s settle watchdog
//    (the per-sync n/a above), seven of them more than an hour; the comparison is the one the
//    1000 KB pair runs at its edge (`served`, `theEdgesAreWhereTheCodePutsThem`), with the cap read
//    from the client's stated limit. The split mailboxes run a cumulative bundle under it.
//  - Split mailboxes on the LAN and the listener, or asleep: the node is a hub client (above). A
//    mailbox within the app's cap but over 3 × 1,048,575 B: the same splitter at more segments
//    (`LinkSession.segmentedSend`; library `LinkSessionSplitRequestResponseTests`); the edge is the
//    first split, which the cells run.
//  - Push batching (5 vs 6 full packets, rns-push MAX_B64 3500): AppWorld hands every waiting push
//    over at once and does not model the dispatcher's batching (AppWorld.swift header); the library
//    tier models it (MessageSizeBoundaryPushTests).
//  - Stamped phone-to-phone rows, online or off: no ReTiCAMsgr recipient demands a stamp (above).
//    A delivery stamp is part of `packed` (LXMessage.swift:114; reference LXMessage.py:380, 388), so
//    a stamping recipient's off containers would move by 34 B too; the only stamping recipient here,
//    the reference app, is not modelled off (it has no relaunch or sync in AppWorld). The PN stamp
//    is in every off container.
//  - The reference-app rows on the LAN and the listener: the world's `Correspondent` is a hub
//    client only (AppWorld.correspondent), and its edges (its delivery limit, the stamp's 34 B) are
//    the recipient's rule and the packed size, which no medium changes; the phone rows show every
//    edge of the method on all three media.
//  - The compressible 34,283/34,284 'x' pair: not an edge (1 part on both sides); the compressed
//    74/75-part edge is the "hashmap (bz2)" rows, on all three media.
//  - Radio fragment rows (Meshtastic, MeshCore, BLE, RNode): AppWorld has no radio medium (the
//    app's radios are off by default); the library tier runs them (MessageSizeBoundaryRadioTests).
//
// WHAT THE HARNESS DOES NOT MODEL HERE (beyond AppWorld's header): rns-push's batching and its silent
// link-request pushes; a suspended iOS app (a backgrounded one keeps its timers); memory: a 64 MB
// message is held about 3-4 times over at each app's peak (PendingAttachment.swift:57-71), unmeasured on an
// iPhone, and this Mac run says nothing about an iPhone's memory limit.

// MARK: - The method and cost on the wire

/// How a message went, as the wire shows it.
enum AppWireMethod: Equatable, Sendable, CustomStringConvertible {
    /// One DATA packet to the recipient's delivery destination (no link).
    case opportunistic
    /// One link packet on a link to the recipient.
    case linkPacket
    /// A Resource on a link: `parts` parts in all, `segments` advertisements, `hashmapUpdates`
    /// hashmap updates sent, the first segment `compressed` or not.
    case resource(parts: Int, segments: Int, hashmapUpdates: Int, compressed: Bool)

    var description: String {
        switch self {
        case .opportunistic: "packet"
        case .linkPacket: "link packet"
        case let .resource(parts, segments, hmus, compressed):
            "Resource \(parts) part\(parts == 1 ? "" : "s")"
                + (segments > 1 ? ", \(segments) segments" : "")
                + (hmus > 0 ? ", \(hmus) HMU" : "")
                + (compressed ? ", bz2" : "")
        }
    }
}

/// One advertisement as the sender wrote it, read with the link's session key.
struct AppAdvertisement: Equatable, Sendable {
    let dataSize: UInt64
    let totalSegments: UInt64
    let compressed: Bool
}

/// What a sender wrote toward one destination, counted from its own writes on every medium.
struct AppSentWire: Equatable, CustomStringConvertible {
    /// DATA packets (no context) to the destination itself: opportunistic copies.
    var packets = 0
    var linkRequests = 0
    /// DATA packets with no context on a link to the destination: a message in one link packet.
    var linkPackets = 0
    /// Resource advertisements on links to the destination, decrypted where the key was seen.
    var advertisements = 0
    var decoded: [AppAdvertisement] = []
    var parts = 0
    var hashmapUpdates = 0

    var description: String {
        "packets \(packets), link requests \(linkRequests), link packets \(linkPackets), "
            + "advertisements \(advertisements) (decoded \(decoded.count)), parts \(parts), HMU \(hashmapUpdates)"
    }

    /// The method this wire shows, nil when it shows none or more than one.
    var method: AppWireMethod? {
        switch (packets > 0, linkPackets > 0, advertisements > 0) {
        case (true, false, false): return .opportunistic
        case (false, true, false): return .linkPacket
        case (false, false, true):
            return .resource(parts: parts, segments: advertisements, hashmapUpdates: hashmapUpdates,
                             compressed: decoded.first?.compressed ?? false)
        default: return nil
        }
    }
}

/// Session keys of every link the watched stores held, by link id, gathered as a cell runs (a link
/// that closes leaves its table), so the sender's advertisements can be read.
@MainActor
final class SizeLinkKeys {
    private(set) var keys: [Data: Data] = [:]

    func harvest(_ links: IdentifiedArrayOf<LinkSession.State>) {
        for link in links where !link.sessionKey.isEmpty { keys[link.linkID] = link.sessionKey }
    }

    func harvest(phones: [Phone], node: NodeHost? = nil, correspondent: Correspondent? = nil) {
        for phone in phones {
            if let state = phone.running?.state { harvest(state.node.client.endpoint.links) }
        }
        if let node { harvest(node.store.state.client.endpoint.links) }
        if let correspondent { harvest(correspondent.store.state.endpoint.links) }
    }
}

extension AppWorld {
    /// What the store on `port` wrote toward `destination` at or after `since`, on every medium:
    /// copies to it, link requests to it, and on the links those requests opened (`Link.linkID`)
    /// link packets, advertisements (read with `keys`), parts and hashmap updates.
    func sentWire(by port: WorldPort, to destination: Data, since: Duration, keys: SizeLinkKeys) -> AppSentWire {
        let written = packetsWrittenOnEveryMedium(by: port).filter { $0.at >= since }.map(\.packet)
        let links = Set(written.filter { $0.packetType == .linkRequest && $0.destinationHash == destination }
            .map { Link.linkID(requestPacket: $0) })
        var wire = AppSentWire()
        for packet in written {
            if packet.destinationHash == destination {
                if packet.packetType == .data, packet.context == .none { wire.packets += 1 }
                if packet.packetType == .linkRequest { wire.linkRequests += 1 }
                continue
            }
            guard packet.destinationType == .link, packet.packetType == .data,
                  links.contains(packet.destinationHash) else { continue }
            switch packet.context {
            case .none: wire.linkPackets += 1
            case .resource: wire.parts += 1
            case .resourceHashmapUpdate: wire.hashmapUpdates += 1
            case .resourceAdvertisement:
                wire.advertisements += 1
                if let key = keys.keys[packet.destinationHash],
                   let plain = Link.decrypt(packet.payload, sessionKey: key),
                   let adv = ResourceAdvertisement.unpack(plain) {
                    wire.decoded.append(AppAdvertisement(dataSize: adv.dataSize, totalSegments: adv.totalSegments,
                                                         compressed: adv.isCompressed))
                }
            default: break
            }
        }
        return wire
    }

    /// What the store on `port` wrote at or after `since` on the links `opener` opened toward
    /// `destination` (the answering side of a link: the node's `/get` responses to a phone): each
    /// Resource advertisement read with `keys` (`undecoded` counts those it could not read), the
    /// parts and the hashmap updates.
    func repliedWire(by port: WorldPort, onLinksOpenedBy opener: WorldPort, to destination: Data, since: Duration,
                     keys: SizeLinkKeys) -> (advertisements: [ResourceAdvertisement], undecoded: Int, parts: Int, hashmapUpdates: Int) {
        let links = Set(packetsWrittenOnEveryMedium(by: opener).filter { $0.at >= since }.map(\.packet)
            .filter { $0.packetType == .linkRequest && $0.destinationHash == destination }
            .map { Link.linkID(requestPacket: $0) })
        var advertisements: [ResourceAdvertisement] = []
        var undecoded = 0, parts = 0, updates = 0
        for packet in packetsWrittenOnEveryMedium(by: port).filter({ $0.at >= since }).map(\.packet) {
            guard packet.destinationType == .link, packet.packetType == .data, links.contains(packet.destinationHash)
            else { continue }
            switch packet.context {
            case .resource: parts += 1
            case .resourceHashmapUpdate: updates += 1
            case .resourceAdvertisement:
                if let key = keys.keys[packet.destinationHash], let plain = Link.decrypt(packet.payload, sessionKey: key),
                   let adv = ResourceAdvertisement.unpack(plain) {
                    advertisements.append(adv)
                } else {
                    undecoded += 1
                }
            default: break
            }
        }
        return (advertisements, undecoded, parts, updates)
    }
}

// MARK: - The cells

/// One side of one edge, phone to phone, the recipient online on `medium`.
struct OnlineSizeCell: Sendable, CustomTestStringConvertible {
    let threshold: String
    let packed: Int
    let payload: ComposedMessage.Payload
    let medium: AppMedium
    /// The method; for a refused one, what its first advertisement declares (segments, bz2).
    let method: AppWireMethod
    /// The recipient refuses it at the first advertisement.
    let refused: Bool
    /// `.mixed` only: the file's random prefix (`ComposedMessage.mixed`, an 80,000 B file).
    let random: Int?

    /// The `.mixed` file's size and its caption's start.
    static let mixedFileSize = 80_000

    init(_ threshold: String, _ packed: Int, _ payload: ComposedMessage.Payload, _ medium: AppMedium,
         _ method: AppWireMethod, refused: Bool = false, random: Int? = nil) {
        self.threshold = threshold
        self.packed = packed
        self.payload = payload
        self.medium = medium
        self.method = method
        self.refused = refused
        self.random = random
    }

    var size: String { random.map { "\(packed) (r \($0))" } ?? "\(packed)" }

    var testDescription: String { "\(threshold): \(size) \(payload) \(medium)" }

    var row: String { "| \(threshold) | \(size) | \(payload) | \(medium) | \(SizeRows.expected(method, refused: refused)) |" }

    /// What the composer holds for this cell.
    @MainActor
    func message(from alice: Phone, to bob: Phone) -> ComposedMessage {
        if let random {
            return ComposedMessage.mixed(random: random, fileSize: Self.mixedFileSize, caption: "bz2 r\(random) ",
                                         source: alice.identity, destination: bob.address)
        }
        return ComposedMessage.make(packing: packed, payload, from: alice, to: bob, tag: "\(packed) \(payload) ")
    }

    static func on(_ m: AppMedium) -> [OnlineSizeCell] {
        [
            .init("opportunistic", 399, .text, m, .opportunistic),
            .init("opportunistic", 400, .text, m, .linkPacket),
            .init("link packet", 431, .text, m, .linkPacket),
            .init("link packet", 431, .incompressible, m, .linkPacket),
            .init("link packet", 432, .text, m, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
            .init("link packet", 432, .incompressible, m, .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false)),
            .init("hashmap", 34_283, .incompressible, m, .resource(parts: 74, segments: 1, hashmapUpdates: 0, compressed: false)),
            .init("hashmap", 34_284, .incompressible, m, .resource(parts: 75, segments: 1, hashmapUpdates: 1, compressed: false)),
            // A ReTiCAMsgr recipient accepts above reference's 1,000,000 B (ruling S15).
            .init("reference delivery limit", 1_000_000, .compressible, m, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
            .init("reference delivery limit", 1_000_001, .compressible, m, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
            .init("segment", 1_048_575, .compressible, m, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
            .init("segment", 1_048_576, .compressible, m, .resource(parts: 2, segments: 2, hashmapUpdates: 0, compressed: true)),
            // ⌈65,536,000 / 1,048,575⌉ = 63 segments, each one part once bz2 has had it.
            .init("app delivery limit", 65_536_000, .compressible, m, .resource(parts: 63, segments: 63, hashmapUpdates: 0, compressed: true)),
            .init("app delivery limit", 65_536_001, .compressible, m, .resource(parts: 0, segments: 63, hashmapUpdates: 0, compressed: true),
                  refused: true),
            // The 74-part edge for a stream bz2 has shrunk, each side mid-part (see the header).
            .init("hashmap (bz2)", 80_136, .mixed, m, .resource(parts: 74, segments: 1, hashmapUpdates: 0, compressed: true),
                  random: 33_380),
            .init("hashmap (bz2)", 80_136, .mixed, m, .resource(parts: 75, segments: 1, hashmapUpdates: 1, compressed: true),
                  random: 33_843),
        ]
    }

    static let all: [OnlineSizeCell] = AppMedium.allCases.flatMap(on)
}

/// One side of one edge, from the app to a reference app on the hub (a library LXMFNode at its
/// defaults: delivery limit 1000 KB; `stamped`: it asks a delivery stamp of cost 1).
struct ReferenceAppSizeCell: Sendable, CustomTestStringConvertible {
    let threshold: String
    let packed: Int
    let payload: ComposedMessage.Payload
    let stamped: Bool
    let method: AppWireMethod
    let refused: Bool

    init(_ threshold: String, _ packed: Int, _ payload: ComposedMessage.Payload, stamped: Bool = false,
         _ method: AppWireMethod, refused: Bool = false) {
        self.threshold = threshold
        self.packed = packed
        self.payload = payload
        self.stamped = stamped
        self.method = method
        self.refused = refused
    }

    /// What goes on the wire: the stamp adds `.bin(32)` = 34 B.
    var total: Int { packed + (stamped ? 34 : 0) }

    var testDescription: String { "\(threshold): \(packed)\(stamped ? "+34" : "") \(payload) to a reference app" }

    var row: String {
        "| \(threshold) | \(packed)\(stamped ? " + stamp" : "") | \(payload) | hub, reference app | "
            + "\(SizeRows.expected(method, refused: refused)) |"
    }

    static let all: [ReferenceAppSizeCell] = [
        .init("reference delivery limit", 1_000_000, .compressible, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
        .init("reference delivery limit", 1_000_001, .compressible, .resource(parts: 0, segments: 1, hashmapUpdates: 0, compressed: true),
              refused: true),
        .init("opportunistic", 365, .text, stamped: true, .opportunistic),
        .init("opportunistic", 366, .text, stamped: true, .linkPacket),
        .init("link packet", 397, .text, stamped: true, .linkPacket),
        .init("link packet", 398, .text, stamped: true, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
        .init("reference delivery limit", 999_966, .compressible, stamped: true,
              .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
        .init("reference delivery limit", 999_967, .compressible, stamped: true,
              .resource(parts: 0, segments: 1, hashmapUpdates: 0, compressed: true), refused: true),
    ]
}

/// The push edge: the recipient asleep (backgrounded, registered for pushes) on the hub.
struct AsleepSizeCell: Sendable, CustomTestStringConvertible {
    let packed: Int
    let pushed: Bool
    var testDescription: String { "push: \(packed) text asleep" }
    var row: String {
        "| push | \(packed) | text | hub, asleep | "
            + (pushed ? "pushed (1 DATA), proved by the extension, shown from the push |"
                      : "no DATA pushed (1-5 link requests, each pushed); 542 → Resource 2 parts; collected |")
    }
    static let all: [AsleepSizeCell] = [.init(packed: 399, pushed: true), .init(packed: 400, pushed: false)]
}

/// One side of one edge of the node's path: the recipient's app quit, the node keeps it, and his
/// relaunched app collects it; or the node refuses it.
struct OffSizeCell: Sendable, CustomTestStringConvertible {
    let threshold: String
    let packed: Int
    let payload: ComposedMessage.Payload
    /// The container (`msgpack([timestamp, [entry + stamp]])`), the node copy's data.
    let container: Int
    /// How the copy reaches the node (ReTiCA's rule); nil: refused at its advertisement.
    let nodeCopy: AppWireMethod?
    /// Bob's app collects it; false: the node keeps it (past his pull cap).
    var collected = true
    /// Bob's delivery limit, which his `/get` sends as the pull cap; nil: the app's own.
    var bobLimitKB: UInt64? = nil
    /// The node's per-transfer and per-sync limits; nil: the defaults.
    var nodeLimitsKB: SizeNodeLimits? = nil

    var testDescription: String {
        "\(threshold): \(packed) \(payload) off" + (bobLimitKB.map { " (bob \($0) KB)" } ?? "")
            + (nodeLimitsKB.map { " (node \($0.transfer)/\($0.sync) KB)" } ?? "")
    }

    var row: String {
        let topology = "hub, off" + (bobLimitKB.map { ", bob's limit \($0) KB" } ?? "")
            + (nodeLimitsKB.map { ", node's limits \($0.transfer) / \($0.sync) KB" } ?? "")
        return "| \(threshold) | \(packed) | \(payload) | \(topology) | \(container) → "
            + (nodeCopy.map { "\($0); \(collected ? "collected" : "kept by the node")" }
                ?? "refused at the advertisement; retried, Not sent") + " |"
    }

    static let all: [OffSizeCell] = [
        .init(threshold: "opportunistic", packed: 399, payload: .text, container: 526,
              nodeCopy: .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false)),
        .init(threshold: "opportunistic", packed: 400, payload: .text, container: 542,
              nodeCopy: .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false)),
        // IS-13: reference sends 334 as a Resource; ReTiCA as a link packet (faster, interop-safe).
        .init(threshold: "propagated cut (reference 319)", packed: 191, payload: .text, container: 318, nodeCopy: .linkPacket),
        .init(threshold: "propagated cut (reference 319)", packed: 192, payload: .text, container: 334, nodeCopy: .linkPacket),
        .init(threshold: "propagated cut", packed: 303, payload: .text, container: 430, nodeCopy: .linkPacket),
        .init(threshold: "propagated cut", packed: 304, payload: .text, container: 446,
              nodeCopy: .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false)),
        .init(threshold: "hashmap", packed: 34_143, payload: .compressible, container: 34_270,
              nodeCopy: .resource(parts: 74, segments: 1, hashmapUpdates: 0, compressed: false)),
        .init(threshold: "hashmap", packed: 34_144, payload: .compressible, container: 34_286,
              nodeCopy: .resource(parts: 75, segments: 1, hashmapUpdates: 1, compressed: false)),
        // IS-11 fixed: no sender check; the node checks its per-sync limit only. Both sides of
        // 256 KB × 1000 against the container, where a reinstated per-transfer check would sit.
        .init(threshold: "PN transfer limit", packed: 255_871, payload: .compressible, container: 256_000,
              nodeCopy: .resource(parts: 552, segments: 1, hashmapUpdates: 7, compressed: false)),
        .init(threshold: "PN transfer limit", packed: 255_872, payload: .compressible, container: 256_016,
              nodeCopy: .resource(parts: 552, segments: 1, hashmapUpdates: 7, compressed: false)),
        // The app pulls 64 MB, so a ReTiCAMsgr phone collects both.
        .init(threshold: "pull cap (library 1000 KB)", packed: 999_839, payload: .compressible, container: 999_968,
              nodeCopy: .resource(parts: 2156, segments: 1, hashmapUpdates: 29, compressed: false)),
        .init(threshold: "pull cap (library 1000 KB)", packed: 999_840, payload: .compressible, container: 999_984,
              nodeCopy: .resource(parts: 2156, segments: 1, hashmapUpdates: 29, compressed: false)),
        // A client at the library's 1000 KB: the node's selection (PropagationNode.swift:96-105) at its edge.
        .init(threshold: "pull cap (library 1000 KB)", packed: 999_839, payload: .compressible, container: 999_968,
              nodeCopy: .resource(parts: 2156, segments: 1, hashmapUpdates: 29, compressed: false), bobLimitKB: 1000),
        .init(threshold: "pull cap (library 1000 KB)", packed: 999_840, payload: .compressible, container: 999_984,
              nodeCopy: .resource(parts: 2156, segments: 1, hashmapUpdates: 29, compressed: false), collected: false,
              bobLimitKB: 1000),
        .init(threshold: "segment", packed: 1_048_431, payload: .compressible, container: 1_048_560,
              nodeCopy: .resource(parts: 2260, segments: 1, hashmapUpdates: 30, compressed: false)),
        .init(threshold: "segment", packed: 1_048_432, payload: .compressible, container: 1_048_576,
              nodeCopy: .resource(parts: 2261, segments: 2, hashmapUpdates: 30, compressed: false)),
        // The node's per-sync limit at a configured 70 KB (64 KB per transfer), both sides.
        .init(threshold: "PN sync limit", packed: 69_871, payload: .compressible, container: 70_000,
              nodeCopy: .resource(parts: 151, segments: 1, hashmapUpdates: 2, compressed: false),
              nodeLimitsKB: SizeNodeLimits(transfer: 64, sync: 70)),
        .init(threshold: "PN sync limit", packed: 69_872, payload: .compressible, container: 70_016, nodeCopy: nil,
              nodeLimitsKB: SizeNodeLimits(transfer: 64, sync: 70)),
        .init(threshold: "PN sync limit", packed: 10_239_872, payload: .compressible, container: 10_240_016, nodeCopy: nil),
    ]
}

/// More than 1 MB waiting on the node for an off phone, collected in ONE `/get` response (final
/// review F-1, IS-31): a node answers with every wanted message that fits the client's stated limit
/// (PropagationNode.swift:96-107; LXMF 1.3.0 LXMRouter.py:1743-1768), and the app states 65,536 KB
/// (S15), so the whole mailbox is one response. A response over MAX_EFFICIENT_SIZE 1,048,575 B goes
/// in segments, as reference RNS sends it (Resource.py:117, :278-312, :787-797) and as the world's
/// node, ReTiCA's `LXMFServiceNode`, now sends it (`LinkSession.startReplySend`, ReTiCA 8a52ce6).
struct SplitMailboxCell: Sendable, CustomTestStringConvertible {
    let name: String
    /// The packed size of each message left with the node, in the order alice sends them: a text
    /// under 400 B, else a file of 'x' (`payload`).
    let messages: [Int]
    /// The response's data size `d` (`dataSize(messages)`) and its segments.
    let dataSize: Int
    let segments: Int

    init(_ name: String, _ messages: [Int], segments: Int) {
        self.name = name
        self.messages = messages
        self.dataSize = SplitMailboxCell.dataSize(messages)
        self.segments = segments
    }

    var testDescription: String { "split mailbox, \(name): d \(dataSize), \(segments) segment(s)" }

    var row: String {
        "| split mailbox | \(messages.map(String.init).joined(separator: " + ")) | "
            + messages.map { "\(Self.payload($0))" }.joined(separator: " + ")
            + " | hub, off | /get response d \(dataSize), \(segments) segment\(segments == 1 ? "" : "s"); each shown once |"
    }

    static func payload(_ packed: Int) -> ComposedMessage.Payload { packed < 400 ? .text : .compressible }

    /// A message's bytes in the response: the stored entry less its stamp (LXMRouter.py:1767;
    /// PropagationNode.swift), stored = 144 + 16·⌊(packed − 16)/16⌋ (the container less its 11 B
    /// and bin header of framing), so 112 + 16·⌊(packed − 16)/16⌋, behind its msgpack bin header
    /// (2, 3 or 5 B).
    static func entry(_ packed: Int) -> Int {
        let blob = 112 + 16 * ((packed - 16) / 16)
        return blob + (blob <= 0xFF ? 2 : blob <= 0xFFFF ? 3 : 5)
    }

    /// `[bin(16) request_id, [entries]]`: 1 + 18 + 1 B (fixarrays, up to 15 messages) and the entries.
    static func dataSize(_ messages: [Int]) -> Int { 20 + messages.reduce(0) { $0 + entry($1) } }

    static let all: [SplitMailboxCell] = [
        // 20 + (5 + 112 + 16·65,485) + 3·(2 + 224) = 1,048,575 = MAX_EFFICIENT_SIZE: one Resource.
        .init("at the split", [1_047_776, 130, 130, 130], segments: 1),
        // 20 + (5 + 112 + 16·65,482) + 2·(2 + 224) + (3 + 272) = 1,048,576: two segments, the second of 1 B.
        .init("one over the split", [1_047_728, 130, 130, 176], segments: 2),
        // 20 + 2·(5 + 112 + 16·49,999) = 1,600,222: two segments.
        .init("2 × 800 KB", [800_000, 800_000], segments: 2),
        // The verdict's case: a 1.5 MB photo waiting, and a short text behind it.
        // 20 + (5 + 112 + 16·93,749) + (2 + 224) = 1,500,347: two segments.
        .init("a short text behind 1.5 MB", [1_500_000, 130], segments: 2),
    ]
}

/// A propagation node's per-transfer and per-sync limits, in KB.
struct SizeNodeLimits: Sendable, Equatable {
    let transfer: Int
    let sync: Int
}

/// What the composer shows under a picked file of `bytes` raw bytes.
struct ComposerNoteCell: Sendable, CustomTestStringConvertible {
    let bytes: Int
    let note: String?
    let name: String
    var testDescription: String { "composer note: \(bytes) B" }
    var row: String { "| composer note | \(bytes) B file | compressible | composer | \(name) |" }
    static let all: [ComposerNoteCell] = [
        .init(bytes: 256_000, note: nil, name: "none"),
        .init(bytes: 256_001, note: AttachmentSizeNote.overPeer, name: "overPeer"),
        .init(bytes: 1_000_000, note: AttachmentSizeNote.overPeer, name: "overPeer"),
        .init(bytes: 1_000_001, note: AttachmentSizeNote.overDelivery, name: "overDelivery"),
        .init(bytes: 10_240_000, note: AttachmentSizeNote.overDelivery, name: "overDelivery"),
        .init(bytes: 10_240_001, note: AttachmentSizeNote.overNode, name: "overNode"),
        .init(bytes: 65_536_000, note: AttachmentSizeNote.overNode, name: "overNode"),
        .init(bytes: 65_536_001, note: AttachmentSizeNote.overApp, name: "overApp"),
    ]
}

enum SizeRows {
    static func expected(_ method: AppWireMethod, refused: Bool) -> String {
        guard refused, case let .resource(_, segments, _, compressed) = method else { return "\(method)" }
        return "refused; first adv of \(segments) segment\(segments == 1 ? "" : "s")\(compressed ? ", bz2" : "")"
    }
}

// MARK: - Running a cell

@MainActor
enum SizeScenario {
    /// Diagnosis hook, as the transition matrix's `T8A_ONLY`: with `T9_ONLY` set (cells separated by
    /// ";", `testDescription` exactly), only those cells run.
    static func only(_ description: String) -> Bool {
        guard let only = ProcessInfo.processInfo.environment["T9_ONLY"] else { return true }
        return only.split(separator: ";").contains { $0 == description }
    }

    /// Picks the file (if any) in the open chat and returns the caption to send.
    static func compose(_ message: ComposedMessage, on phone: Phone) async {
        if let file = message.file {
            await phone.attach(file, kind: AttachmentKind.file, name: ComposedMessage.fileName)
            #expect(phone.store.state.pendingAttachment?.size == file.count, "the composer holds the file")
        }
    }

    /// The sent row's `wireSize`: the size the app packed.
    static func wireSize(_ phone: Phone, hash: String, caption: String) async throws -> Int? {
        try await phone.rows(withBody: caption).first { $0.messageHash == hash }?.wireSize
    }

    static func label(_ status: String?) -> String { status.map { MessageStatusLabel.text(for: $0) } ?? "no row" }

    /// The recipient's chat shows it once, with its file intact.
    static func shownOnce(_ message: ComposedMessage, at bob: Phone, method: String, _ description: String) async throws {
        let rows = try await bob.rows(withBody: message.caption)
        #expect(rows.count == 1, "\(description): bob's chat shows it once: \(rows.count)")
        #expect(rows.first?.arrivalMethod == method, "\(description): it arrived \(method): \(rows.first?.arrivalMethod ?? "none")")
        #expect(rows.first?.validated == true, "\(description): its signature checked")
        if let file = message.file {
            let paths = try await bob.attachmentPaths(of: rows)
            #expect(paths.count == 1, "\(description): bob's row has its file")
            if let path = paths.first, !path.isEmpty {
                let bytes = try? Data(contentsOf: bob.attachmentStore.url(forRelativePath: path))
                #expect(bytes == file, "\(description): the file on bob's phone is the one alice picked")
            } else {
                Issue.record("\(description): the file is missing on bob's phone")
            }
        }
    }

    /// Checks the wire against `method` exactly. For a refused one: one advertisement declaring the
    /// whole message, `segments`, bz2 as given, and no part.
    static func checkWire(_ wire: AppSentWire, _ method: AppWireMethod, refused: Bool, total: Int, _ description: String) {
        if refused, case let .resource(_, segments, _, compressed) = method {
            #expect(wire.advertisements == 1 && wire.parts == 0 && wire.linkRequests == 1,
                    "\(description): the transfer ends at its first advertisement, no part sent: \(wire)")
            #expect(wire.decoded.first == AppAdvertisement(dataSize: UInt64(total), totalSegments: UInt64(segments),
                                                            compressed: compressed),
                    "\(description): the advertisement declares the whole message: \(wire.decoded)")
            return
        }
        #expect(wire.method == method, "\(description): \(wire)")
        switch method {
        case .opportunistic:
            #expect(wire.packets == 1 && wire.linkRequests == 0, "\(description): one packet, no retry: \(wire)")
        case .linkPacket:
            #expect(wire.linkRequests == 1 && wire.linkPackets == 1, "\(description): \(wire)")
        case .resource:
            #expect(wire.linkRequests == 1, "\(description): one link: \(wire)")
            #expect(wire.decoded.count == wire.advertisements && wire.decoded.first?.dataSize == UInt64(total),
                    "\(description): every advertisement read, the first declaring the whole message: \(wire.decoded)")
        }
    }

    // MARK: Online, phone to phone

    static func runOnline(_ cell: OnlineSizeCell) async throws {
        let wallStart = ContinuousClock.now
        let description = cell.testDescription
        guard only(description) else { return }
        defer { print("WALL \(description) \(ContinuousClock.now - wallStart)") }
        let (world, alice, bob) = await AppWorldMediaTests.pair(on: cell.medium)
        await alice.openChat(with: bob)
        let message = cell.message(from: alice, to: bob)
        await compose(message, on: alice)
        let keys = SizeLinkKeys()
        world.afterEachCarry = { keys.harvest(phones: [alice, bob]) }
        let start = world.elapsed
        let mark = world.arrivalMark(of: bob)
        let hash = try await alice.send(message.caption, to: bob)
        #expect(try await wireSize(alice, hash: hash, caption: message.caption) == cell.packed,
                "\(description): the app packed \(cell.packed) B")
        let decided = try await world.advance(upTo: 600) {
            keys.harvest(phones: [alice, bob])
            let status = try await alice.status(of: hash)
            return status == MessageStatus.delivered || status == MessageStatus.failed
        }
        keys.harvest(phones: [alice, bob])
        let took = world.elapsed - start
        let wire = world.sentWire(by: alice.port, to: bob.address, since: start, keys: keys)
        let status = try await alice.status(of: hash)
        print("CELL \(description) decided \(decided) after \(took) row \(label(status)) \(wire)")
        #expect(decided, "\(description): alice's row decided within 600 s")
        #expect(world.arrivalMedia(of: bob, since: mark) == [cell.medium],
                "\(description): it reached bob's app by the \(cell.medium): \(world.arrivalMedia(of: bob, since: mark))")
        if cell.refused {
            let row = try await alice.rows(with: bob).first { $0.messageHash == hash }
            #expect(status == MessageStatus.failed && row?.failureReason == FailureReason.rejected,
                    "\(description): alice's row says Not sent, refused: \(label(status)), \(row?.failureReason ?? "no reason")")
            #expect(try await bob.rows(withBody: message.caption).isEmpty, "\(description): bob's chat never shows it")
        } else {
            #expect(status == MessageStatus.delivered, "\(description): alice's row says Delivered: \(label(status))")
            try await shownOnce(message, at: bob, method: cell.method == .opportunistic ? ArrivalMethod.opportunistic : ArrivalMethod.direct,
                                description)
        }
        checkWire(wire, cell.method, refused: cell.refused, total: cell.packed, description)

        await world.advance(seconds: 90, step: 5)
        #expect(try await alice.status(of: hash) == status, "\(description): nothing more was reported")
        #expect(try await bob.rows(withBody: message.caption).count == (cell.refused ? 0 : 1), "\(description): never shown twice")
        #expect(world.sentWire(by: alice.port, to: bob.address, since: start, keys: keys) == wire,
                "\(description): nothing more was sent")
        await world.shutDown()
    }

    // MARK: Online, to a reference app

    static func runReferenceApp(_ cell: ReferenceAppSizeCell) async throws {
        let wallStart = ContinuousClock.now
        let description = cell.testDescription
        guard only(description) else { return }
        defer { print("WALL \(description) \(ContinuousClock.now - wallStart)") }
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: false, platform: .mac, pushRegistered: false,
                                periodicSync: false)
        let carol = world.correspondent("carol")
        let hub = world.hub()
        await hub.start()
        await carol.start()
        await alice.launch()
        await carol.announce(stampCost: cell.stamped ? 1 : nil)
        let hex = carol.address.map { String(format: "%02x", $0) }.joined()
        let listed = await alice.announcesShow(hex, within: 60)
        #expect(listed, "premise: carol is in alice's Announces")
        await alice.store.send(.startConversation(hex))
        await alice.store.send(.chatAppeared)
        let sendable = await world.advance(upTo: 30) { alice.store.state.reachablePeers.contains(hex) }
        #expect(sendable, "premise: alice's Send button is enabled for carol")
        let knowsAlice = await world.advance(upTo: 30) { carol.store.state.endpoint.recall(destinationHash: alice.address) != nil }
        #expect(knowsAlice, "premise: carol's app heard alice's announce")

        let message = ComposedMessage.make(packing: cell.packed, cell.payload, source: alice.identity,
                                           destination: carol.address, tag: "\(cell.packed) \(cell.payload) ")
        await SizeScenario.compose(message, on: alice)
        let keys = SizeLinkKeys()
        world.afterEachCarry = { keys.harvest(phones: [alice], correspondent: carol) }
        let start = world.elapsed
        await alice.store.send(.binding(.set(\.draft, message.caption)))
        await alice.store.send(.sendTapped)
        var hash = ""
        try await world.run(until: {
            hash = try await alice.rows(with: carol).last { $0.isOutgoing && $0.body == message.caption }?.messageHash ?? ""
            return !hash.isEmpty
        })
        #expect(!hash.isEmpty, "\(description): alice's app stored the row")
        #expect(try await wireSize(alice, hash: hash, caption: message.caption) == cell.packed, "\(description): the app packed \(cell.packed) B")
        let decided = try await world.advance(upTo: 600) {
            keys.harvest(phones: [alice], correspondent: carol)
            let status = try await alice.status(of: hash)
            return status == MessageStatus.delivered || status == MessageStatus.failed
        }
        keys.harvest(phones: [alice], correspondent: carol)
        let wire = world.sentWire(by: alice.port, to: carol.address, since: start, keys: keys)
        let status = try await alice.status(of: hash)
        print("CELL \(description) decided \(decided) after \(world.elapsed - start) row \(label(status)) \(wire)")
        #expect(decided, "\(description): alice's row decided within 600 s")
        let content = Data(message.caption.utf8)
        if cell.refused {
            let row = try await alice.rows(with: carol).first { $0.messageHash == hash }
            #expect(status == MessageStatus.failed && row?.failureReason == FailureReason.rejected,
                    "\(description): alice's row says Not sent, refused: \(label(status)), \(row?.failureReason ?? "no reason")")
            #expect(carol.received.value.isEmpty, "\(description): carol's app never shows it")
        } else {
            #expect(status == MessageStatus.delivered, "\(description): alice's row says Delivered: \(label(status))")
            let got = carol.received.value
            #expect(got.count == 1 && got.first?.message.content == content && got.first?.validated == true,
                    "\(description): carol's app shows it once, signed: \(got.count)")
            let expected: LXMFRouter.DeliveryMethod = cell.method == .opportunistic ? .opportunistic : .direct
            #expect(got.first?.method == expected, "\(description): it arrived \(expected)")
            if let file = message.file {
                #expect(got.first.flatMap { AttachmentWire.decode($0.message.fields) }?.data == file,
                        "\(description): carol has the file alice picked")
            }
            if cell.stamped {
                #expect(got.first?.message.stamp != nil, "\(description): alice's app stamped it")
            }
        }
        checkWire(wire, cell.method, refused: cell.refused, total: cell.total, description)

        await world.advance(seconds: 90, step: 5)
        #expect(try await alice.status(of: hash) == status, "\(description): nothing more was reported")
        #expect(carol.received.value.count == (cell.refused ? 0 : 1), "\(description): never shown twice")
        #expect(world.sentWire(by: alice.port, to: carol.address, since: start, keys: keys) == wire,
                "\(description): nothing more was sent")
        await world.shutDown()
    }

    // MARK: The node's path

    /// Alice (Mac) and Bob (iPhone) on the hub with the world's node, both apps pointed at it,
    /// launched and introduced (each other and the node), Alice's chat with Bob open, a quiet minute.
    /// `bobLimitKB`: Bob's delivery limit, the pull cap his `/get` sends (nil: the app's own);
    /// `nodeLimitsKB`: the node's limits (nil: the defaults).
    static func withNode(bobRegistered: Bool, bobLimitKB: UInt64? = nil,
                         nodeLimitsKB: SizeNodeLimits? = nil) async -> (AppWorld, Phone, Phone, NodeHost)? {
        let world = AppWorld()
        let alice = world.phone("alice", platform: .mac, pushRegistered: false, periodicSync: false)
        let bob = world.phone("bob", platform: .iOS, pushRegistered: bobRegistered, periodicSync: false,
                              deliveryLimitKB: bobLimitKB)
        let node = world.propagationNode(limitsKB: nodeLimitsKB.map { (transfer: $0.transfer, sync: $0.sync) })
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.open()
        await bob.open()
        await alice.waitUntilLaunched()
        await bob.waitUntilLaunched()
        let introduced = await world.advance(upTo: 60) {
            guard await alice.knowsPath(to: bob.address), await bob.knowsPath(to: alice.address) else { return false }
            guard await alice.knowsPath(to: world.propagationNodeAddress) else { return false }
            return await bob.knowsPath(to: world.propagationNodeAddress)
        }
        guard introduced else {
            Issue.record("premise: alice, bob and the node were not introduced within 60 s")
            await world.shutDown()
            return nil
        }
        if bobRegistered {
            // The hub passes an announce on after a short random wait (as the transition matrix).
            await world.advance(seconds: 10)
            await bob.registerForPush(bindsPathResponses: false)
        }
        await alice.openChat(with: bob)
        await world.advance(seconds: 60, step: 5)
        return (world, alice, bob, node)
    }

    static func runOff(_ cell: OffSizeCell) async throws {
        let wallStart = ContinuousClock.now
        let description = cell.testDescription
        guard only(description) else { return }
        defer { print("WALL \(description) \(ContinuousClock.now - wallStart)") }
        guard let (world, alice, bob, node) = await withNode(bobRegistered: false, bobLimitKB: cell.bobLimitKB,
                                                             nodeLimitsKB: cell.nodeLimitsKB) else { return }
        // The app's own init sets it unless the cell overrides it (S15: 65,536 KB, AppFeature.swift:721).
        #expect(bob.store.state.node.client.deliveryTransferLimitKB == cell.bobLimitKB ?? 65_536,
                "premise: bob's pull cap")
        #expect(node.store.state.effectivePropagationSyncLimitKB == cell.nodeLimitsKB?.sync ?? 10_240,
                "premise: the node's per-sync limit")
        let message = ComposedMessage.make(packing: cell.packed, cell.payload, from: alice, to: bob,
                                           tag: "\(cell.packed) \(cell.payload) ")
        await compose(message, on: alice)
        await bob.quit()
        let keys = SizeLinkKeys()
        // A refused upload's link opens and closes inside one pass: read its key as it goes.
        world.afterEachCarry = { keys.harvest(phones: [alice], node: node) }
        let start = world.elapsed
        let hash = try await alice.send(message.caption, to: bob)
        #expect(try await wireSize(alice, hash: hash, caption: message.caption) == cell.packed,
                "\(description): the app packed \(cell.packed) B")
        var failedSeen = false
        let refused = cell.nodeCopy == nil
        let decided = try await world.advance(upTo: 900) {
            keys.harvest(phones: [alice], node: node)
            let status = try await alice.status(of: hash)
            if status == MessageStatus.failed { failedSeen = true }
            // Refused: an upload that gets past its advertisement is a failure already; stop early.
            if refused, world.sentWire(by: alice.port, to: world.propagationNodeAddress, since: start, keys: keys).parts > 0 {
                return true
            }
            return status == MessageStatus.propagated || status == MessageStatus.delivered || status == MessageStatus.failed
        }
        keys.harvest(phones: [alice], node: node)
        let up = world.sentWire(by: alice.port, to: world.propagationNodeAddress, since: start, keys: keys)
        let status = try await alice.status(of: hash)
        let held = node.store.state.pn.store.entries(forDestination: bob.address).count
        print("CELL \(description) decided \(decided) after \(world.elapsed - start) row \(label(status)) held \(held) up \(up)")
        #expect(decided, "\(description): alice's row decided within 900 s")

        guard let nodeCopy = cell.nodeCopy else {
            if up.parts > 0 {
                // Not refused: the rest (a 10 MB download for bob) would only take long to say so.
                Issue.record("\(description): the node took parts of an upload over its per-sync limit: \(up)")
                await world.shutDown()
                return
            }
            // The node refuses it at every advertisement (LinkSession.swift:830-831); the sender
            // retries, one link and one advertisement per attempt, LXMFDelivery.maxAttempts = 5
            // (LXMFDelivery.swift:31; reference opens at most 4 fresh links, LXMRouter.py:3282-3286,
            // pinned at ReTiCA's 5 as the library tier does), and tells the person it failed.
            #expect(status == MessageStatus.failed, "\(description): alice's row says Not sent: \(label(status))")
            #expect(held == 0, "\(description): the node holds nothing for bob")
            #expect(up.parts == 0 && up.advertisements == 5 && up.linkRequests == 5,
                    "\(description): refused at each of 5 advertisements, one link each, no part: \(up)")
            #expect(up.decoded.count == up.advertisements && up.decoded.allSatisfy { $0.dataSize == UInt64(cell.container) },
                    "\(description): each declares the container: \(up.decoded)")
            await world.advance(seconds: 300, step: 10)
            #expect(try await alice.status(of: hash) == MessageStatus.failed, "\(description): nothing more was reported")
            #expect(world.sentWire(by: alice.port, to: world.propagationNodeAddress, since: start, keys: keys) == up,
                    "\(description): nothing more was sent to the node")
            await bob.relaunch()
            await world.advance(upTo: 300) { bob.store.state.propagationSyncState == .complete }
            #expect(try await bob.rows(withBody: message.caption).isEmpty, "\(description): bob's chat never shows it")
            await world.shutDown()
            return
        }

        #expect(status == MessageStatus.propagated && !failedSeen,
                "\(description): alice's row says Stored for pickup, never Not sent: \(label(status))")
        #expect(held == 1, "\(description): the node holds one copy for bob: \(held)")
        #expect(up.linkRequests == 1, "\(description): one link to the node: \(up)")
        #expect(up.method == nodeCopy, "\(description): to the node: \(up)")
        if case .resource = nodeCopy {
            #expect(up.decoded.count == up.advertisements && up.decoded.first?.dataSize == UInt64(cell.container),
                    "\(description): the advertisement declares the container: \(up.decoded)")
        } else {
            #expect(up.linkPackets == 1, "\(description): one link packet: \(up)")
        }

        // Past the delivery copy's last attempt.
        await world.advance(seconds: 300, step: 10)
        #expect(try await alice.status(of: hash) == MessageStatus.propagated, "\(description): nothing more was reported")
        #expect(world.sentWire(by: alice.port, to: world.propagationNodeAddress, since: start, keys: keys) == up,
                "\(description): the node copy was not sent again")
        // The delivery copy Bob never answered, over its whole life: packets while it fits one
        // (at most `LXMFDelivery.opportunisticAttemptLimit` 6, LXMFDelivery.swift:92), else link
        // requests (at most `maxAttempts` 5, :31).
        let toBob = world.sentWire(by: alice.port, to: bob.address, since: start, keys: keys)
        if cell.packed <= 399 {
            #expect((1...6).contains(toBob.packets) && toBob.linkRequests == 0, "\(description): to bob: \(toBob)")
        } else {
            #expect(toBob.packets == 0 && (1...5).contains(toBob.linkRequests), "\(description): to bob: \(toBob)")
        }
        #expect(node.store.state.pn.store.entries(forDestination: bob.address).count == 1, "\(description): stored once")

        await bob.relaunch()
        if !cell.collected {
            // Past his pull cap: his sync completes and the node keeps it (PropagationNode.swift:105).
            let synced = await world.advance(upTo: 900) { bob.store.state.propagationSyncState == .complete }
            #expect(synced, "\(description): bob's relaunched app synced")
            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(withBody: message.caption).isEmpty, "\(description): bob's chat does not show it")
            #expect(try await bob.downloadedTransientIds().isEmpty, "\(description): bob downloaded nothing")
            #expect(node.store.state.pn.store.entries(forDestination: bob.address).count == 1,
                    "\(description): the node keeps it")
            #expect(try await alice.status(of: hash) == MessageStatus.propagated,
                    "\(description): alice's row still says Stored for pickup")
            await world.shutDown()
            return
        }
        let collected = try await world.advance(upTo: 900) {
            try await !bob.rows(withBody: message.caption).isEmpty && bob.store.state.propagationSyncState == .complete
        }
        #expect(collected, "\(description): bob's relaunched app collected it")
        try await shownOnce(message, at: bob, method: ArrivalMethod.propagated, description)
        #expect(try await bob.downloadedTransientIds().count == 1, "\(description): bob downloaded one copy")
        await world.advance(seconds: 90, step: 5)
        let settled = try await alice.status(of: hash)
        #expect(settled == MessageStatus.propagated || settled == MessageStatus.delivered,
                "\(description): alice's row says Stored or Delivered, never Not sent: \(label(settled))")
        #expect(try await bob.rows(withBody: message.caption).count == 1, "\(description): never shown twice")
        await world.shutDown()
    }

    // MARK: A split mailbox

    /// Alice leaves every message of `cell` with the node while Bob's app is quit (each waits until
    /// her row says Stored for pickup); Bob relaunches, and his app's one sync collects them all in
    /// one `/get` response. Asserts what Bob sees (every message in his chat once, its file whole),
    /// the response as the node wrote it (`d`, the segments, in order, once each), and the cost: one
    /// link from Bob to the node, no part written twice, nothing more after a second sync.
    static func runSplitMailbox(_ cell: SplitMailboxCell) async throws {
        let wallStart = ContinuousClock.now
        let description = cell.testDescription
        guard only(description) else { return }
        defer { print("WALL \(description) \(ContinuousClock.now - wallStart)") }
        guard let (world, alice, bob, node) = await withNode(bobRegistered: false) else { return }
        // The app's own init states the pull cap (S15, AppFeature.swift:721); the harness sets none.
        #expect(bob.store.state.node.client.deliveryTransferLimitKB == 65_536, "premise: bob's pull cap is the app's 65,536 KB")
        await bob.quit()
        let keys = SizeLinkKeys()
        world.afterEachCarry = { keys.harvest(phones: [alice, bob], node: node) }
        var sent: [ComposedMessage] = []
        for (n, packed) in cell.messages.enumerated() {
            let message = ComposedMessage.make(packing: packed, SplitMailboxCell.payload(packed), from: alice, to: bob,
                                               tag: "m\(n) ")
            await compose(message, on: alice)
            let hash = try await alice.send(message.caption, to: bob)
            #expect(try await wireSize(alice, hash: hash, caption: message.caption) == packed,
                    "\(description): message \(n): the app packed \(packed) B")
            let left = try await world.advance(upTo: 900) {
                let status = try await alice.status(of: hash)
                return status == MessageStatus.propagated || status == MessageStatus.failed
            }
            let status = try await alice.status(of: hash)
            #expect(left && status == MessageStatus.propagated,
                    "\(description): message \(n) left with the node (Stored for pickup): \(label(status))")
            sent.append(message)
        }
        let held = node.store.state.pn.store.entries(forDestination: bob.address).count
        #expect(held == cell.messages.count, "\(description): the node holds \(held) of \(cell.messages.count) for bob")

        let start = world.elapsed
        await bob.relaunch()
        let collected = try await world.advance(upTo: 1200) {
            keys.harvest(phones: [alice, bob], node: node)
            guard bob.store.state.propagationSyncState == .complete else { return false }
            for message in sent {
                if try await bob.rows(withBody: message.caption).isEmpty { return false }
            }
            return true
        }
        keys.harvest(phones: [alice, bob], node: node)
        var shown = 0
        for message in sent {
            if try await !bob.rows(withBody: message.caption).isEmpty { shown += 1 }
        }
        let answer = world.repliedWire(by: node.port, onLinksOpenedBy: bob.port, to: world.propagationNodeAddress,
                                       since: start, keys: keys)
        let response = answer.advertisements.filter(\.isResponse)
        print("CELL \(description) collected \(collected) after \(world.elapsed - start) shown \(shown) of \(sent.count) response \(response.map { "d \($0.dataSize) \($0.segmentIndex)/\($0.totalSegments)" }) parts \(answer.parts)")
        #expect(collected, "\(description): every waiting message arrives: \(shown) of \(sent.count)")
        for message in sent { try await shownOnce(message, at: bob, method: ArrivalMethod.propagated, description) }
        #expect(try await bob.downloadedTransientIds().count == sent.count, "\(description): bob downloaded each once")

        // The node's answer: one response, `d` as derived, in reference's segments.
        #expect(answer.undecoded == 0, "\(description): every advertisement on bob's link to the node was read")
        #expect(response.count == cell.segments, "\(description): \(cell.segments) segment(s): \(response.map(\.segmentIndex))")
        #expect(response.allSatisfy { $0.dataSize == UInt64(cell.dataSize) }, "\(description): d = \(cell.dataSize): \(response.map(\.dataSize))")
        #expect(response.allSatisfy { $0.totalSegments == UInt64(cell.segments) }, "\(description): l = \(cell.segments)")
        #expect(response.map(\.segmentIndex) == (1...cell.segments).map { UInt64($0) }, "\(description): in order, once each")
        #expect(response.allSatisfy { $0.isSplit == (cell.segments > 1) }, "\(description): the split flag")
        let declared = answer.advertisements.reduce(0) { $0 + Int($1.numberOfParts) }
        #expect(answer.parts == declared, "\(description): no part sent twice: \(answer.parts) of \(declared)")
        let toNode = world.sentWire(by: bob.port, to: world.propagationNodeAddress, since: start, keys: keys)
        #expect(toNode.linkRequests == 1, "\(description): one link from bob to the node: \(toNode)")

        // Never shown twice, and the node was told: a second sync brings nothing more.
        await world.advance(seconds: 60, step: 5)
        await bob.store.send(.syncTapped)
        await world.advance(seconds: 120, step: 5)
        for message in sent {
            #expect(try await bob.rows(withBody: message.caption).count == 1, "\(description): never shown twice")
        }
        #expect(try await bob.downloadedTransientIds().count == sent.count, "\(description): nothing downloaded again")
        await world.shutDown()
    }

    // MARK: Asleep

    static func runAsleep(_ cell: AsleepSizeCell) async throws {
        let wallStart = ContinuousClock.now
        let description = cell.testDescription
        guard only(description) else { return }
        defer { print("WALL \(description) \(ContinuousClock.now - wallStart)") }
        guard let (world, alice, bob, node) = await withNode(bobRegistered: true) else { return }
        let message = ComposedMessage.make(packing: cell.packed, .text, from: alice, to: bob, tag: "\(cell.packed) asleep ")
        await bob.background()
        let closed = await world.advance(upTo: 10) { !bob.hubSocketOpen }
        #expect(closed, "premise: bob's backgrounded app closed its hub socket")
        let keys = SizeLinkKeys()
        world.afterEachCarry = { keys.harvest(phones: [alice], node: node) }
        let start = world.elapsed
        let hash = try await alice.send(message.caption, to: bob)
        #expect(try await wireSize(alice, hash: hash, caption: message.caption) == cell.packed,
                "\(description): the app packed \(cell.packed) B")
        func pushedData() -> [Data] {
            world.pushesWaiting(for: bob).filter { Packet(raw: $0)?.packetType == .data }
        }
        if cell.pushed {
            let pushed = await world.advance(upTo: 60) { !pushedData().isEmpty }
            #expect(pushed, "\(description): the hub pushed a DATA packet for bob")
            #expect(pushedData().count == 1, "\(description): one DATA packet pushed: \(pushedData().count)")
            let proofs = await bob.deliverWaitingPushes()
            // No virtual time passes: Delivered follows the extension's proof of the pushed copy.
            let status = try await alice.status(of: hash)
            print("CELL \(description) pushed after \(world.elapsed - start) proofs \(proofs.count) row \(label(status))")
            #expect(status == MessageStatus.delivered, "\(description): alice's row says Delivered by the pushed copy's proof: \(label(status))")
            await bob.pushWake()
            try await shownOnce(message, at: bob, method: ArrivalMethod.opportunistic, description)
            let wire = world.sentWire(by: alice.port, to: bob.address, since: start, keys: keys)
            #expect(wire.packets == 1 && wire.linkRequests == 0, "\(description): one packet: \(wire)")
            await world.advance(seconds: 90, step: 5)
            #expect(try await alice.status(of: hash) == MessageStatus.delivered, "\(description): nothing more was reported")
            #expect(try await bob.rows(withBody: message.caption).count == 1, "\(description): never shown twice")
            #expect(node.store.state.pn.store.entries(forDestination: bob.address).isEmpty, "\(description): the node holds no copy")
            #expect(world.sentWire(by: alice.port, to: bob.address, since: start, keys: keys) == wire
                        && world.sentWire(by: alice.port, to: world.propagationNodeAddress, since: start, keys: keys) == AppSentWire()
                        && world.pushesWaiting(for: bob).isEmpty,
                    "\(description): nothing more was sent, to the node or by push")
            await world.shutDown()
            return
        }
        let stored = try await world.advance(upTo: 600) {
            keys.harvest(phones: [alice], node: node)
            let status = try await alice.status(of: hash)
            return status == MessageStatus.propagated || status == MessageStatus.delivered || status == MessageStatus.failed
        }
        let status = try await alice.status(of: hash)
        print("CELL \(description) stored \(stored) after \(world.elapsed - start) row \(label(status)) pushed \(world.pushesWaiting(for: bob).count)")
        #expect(status == MessageStatus.propagated, "\(description): alice's row says Stored for pickup: \(label(status))")
        #expect(pushedData().isEmpty, "\(description): no DATA packet for bob was pushed (a link is needed)")
        // Past the delivery copy's last attempt: its cost, and what the hub pushed for it.
        await world.advance(seconds: 300, step: 10)
        let toBob = world.sentWire(by: alice.port, to: bob.address, since: start, keys: keys)
        #expect(toBob.packets == 0 && (1...5).contains(toBob.linkRequests),
                "\(description): the delivery copy is 1 to 5 link requests (LXMFDelivery.maxAttempts), no packet: \(toBob)")
        let pushes = world.pushesWaiting(for: bob)
        #expect(pushes.allSatisfy { Packet(raw: $0)?.packetType == .linkRequest }
                    && pushes.count >= 1 && pushes.count <= toBob.linkRequests,
                "\(description): the hub pushed only link requests, at most one per request: \(pushes.count) of \(toBob.linkRequests)")
        // The node copy: container 542, a 2-part Resource on one link.
        let up = world.sentWire(by: alice.port, to: world.propagationNodeAddress, since: start, keys: keys)
        #expect(up.linkRequests == 1 && up.method == .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false)
                    && up.decoded.first?.dataSize == 542,
                "\(description): to the node, container 542 as 2 parts on one link: \(up) \(up.decoded)")
        await bob.foreground()
        let collected = try await world.advance(upTo: 600) {
            try await !bob.rows(withBody: message.caption).isEmpty && bob.store.state.propagationSyncState == .complete
        }
        #expect(collected, "\(description): bob's app collected it")
        try await shownOnce(message, at: bob, method: ArrivalMethod.propagated, description)
        await world.advance(seconds: 90, step: 5)
        let settled = try await alice.status(of: hash)
        #expect(settled == MessageStatus.propagated || settled == MessageStatus.delivered,
                "\(description): alice's row never says Not sent: \(label(settled))")
        #expect(try await bob.rows(withBody: message.caption).count == 1, "\(description): never shown twice")
        #expect(world.sentWire(by: alice.port, to: bob.address, since: start, keys: keys) == toBob
                    && world.sentWire(by: alice.port, to: world.propagationNodeAddress, since: start, keys: keys) == up,
                "\(description): nothing more was sent to bob or the node")
        await world.shutDown()
    }
}

// MARK: - Suites (each its own process, in parallel)
//
// The size cells are comprehensive (`.comprehensive`, docs/comprehensive-tests.md): the size family at
// the app tier. The fixes they re-check are the library's (IS-10, IS-11, IS-12, IS-14, IS-31), whose
// regression scenarios are in the library's main run. The composer-note and derivation tests below
// stay in the main run.

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppSizeOnlineHub {
    @Test(arguments: OnlineSizeCell.on(.hub))
    func edge(_ cell: OnlineSizeCell) async throws {
        try await withMainSerialExecutor { try await SizeScenario.runOnline(cell) }
    }
}

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppSizeOnlineLAN {
    @Test(arguments: OnlineSizeCell.on(.lan))
    func edge(_ cell: OnlineSizeCell) async throws {
        try await withMainSerialExecutor { try await SizeScenario.runOnline(cell) }
    }
}

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppSizeOnlineListener {
    @Test(arguments: OnlineSizeCell.on(.listener))
    func edge(_ cell: OnlineSizeCell) async throws {
        try await withMainSerialExecutor { try await SizeScenario.runOnline(cell) }
    }
}

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppSizeToReferenceApp {
    @Test(arguments: ReferenceAppSizeCell.all)
    func edge(_ cell: ReferenceAppSizeCell) async throws {
        try await withMainSerialExecutor { try await SizeScenario.runReferenceApp(cell) }
    }
}

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppSizeAsleep {
    @Test(arguments: AsleepSizeCell.all)
    func edge(_ cell: AsleepSizeCell) async throws {
        try await withMainSerialExecutor { try await SizeScenario.runAsleep(cell) }
    }
}

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppSizeOff {
    @Test(arguments: OffSizeCell.all)
    func edge(_ cell: OffSizeCell) async throws {
        try await withMainSerialExecutor { try await SizeScenario.runOff(cell) }
    }
}

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppSizeSplitMailbox {
    @Test(arguments: SplitMailboxCell.all)
    func mailbox(_ cell: SplitMailboxCell) async throws {
        try await withMainSerialExecutor { try await SizeScenario.runSplitMailbox(cell) }
    }
}

@MainActor
@Suite(.serialized) struct AppMessageSizeBoundaryTests {
    /// The composer's note under a picked file changes at each limit (PendingAttachment.swift:104-110),
    /// read from the size the composer holds (`pendingAttachment.size`, what AttachmentViews.swift:281
    /// passes to `AttachmentSizeNote.note`).
    @Test func theComposersNotesChangeAtEachLimit() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await AppWorldMediaTests.pair(on: .hub)
            await alice.openChat(with: bob)
            for cell in ComposerNoteCell.all {
                await alice.attach(ComposedMessage.bytes(cell.bytes, .compressible), kind: AttachmentKind.file,
                                   name: ComposedMessage.fileName)
                let size = alice.store.state.pendingAttachment?.size
                #expect(size == cell.bytes, "\(cell.testDescription): the composer holds the file")
                #expect(size.flatMap(AttachmentSizeNote.note(for:)) == cell.note,
                        "\(cell.testDescription): the note is \(cell.name)")
            }
            await world.shutDown()
        }
    }

    /// Every edge the cells sit on, re-derived from the production constants and builders, against
    /// the literal the cells assume.
    @Test func theEdgesAreWhereTheCodePutsThem() async {
        let world = AppWorld()
        let alice = world.phone("alice"), bob = world.phone("bob")
        func message(_ packed: Int, _ payload: ComposedMessage.Payload) -> LXMessage {
            let composed = ComposedMessage.make(packing: packed, payload, from: alice, to: bob, tag: "t ")
            let m = ComposedMessage.message(caption: composed.caption, file: composed.file, source: alice.identity,
                                            destination: bob.address)
            #expect(m.packed.count == packed)
            return m
        }
        // The app sends with no display name, photo, reply or timer: only the file field.
        #expect(AppFeature.outgoingFields(attachment: nil, replyTo: nil, replyQuote: nil, expirySeconds: nil,
                                          photo: ProfilePhotoOutbox.Plan()).isEmpty)
        // One packet; one link packet.
        #expect(message(399, .text).opportunisticFits && !message(400, .text).opportunisticFits)
        #expect(Packet.encryptedMDU == 383 && Link.mdu == 431)
        #expect(message(431, .incompressible).directRepresentation == .packet)
        #expect(message(432, .text).directRepresentation == .resource)
        // Stamped: a stamp of `LXStamper.stampSize` packs 34 B more (LXMessage.swift:114, `withStamp`
        // :154), which moves every stamped edge down by 34.
        let stampBytes = message(400, .text).withStamp(Data(count: LXStamper.stampSize)).packed.count - 400
        #expect(stampBytes == 34)
        for cell in ReferenceAppSizeCell.all where cell.stamped {
            #expect(message(cell.packed, cell.payload).withStamp(Data(count: LXStamper.stampSize)).packed.count == cell.total,
                    "\(cell.testDescription)")
        }
        // The propagated container, built by the real helpers with the node's 32-byte stamp.
        func container(_ packed: Int) -> Int {
            let entry = LXMFPropagation.stamplessEntry(message: message(packed, packed < 400 ? .text : .compressible),
                                                       recipientIdentity: bob.identity, ratchet: nil,
                                                       ephemeralPrivateKey: Data(repeating: 1, count: 32),
                                                       iv: Data(repeating: 2, count: 16)) + Data(count: LXStamper.stampSize)
            return LXMFPropagation.container(timestamp: world.now.timeIntervalSince1970, entries: [entry]).count
        }
        for cell in OffSizeCell.all { #expect(container(cell.packed) == cell.container, "\(cell.testDescription)") }
        // Reference's cut is Link.MDU − 112 = 319 (LXMessage.py:434); ReTiCA's is Link.mdu.
        #expect(container(191) <= Link.mdu - 112 && container(192) > Link.mdu - 112)
        #expect(container(303) <= Link.mdu && container(304) > Link.mdu)
        // The node's selection for a `/get` (PropagationNode.swift:96-105): it starts at 24 and adds
        // each stored entry (the container less its 16 B framing, stamp included) plus 16; served
        // while that stays within the cap. At the library's 1000 KB, 999,839 is served and 999,840
        // kept (the "bob's limit 1000 KB" cells run that code at the edge).
        func served(_ packed: Int, capKB: UInt64) -> Bool { 24 + (container(packed) - 16) + 16 <= Int(capKB) * 1000 }
        #expect(served(999_839, capKB: LXMFNode.deliveryTransferLimitKB) && !served(999_840, capKB: LXMFNode.deliveryTransferLimitKB))
        #expect(served(999_840, capKB: AppDeliveryLimit.kilobytes))
        // The split mailboxes: each message's stored entry s (stamp included) is 144 + 16·⌊(packed −
        // 16)/16⌋, read back from the real container `msgpack([float, [bin(s)]])` = 11 B + the bin
        // header + s; its response entry is s less the 32 B stamp behind its own bin header
        // (`SplitMailboxCell.entry`); `d` sits on the split where the cell says, and the whole
        // mailbox fits the app's pull cap (24 + Σ (s + 16), PropagationNode.swift:96-107), so it is
        // one response.
        func binHeader(_ n: Int) -> Int { n <= 0xFF ? 2 : n <= 0xFFFF ? 3 : 5 }
        for cell in SplitMailboxCell.all {
            var pulled = 24
            for packed in cell.messages {
                let stored = 144 + 16 * ((packed - 16) / 16)
                #expect(container(packed) == 11 + binHeader(stored) + stored, "\(cell.testDescription): \(packed) stored")
                let blob = stored - LXStamper.stampSize
                #expect(SplitMailboxCell.entry(packed) == blob + binHeader(blob), "\(cell.testDescription): \(packed)")
                pulled += stored + 16
            }
            #expect((cell.dataSize > LinkSession.maxEfficientSize) == (cell.segments > 1)
                        && (cell.dataSize - 1) / LinkSession.maxEfficientSize + 1 == cell.segments,
                    "\(cell.testDescription)")
            #expect(pulled <= Int(AppDeliveryLimit.kilobytes) * 1000, "\(cell.testDescription): served whole under the app's cap")
        }
        #expect(SplitMailboxCell.all.map(\.dataSize).contains(LinkSession.maxEfficientSize)
                    && SplitMailboxCell.all.map(\.dataSize).contains(LinkSession.maxEfficientSize + 1))
        // The node's per-sync limit, at its default and at the cells' configured 70 KB.
        #expect(LXMFPropagation.defaultPropagationSyncLimitKB * 1000 == 10_240_000)
        #expect(container(10_239_871) == 10_240_000 && container(10_239_872) == 10_240_016)
        #expect(container(69_871) <= 70 * 1000 && container(69_872) > 70 * 1000)
        // The PN per-transfer limit: no longer checked against a client's upload; the pair sits on
        // `limit × 1000` against the container.
        #expect(LXMFPropagation.defaultPropagationTransferLimitKB == 256)
        let transferBytes = LXMFPropagation.defaultPropagationTransferLimitKB * 1000
        #expect(container(255_871) <= transferBytes && container(255_872) > transferBytes)
        // The composer's notes count raw file bytes: the message packs 125 B more (plus the caption).
        for cell in ComposerNoteCell.all {
            let packed = ComposedMessage.message(caption: "", file: Data(count: cell.bytes), source: alice.identity,
                                                 destination: bob.address).packed.count
            #expect(packed - cell.bytes == 125, "\(cell.testDescription): packs \(packed)")
        }
        let serviceNode = LXMFServiceNode.State(identity: bob.identity,
                                                endpoint: .tcp(TCPEndpoint.State(host: "h", port: 1, reconnectOnDrop: false)))
        #expect(serviceNode.effectivePropagationSyncLimitKB == 10_240 && serviceNode.propagationTransferLimitKB == 256)
        // Parts and segments as the sender builds them (ResourceTransfer.swift:119-139, LinkSession.swift:1061-1088).
        func resource(_ data: Data) -> AppWireMethod {
            var segments: [Data] = []
            var offset = data.startIndex
            while offset < data.endIndex {
                let end = data.index(offset, offsetBy: LinkSession.maxEfficientSize, limitedBy: data.endIndex) ?? data.endIndex
                segments.append(Data(data[offset..<end]))
                offset = end
            }
            var parts = 0, updates = 0
            var compressed = false
            for (index, segment) in segments.enumerated() {
                let bz2 = Bzip2.compress(segment)
                let shrunk = (bz2?.count ?? .max) < segment.count
                if index == 0 { compressed = shrunk }
                let count = Resource.parts(stream: Resource.buildStream(data: shrunk ? bz2! : segment, prefix: Data(count: 4),
                                                                        sessionKey: Data(repeating: 3, count: 64)),
                                           sdu: LinkSession.resourceSDU).count
                parts += count
                // One hashmap update per further 74 map hashes (the advertisement carries the first).
                updates = max(updates, (max(0, count - Resource.hashmapMaxLen) + Resource.hashmapMaxLen - 1) / Resource.hashmapMaxLen)
            }
            return .resource(parts: parts, segments: segments.count, hashmapUpdates: updates, compressed: compressed)
        }
        #expect(Resource.hashmapMaxLen == 74 && LinkSession.resourceSDU == 464 && LinkSession.maxEfficientSize == 1_048_575)
        for cell in OnlineSizeCell.on(.hub) where !cell.refused && cell.random == nil {
            guard case .resource = cell.method else { continue }
            #expect(resource(message(cell.packed, cell.payload).packed) == cell.method, "\(cell.testDescription)")
        }
        // The compressed 74-part edge: each mixed cell's file sits mid-part, 150 random bytes either
        // way give the same part count (a randomized signature moves bz2's output by ~41 B).
        for cell in OnlineSizeCell.on(.hub) {
            guard let random = cell.random else { continue }
            func parts(_ r: Int) -> AppWireMethod {
                let file = ComposedMessage.mixed(random: r, fileSize: OnlineSizeCell.mixedFileSize, caption: "",
                                                 source: alice.identity, destination: bob.address).file
                return resource(ComposedMessage.message(caption: "bz2 r\(random) ", file: file, source: alice.identity,
                                                        destination: bob.address).packed)
            }
            #expect(parts(random) == cell.method && parts(random - 150) == cell.method && parts(random + 150) == cell.method,
                    "\(cell.testDescription): \(parts(random - 150)) \(parts(random)) \(parts(random + 150))")
            #expect(cell.message(from: alice, to: bob).packed == cell.packed, "\(cell.testDescription)")
        }
        for cell in OffSizeCell.all {
            guard let copy = cell.nodeCopy, case .resource = copy else { continue }
            #expect(resource(ComposedMessage.incompressible(cell.container)) == copy, "\(cell.testDescription)")
        }
        // The limits.
        #expect(AppDeliveryLimit.kilobytes == 65_536 && AppDeliveryLimit.bytes == 65_536_000)
        #expect(LXMFNode.deliveryTransferLimitKB * 1000 == 1_000_000)
        #expect(AttachmentSizeNote.deliveryLimitBytes == 1_000_000 && AttachmentSizeNote.nodeLimitBytes == 10_240_000)
        // The peer note sits on a node's default per-transfer limit, which it applies toward its
        // peers (reference LXMPeer.py:375; LXMRouter.py:68 `PROPAGATION_LIMIT` 256).
        #expect(AttachmentSizeNote.peerLimitBytes == LXMFPropagation.defaultPropagationTransferLimitKB * 1000)
        #expect(AttachmentSizeNote.nodeLimitBytes == LXMFPropagation.defaultPropagationSyncLimitKB * 1000)
        #expect((65_536_000 + LinkSession.maxEfficientSize - 1) / LinkSession.maxEfficientSize == 63)
        // The app's node: its limit (the `/get` cap too), and no stamp asked of its senders.
        let state = AppFeature.State(identity: Identity())
        #expect(state.node.client.deliveryTransferLimitKB == 65_536)
        #expect(state.node.client.deliveryStampCost == nil)
        await world.shutDown()
    }

    /// The matrix in this file's header is the parameter lists: every cell's row is in it.
    @Test func theMatrixInTheHeaderIsTheParameterLists() throws {
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        let rows = OnlineSizeCell.all.map(\.row) + ReferenceAppSizeCell.all.map(\.row) + AsleepSizeCell.all.map(\.row)
            + OffSizeCell.all.map(\.row) + SplitMailboxCell.all.map(\.row) + ComposerNoteCell.all.map(\.row)
        let missing = rows.filter { !source.contains("// " + $0) }
        #expect(missing.isEmpty, "rows missing from the header:\n\(missing.map { "// " + $0 }.joined(separator: "\n"))")
        let tableRows = source.split(separator: "\n").filter { $0.hasPrefix("// | ") }.count
        #expect(tableRows == rows.count, "the header has \(tableRows) rows, the lists \(rows.count)")
    }
}
