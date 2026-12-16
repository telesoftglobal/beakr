# Network ownership, channels and witness service — discussion

December 15, 2026. Exploratory discussion; no service topology, authorization protocol, storage design or implementation has been selected. This note records the user's perspective and possible consequences for Beakr's private-area network.

## People, devices and responsibility

The user suggests that networks are created by a human or entity, that hosts and co-hosts operate activities within them, and that nodes participate. The network owner should be able to use the network from different devices. A private-area network is the immediate perspective, although the concept might evolve.

A useful distinction to explore is:

- **Network owner:** the person or organization responsible for the network, its overall rules and delegation. The owner is not inherently a particular machine.
- **Participant:** a person or entity that has a relationship with the network or a channel. A participant might use more than one device.
- **Node:** a device or application instance that acts for a participant or performs an authorized network function.
- **Host or co-host:** a role delegated for a defined scope. Hosting a channel activity, administering a channel and operating an authority service may have different permissions.

An owner could use a Mac, phone or another authorized device without changing who owns the network. Each device would need its own admission and credentials, associated with the owner's identity through a deliberately designed enrollment process. Adding, losing or revoking one device should not automatically erase ownership or authorize every other device. How owner identity, delegation, enrollment, device loss and recovery work remains open.

Owning a network is distinct from operating its authority service. The owner could authorize a node to run an authority function, and potentially authorize a different node later. Such a handoff needs defined authorization, continuity and recovery; this discussion does not establish that it works in the current app. A participant hosting a service or a channel need not automatically acquire network-owner powers.

## Channels, services and sessions

The user clarifies that the intended concept is probably a **network channel**, rather than a short-lived session. A channel could be a long-lived arrangement of permissions that enables authorized user devices to participate in services hosted by the network or by a node instance. Beakr already has a direction of multiple simultaneous channels within one network. A live session, such as a Spaces-style gathering, could be a temporary activity using a longer-lived channel; its host and co-host roles need not govern the whole network.

For example, a private family network might offer separate messages and photos channels. A participant could be authorized for one or both, while a selected node provides a service for one channel. The channel's permission relationship can persist while that service host or participant is offline. This is an illustration, not a proposed default policy or an assertion that those services are implemented.

The user asks whether the witness service could have its own channel, and whether every service might operate over its own set of channels. This is a promising direction to investigate: a service could use one or more separately authorized logical channels for requests, responses, events or data, according to its needs. A service, a channel and a transport are distinct concepts: a service defines useful operations; a channel can scope participation and communication; a transport moves messages. One service might need multiple channels, and whether channels can be shared by services is a design choice, not a settled rule.

The existing [Channel Model](Channel-Model.md) distinguishes Control, Data and Blackboard **kinds** from independently identified logical channels. It proposes network-scoped channels and notes that the current opt-in implementation and evidence are bounded to two peer-scoped Data channels. This discussion does not claim that an arbitrary service-channel framework, network-wide service hosting or concurrent participation is already implemented.

## Witness as an optional network service

A witness is a proposed independent record keeper for selected network authority state. For example, if the current authorized state is generation 4 and an authority device is restored from an older generation 2 backup, a witness that independently retains generation 4 could help identify the mismatch. A signature can authenticate a statement; it does not by itself prove the witness has the latest state or that every relevant event was recorded.

The user's direction is that a witness service could be inherent in the network's **available capabilities**, while the owner chooses whether to establish or enable it. That does not require every network to operate a witness, or mean that disabling one is equivalent to having the same recovery guarantees. The owner could potentially delegate operation, define who can inspect state, and decide what happens if the service is offline. The effects of disabling it, changing operators or losing its records require explicit policy.

The user also wonders whether an inherent network service should be available to all visible nodes. It is useful to separate these questions:

1. **Discovery:** which nodes may learn that the service exists or find a service instance?
2. **Authorization:** which participants or nodes may query it, submit updates or administer it?
3. **Reachability:** which authorized nodes can contact an instance at a particular moment?
4. **Hosting:** which nodes are allowed and equipped to operate an instance?
5. **State agreement:** if multiple instances exist, how do they establish which state is current and handle conflict?

Making a capability discoverable to all visible nodes does not require giving every node administrative access, revealing sensitive network metadata, or making every device host the service. Conversely, access to a service cannot be assumed merely because a device is visible. The meaning of visibility, the intended private-network privacy boundary, and whether even discovery should be limited to authorized members remain open.

## How decentralized could the witness be?

Several arrangements are possible. They have different availability, custody and trust properties; none is selected here.

| Arrangement | Potential benefit | Question to resolve |
| --- | --- | --- |
| One owner-selected witness instance | Simple to understand and administer. | It may be unavailable or lost; where is its independent recovery evidence held? |
| Multiple authorized replicas of one witness service | More nodes may be able to reach a copy. | How do replicas authenticate updates, resolve conflicts and distinguish current state from stale copies? |
| Several independently administered witnesses | Independent observations might help reveal disagreement. | How many must agree, who chooses them, and what happens when they disagree or are offline? |
| No witness enabled | Avoids requiring that service for a network that does not choose it. | What recovery and rollback limitations should the owner understand? |

Copying the same witness database to every visible device does not automatically make it independent or current. Devices may be offline, restore old snapshots, disagree, be lost, or be controlled by the same person or failure domain. Multiple signed copies do not by themselves establish a common latest state or a consensus protocol. An independently retained checkpoint may help detect a rollback only if its provenance and freshness can themselves be established. Privacy also matters: replication can disclose network membership, device relationships or administrative history to more nodes.

The existing witness work is disposable experimentation: signed identity and transition models, a local transactional fixture, and simulated checkpoints and challenge epochs. It does not establish a deployed, independently administered witness, trusted time, rollback-resistant storage or a production recovery procedure. The working VM and the inert launch-only host do not establish the provisioned Keychain behavior needed for a separate experiment. No live XYZ network is enrolled in a witness by this discussion.

## Questions for the next design conversation

- Which network-wide decisions belong exclusively to the owner, and which may be delegated to channel administrators or service operators?
- What is the relationship among a person, their authorized devices, and a node acting as a service host? How are a lost device and an unavailable owner handled?
- Is a channel primarily a persistent permission boundary, a communication path, a shared context, or a composition of these? Which properties persist when all nodes are offline?
- Does a service declare its required channels and permissions, and can it operate across several channels? Which services need separate channels, and which can safely share one?
- How are network membership, authority and service discovery bootstrapped before the channels that depend on them are available? Avoid requiring the witness channel to verify the only authority needed to discover that same channel.
- Who may discover and use a witness, who operates it, and what information is exposed? What behavior is acceptable when it is disabled, unreachable, stale or in disagreement with another witness?
- How are witness enrollment, independent custody, recovery, revocation, request authentication and protection against rollback established without making a private-area network depend on an always-online central service?

Work through one small example—an owner using two devices, a long-lived channel with a delegated service host, and an optional witness—before choosing wire formats or storage. Trace initial enrollment, normal offline use, a host handoff, a lost owner device and restoration from an older backup. Keep those explorations separate from live authority and Keychain data.
