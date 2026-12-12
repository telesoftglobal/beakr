# Beakr Product Goals

_Working product direction, October 24, 2026._

## Standards, research and practical outcomes — December 7, 2026

Beakr is exploratory: seek novel approaches and problems while maintaining a path to a practical, working system. Begin with a concrete need and observed constraints, then examine relevant standards, research and implementations: their assumptions, applicable ideas, and the questions specific to Beakr. A standard may provide useful terminology or mechanisms without requiring adoption of the whole protocol.

Separate what a cited source establishes and its assumptions from proposals for Beakr and behavior demonstrated by the implementation and tests. Explore hypotheses with bounded, disposable fixtures and explicit success and failure criteria before depending on them in a live network. Keep a stable, understandable and recoverable core while investigating future transports, routing and delivery against explicit interfaces. Consult primary standards and papers when useful, explain the tradeoffs, and decide whether an experiment's potential benefit justifies its complexity.

## VM management interface observations — December 7, 2026

UTM, UTM Remote, VMware and VirtualBox are possible design references for Beakr's network configuration and operation, not selected designs or implementation requirements. UTM uses Apple's Virtualization framework for macOS guests on Apple silicon; Oracle describes macOS guest support as experimental. The working UTM installations are useful experience, but do not establish provisioning or identity behavior. See [UTM macOS guest documentation](https://docs.getutm.app/guest-support/macos/), [UTM Remote](https://docs.getutm.app/remote/), and [Oracle's VirtualBox guide](https://docs.oracle.com/en/virtualization/virtualbox/7.2/user/EN-VBOX-7-2-USER.pdf).

Possible interface lessons to explore:

- Provide a recognizable network inventory with names, roles and meaningful current status, with details available separately.
- Distinguish configuration, such as authority, membership and permissions, from current connectivity and participation.
- Make clear where an authority runs, which device is being used, and whether authority management is local or remote.
- Distinguish joining, participating, hosting, renewing access and leaving; make consequential actions and their effects clear.
- Offer a concise overview, with diagnostics explaining connectivity, authority health and credential validity when needed.

A network can involve multiple people, devices, roles and permissions. The interface should not imply that every participant controls it, or that an offline device means the network has stopped. These are exploratory observations, not claims about current behavior. Review actual screens and map their concepts to Beakr's architecture before proposing UI changes.

## Product direction and future extensibility — November 25, 2026

The continuing goal is to retrieve useful Internet information, such as information about the Ripple public network, preserve it in user-controlled data stores, and share selected information among the person's networked Apple devices. BeakrNet is a permissioned foundation for that goal. The project is exploratory and also a learning experience; the immediate priority remains completing and stabilizing the current implementation before undertaking protocol-selection or package-reorganization work.

The user is interested in a future choice of network communication model when creating a network, with implementations that can be developed and reused as separate packages. Settings or a diagnostic tool might later assist with selection. A diagnostic recommendation should identify its observations and limitations; hardware discovery, a recommendation or installation of a package does not establish identity, trust, authorization or actual reachability. Meshtastic-style radio mesh and standards-compatible Bundle Protocol are examples for future exploration, not implemented or selected profiles. Protocols, routing, delivery behavior, link adapters and external gateways can occupy different layers and need not be mutually exclusive alternatives.

The term **personal network** describes the present interest in a network serving a person and their devices without assuming that devices must always be physically nearby. Whether Beakr will ultimately be described more narrowly as a personal area network or more broadly is open; Internet sources, remote devices and intermittent links remain possible.

### Accessible baseline and optional extended service — December 1, 2026

The user agrees with an exploratory product direction in which everyone can use
Beakr's features without charge, while a recurring charge might apply to
extended capacity or services that provide ongoing value or incur ongoing cost.
The product remains exploratory; this is not an approved pricing schedule,
entitlement implementation or release commitment.

R1.1 is intended to operate with one or more logical Data channels within a
network. A single-channel arrangement can use the same R1.1 channel model; a
separate protocol or an explicit user-facing mode selector is not yet decided.
Channels within a network are distinct from simultaneous participation in
multiple networks. A possible baseline is a fully functional network with
multiple channels, saved configurations for other networks, and the ability to
switch between them. A possible paid extension is participation in multiple
networks at once, or optional hosted rendezvous, relay or managed-availability
services if such services are developed. The number of free concurrent networks,
trials and other terms remain open, as does whether a concurrency limit is a good
measure of customer value or cost.

The user values easy reconfiguration and a useful baseline when paid capacity
is not active. A proposed subscription-expiry experience preserves access to
the person's data, identities and saved network configurations, explains any
capacity change, and lets the person choose an active network and switch among
saved networks. Re-enabling extended capacity should be straightforward.
Offline operation, temporary uncertainty about entitlement, limits across
devices and any hosted-service dependencies need explicit, user-respecting
policies. This is a design goal, not established behavior.

The user clarified that R1.0 backward compatibility is not required for R1.1.
The November 18 comparison peer is not verified as the accepted R1 build, whose
recorded source manifest has not been located. Preserve the existing R1
acceptance and its evidence limitations; this change in release direction does
not retroactively alter that record.

An eventual App Store subscription would need to follow Apple's applicable
[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
and [subscription requirements](https://developer.apple.com/app-store/subscriptions/),
including ongoing value and availability across the subscriber's devices.
Payment methods and regional rules require review when an offering is defined.

### Possible future licensing

Commercialization is undecided. The December 1 direction above refines the earlier idea of a no-charge edition for one network instance and paid additional instances or protocol options. These remain questions for future exploration, not approved product restrictions, licensing architecture or authorization to implement one. Open questions include:

- Whether a limit counts networks created, joined, stored, or simultaneously active, and whether joining another person's network should count.
- Whether an entitlement belongs to a person, device, network or organization, and how it applies across the person's Apple devices.
- Whether protocol options are included, separately licensed, or unavailable because of hardware or platform capability.
- What happens to existing networks and the user's stored information when an entitlement changes, expires or is unavailable, including offline use and continued data access.
- How any future licensing would operate without conflating it with network membership, identity, trust, node capability or permission to exchange particular information.

Keep network identity, installed protocol capability and any future product entitlement conceptually distinct. The present discussion does not select payment infrastructure, a license service, enforcement mechanism or dependency on a commercial service.

## Current development priority — November 20, 2026

The user's immediate goal is a robust, permissioned network foundation; information retrieval, rules, AI and other applications are later goals. Monitoring, administration and gateways can support the network itself. Small application workflows may validate network contracts without changing this priority. The earlier product vision below remains long-term direction, not the current implementation sequence.

Favor work that clarifies or validates identity, trust, addressing, channel semantics, delivery, recovery, interoperability and operational behavior under realistic conditions. See [core priorities and robustness inventory](Next-Milestones.md#cross-cutting-network-robustness--november-20-2026).

## Product vision

Beakr is a personal information retrieval and analysis system. It gathers information, preserves it in user-controlled data stores, applies rules, and uses AI to help people understand and manage that information across their Apple devices without requiring a web application.

The project began with gathering Ripple network information for human and machine analysis. Relevant information already exists on the Internet, including Ripple software versions, performance information, and other operational material. Beakr should allow rules to retrieve selected pieces of this information and deliver useful results directly to devices such as an iPhone or Apple Watch. The person should receive the finding rather than needing to visit and operate a website.

Beakr remains exploratory and is driven by personal interests. Its novel direction is the integration of AI with user-controlled information, native Apple applications, rules, and local data stores.

## Emerging product model

- **Sources and gateways** gather information, initially including Ripple network information.
- **Data stores** preserve personal information under the user's control.
- **Rules** determine what is collected, transformed, retained, routed, or surfaced.
- **AI analysis** retrieves, summarizes, correlates, and explains that information.
- **BeakrNet** connects the person's devices and controls trusted membership.
- **Contexts and mailboxes** provide organization, history, and movement of information.
- **Native Apple interfaces** replace the usual browser-based administration console.

Most sophisticated information systems eventually direct the person to a website exposing the vendor's administrative model. Beakr should instead make configuration, authority, retrieval, and analysis feel like ordinary personal-device activities.

Networks are part of Beakr's trusted information fabric, not its primary subject. Once stable, network machinery need not remain prominent on the app root page. The person's information, rules, gateways, analyses, and data stores should become the principal objects.

“Personal Information Retrieval and Analysis system” is an appropriate working description without prematurely defining Beakr as a VPN, messaging client, database, or AI assistant.

## Core personal-network services — November 20, 2026

Concurrent messaging across networks, connection monitoring, remote node administration, service hosting and gateways are potential core capabilities of the personal network, independent of any specific information source. The user raised owner/creator, host, co-host and participant roles, including the need to support people without an always-on Mac. These are design goals and questions, not claims of implementation or authorization to begin work. See [multi-network planning](BeakrNet-Multi-Network-Planning-and-Discussion.md#concurrent-participation-discussion--november-20-2026) and [node and service principles](Node-Identity-Routing-and-Relay-Principles-2026-10-30.md#personal-network-services-discussion--november-20-2026).

A proposed sequence is: define node, membership, authority, service and channel boundaries; design logical channels alongside independently managed concurrent network participation; develop a bounded channel exchange and a service and health view; design permissioned remote inspection before scoped mutation; and use a real source to define one gateway's end-to-end operation. Control, Data and Blackboard are communications foundations independent of those services; application-facing dynamic logical channels remain design and integration work. See the [channel model](Channel-Model.md#channel-kinds-and-dynamic-logical-channels--november-20-2026). Service hosting and co-host continuity should be designed around a concrete need rather than assuming any particular device is always available. The ordering is a recommendation, not an approved schedule or dependency requiring completion of a general service or channel framework first.

## Exploratory narrow-band mesh direction

Another area of interest is genuine mesh networking over very slow, narrow-bandwidth radio systems. Material published by the YouTube account DataSlayer may provide useful examples. How this work should relate to Beakr or Apple devices has not yet been determined.

The unifying goal is broader than networking:

> Collect useful information wherever it exists, move it through constrained or intermittent paths, preserve it locally, and present only the relevant result on the person's Apple devices.

A narrow-band radio mesh introduces constraints that differ substantially from BeakrNet's current responsive LAN operation:

- connections may be intermittent;
- messages must be very small;
- delivery may take minutes or hours;
- nodes may need to store and forward data;
- duplicate delivery may be normal;
- acknowledgement and retry must be economical;
- priority, expiry, and compression become important; and
- rich synchronization may be impossible.

This resembles delay-tolerant messaging more than conventional LAN connectivity.

## Possible architectural relationship

The likely connection to Apple devices is a gateway: a Mac, an iPhone accessory, a Raspberry Pi, or dedicated radio hardware that participates in the radio mesh and translates selected radio messages into Beakr information objects. Beakr rules could then determine what deserves delivery to an iPhone or Apple Watch.

```text
Information sources
        ↓
Rules and analysis
        ↓
Beakr information objects
        ↓
Delivery channels
   ├── BeakrNet/LAN
   ├── Apple device synchronization
   └── Narrow-band radio gateway
```

This suggests the following long-term separation of responsibilities:

- **BeakrNet** manages trusted Apple-device membership and normal local transport.
- **Channels** describe ways information can arrive or leave.
- **Gateways** adapt external systems, including Ripple and radio meshes.
- **Rules** decide what crosses those boundaries.
- **Data stores** retain the complete material.
- **AI** turns retained material into compact, useful observations.

Radio-specific behavior is not part of Release 1. Existing concepts such as gateways, channels, queued delivery, contexts, and rules should nevertheless avoid assuming continuous, high-bandwidth connectivity. This preserves a natural place for constrained transports later without forcing BeakrNet itself to become a radio-mesh protocol.

The DataSlayer material may later serve as a design case study: select one realistic narrow-band workflow and test whether Beakr's information, queueing, priority, and gateway models can represent it cleanly.

## Architectural guardrails from constrained networking

Radio does not need implementation now, but it is a useful architectural pressure test. Current models should avoid assumptions that would later be expensive to remove:

- a device is continuously reachable;
- delivery is immediate or ordered;
- every participant has equal bandwidth;
- messages can be arbitrarily large;
- acknowledgements are inexpensive;
- one transport determines identity or authority;
- network membership automatically grants access to all information; or
- transport encryption alone determines data permissions.

The important separation is:

> Network membership establishes who may participate; data permissions establish what each participant may receive, retain, transform, or forward.

That distinction matters within today's Mac and iPhone networks and becomes essential with gateways or radio nodes. A future radio gateway might be trusted to forward a small alert without being permitted to access the underlying datastore or complete analysis.

Radio remains out of scope, while continuing to influence durable boundaries among:

- identity and network membership;
- roles and authority;
- datastore permissions;
- object-level access;
- gateway capabilities;
- message priority and expiry;
- transport-independent object identity; and
- delivery acknowledgement versus information processing.

Keeping these boundaries explicit should allow BeakrNet to serve today's Apple devices without closing off constrained transports later.

## Future direction: dynamic information connections between peers

_Recorded November 9, 2026, following discussion. Product direction only; no implementation or live testing authorized._

A peer subscription could deliver changing information over time: “tell me whenever readiness changes” or “send this permitted measurement periodically.” It could carry restricted query results, selected events or continuous samples. The current Shared Status service performs one request → one snapshot; it does not implement subscriptions or streaming.

A restricted query could be evaluated on the responding device and return only its permitted answer, leaving underlying records local. A subscription could deliver changes to that answer. The answer itself still reveals information and requires authorization; this is not a claim of cryptographic zero knowledge.

This would be an application-level relationship that could reuse existing authenticated transport, without necessarily requiring a separate socket or a new transport protocol. Existing Blackboard replication should be assessed for reuse when the purpose is keeping shared state synchronized.

Keep three responsibilities distinct:

- **Saved permission:** which specific operations and information a peer may subscribe to. Permission for one query does not automatically permit status snapshots, underlying records or arbitrary queries.
- **Active subscription:** what the peer is currently receiving, subject to current authentication, membership and service authorization.
- **Delivery rules:** frequency, buffering, expiry and behavior after disconnection.

Withdrawal must stop future disclosure; information already delivered cannot be recalled. Reconnection requires fresh authorization checks and explicit rules for resuming, sending the latest value or replaying missed events. Slow receivers require bounded buffering and a defined policy for reducing, dropping or pausing updates.

This direction fits Beakr's separation of trusted membership from information permissions and its support for intermittent connectivity. It is a candidate for a future bounded service, not a requirement to expand the current Shared Status permission-lifetime work. It does not authorize background networking, automatic grants, general Actor delegation, AI interpretation or simultaneous multi-network participation.

## Permission lifetime as a foundation for future services

_Recorded November 9, 2026, from the subsequent design discussion. These are recommendations and compatibility goals, not implemented behavior or approval to begin implementation._

### Proposed next bounded change

Separate saved sharing intent from transient runtime capabilities for the existing read-only Shared Status service. Preserve explicit sharing across ordinary disconnects, backgrounding and reconnection, while checking current authentication, membership and permission before every disclosure. Allow withdrawal while the peer is offline.

The recommended credential policy preserves sharing through certificate renewal using the same credential and node key, but requires a new grant after credential replacement or re-enrollment. Storage failures must fail closed. The proposed recovery guard would preserve sharing through clean restarts but require reconfirmation after an unclean shutdown; this tradeoff still needs agreement before coding.

After the policy is settled and implementation is authorized, the bounded phase would cover the profile-scoped permission store, runtime/UI integration, focused fixture tests and builds. Live Shortcuts testing remains a separate subsequent phase. The detailed parked case is in [Shared Status Shortcuts](Shared-Status-Shortcuts-2026-11-08.md#parked-connection-scoped-permission-conflicts-with-shortcuts).

### State-machine compatibility

Saved intent and runtime availability should be separate state dimensions. A small state machine can govern Shared Status permission lifetime using the existing lifecycle owners; a broader application state-machine refactor is not a prerequisite.

| Event | Permission state | Runtime behavior |
| --- | --- | --- |
| Enable successfully saved | Allowed | May serve after current authorization checks |
| Peer disconnects | Allowed | Invalidate capability and cancel pending work |
| Peer reconnects | Allowed | Revalidate before creating a fresh capability |
| User withdraws | Off in memory; persistence pending | Block disclosure immediately |
| Withdrawal save fails | Recovery required | Remain blocked; do not silently restore permission |
| Verified revocation | Invalidated; durable reconciliation required | Block and require a new explicit grant |

The coordinator serializes events, performs persistence effects and feeds success or failure back into the state machine. Revision checks prevent late saves, reconnects or sampling completions from restoring withdrawn access. Immediate blocking and durable completion are distinct; recovery behavior must account for interrupted or failed writes.

### Real-time performance monitoring compatibility

The same separation can support a future monitoring service:

- **Saved permission:** which measurements a peer may receive.
- **Active monitoring:** whether an authorized subscription is currently running.
- **Availability:** whether the peer and its measurements are currently reachable and fresh.

Disconnection stops delivery without erasing permission. Reconnection revalidates access, and withdrawal stops further disclosure. Missing or stale measurements must remain distinguishable from zero.

Monitoring additionally needs defined sampling rates, timestamps, bounded buffering, slow-receiver handling and limits on monitoring overhead. These are future service requirements. The proposed permission-lifetime change does not itself implement streaming or provide real-time timing guarantees.

### Remote configuration compatibility

For convenience, a person may want to configure an Apple Watch or iPad from a Mac. This fits the same separation of saved permission, authenticated identity and current availability.

The target device remains authoritative: the Mac requests a specific configuration change, and the target validates permission, applies it and reports the result. Network membership or permission to read status does not automatically authorize configuration changes.

Mutating configuration operations additionally require:

- Permission for specific settings or operations.
- Validation and an expected configuration revision to prevent overwriting newer changes.
- Safe retries that cannot apply a change twice.
- A clear distinction between request acceptance and successful application of the setting.
- Local confirmation for sensitive changes where appropriate.

A state machine can represent these steps, disconnection and uncertain outcomes. Apple Watch connectivity and execution limits require their own transport and lifecycle design. Remote configuration remains a future goal; the current proposed increment stays restricted to read-only status permission lifetime.

### November 9 implementation progress

After the discussion above, the user authorized the bounded Shared Status permission-lifetime implementation, including the interrupted-session recovery tradeoff. It is now implemented and fixture-tested, with offline withdrawal, credential/authority pinning, and separate saved permission and runtime capability lifetimes. See [current contract and exact validation scope](Shared-Status-Shortcuts-2026-11-08.md#november-9-persistent-permission-lifetime-implemented). Authorized live Shortcuts success is now demonstrated within the bounded evidence recorded in that contract; restart/network-switch retention and offline enablement are user-confirmed. The closeout withdrawal/submission ordering concern was reproduced and corrected with an explicit serialized response commitment boundary; committed responses may remain in flight after withdrawal. See the current contract for evidence and acceptance recommendation. The earlier discussion records the decision sequence; monitoring, subscriptions and remote configuration remain future goals.


### November 9 live permission-lifetime result

The bounded Mac/physical-iPhone Shortcuts check is complete: default denial, explicit sharing, successful authorized snapshot after phone background/runtime stop/reconnect, then user-confirmed offline withdrawal followed by verified denial. This supersedes earlier pending/unproven live-success statements. See [the full sequence and evidence limits](Shared-Status-Shortcuts-2026-11-08.md#november-9--bounded-permission-lifetime-live-check-complete). Restart/crash recovery, save failures and identity changes retain their separate fixture-only evidence; no broader live certification or new feature scope is implied. R1 remains accepted.


### November 9 — foreground subscription design reviewed

The accepted permission-lifetime increment is complete. A [bounded foreground status subscription design](Shared-Status-Subscription-Design-2026-11-09.md) now proposes separate monitoring permission, explicit Start/Stop, a 30-second renewable lease, fixed two-second sampling, one unacknowledged sample and no automatic restart after disconnect. It reuses the existing snapshot, authentication and serialized sample-commitment boundary; it does not implement performance metrics or background networking. This is a documented proposal only. Implementation requires a separate phase.


### November 9 — bounded monitoring implemented

The subsequently authorized foreground status subscription is now implemented with separate monitoring permission, explicit Start/Stop, fixed cadence/lease/backpressure limits and runtime-scoped state. Nineteen monitoring fixture cases plus twelve relevant existing regression cases pass; Mac/iPhone builds pass. Live monitoring and visual UI acceptance remain pending. See [the implementation and exact evidence](Shared-Status-Subscription-Design-2026-11-09.md#november-9--foreground-subscription-implemented-1648-est). This implements periodic delivery of the existing restricted snapshot, not performance metrics, durable streaming history, background execution, remote configuration or arbitrary query proofs. Earlier proposal-only wording is historical.
