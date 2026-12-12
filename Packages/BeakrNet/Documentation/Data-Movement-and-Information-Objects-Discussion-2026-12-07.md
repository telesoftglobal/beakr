# Data movement and information objects — design discussion

December 7, 2026. Exploratory discussion; no protocol, schema or implementation is selected.

## Motivation and movement

Beakr may serve one person's devices and eventually remote devices. Direct delivery addresses an intended recipient; selective synchronization reconciles eligible changes under rules; publish and subscribe distributes selected topics; request and response retrieves specific information; and store and forward retains data until delivery becomes possible. These mechanisms can be composed. Authorization, confidentiality, acknowledgements and retention need explicit designs.

## Bundle Protocol

[Bundle Protocol version 7](https://www.rfc-editor.org/rfc/rfc9171.html) defines extensible bundles and a store-carry-forward overlay for challenged networks. Intermediate nodes can retain and forward bundles across intermittent connections. The protocol does not itself guarantee end-to-end delivery or specify one routing strategy. It does not by itself solve application-level synchronization, authorization policy or conflict resolution. Study interoperability, an adapter, or useful ideas before selecting an approach.

## Catalogued information

A saved post could have an identity and provenance (source URL, author, capture time), descriptive metadata, user notes and tags, relationships to collections and other items, content or attachments where available and appropriate, and workflow state. [Zotero's collections and tags](https://www.zotero.org/support/collections_and_tags) provide a useful reference for organizing items.

A possible design treats a mailbox as a view over richer stored objects. One item could appear in an inbox, collection and search result without implying separate independent copies. Identity, ownership, storage and synchronization semantics remain open. See [Context, Storage, and Synchronization Design](Context-Storage-and-Synchronization-Design.md); that document includes proposed capabilities that require implementation verification.

## Content formats and meaning

[MIME](https://www.rfc-editor.org/info/rfc2045/) remains relevant to email and offers concepts for identifying and packaging content and attachments. It does not by itself define a complete catalog, provenance or synchronization policy.

[ISO 20022's data dictionary](https://www.iso20022.org/understanding-data-dictionary) provides an example of structured, defined business concepts, types, components and constraints. Its approach suggests considering explicit semantics and versioning for important objects. No ISO 20022 compatibility or extension is claimed; investigate its rules and governance before choosing such a direction.

A possible separation is catalog record, content and media types, movement policy, and delivery mechanism. For example, a structured transaction-related item could include a PDF, with rules sending metadata and attachments to different authorized devices.

## Siri, privacy and safeguards

A potential future experience lets a person ask Siri to find selected, authorized Beakr content and see its source and notes. Apple's [App Intents and Spotlight integration](https://developer.apple.com/documentation/appintents/spotlight) can make app content available to system experiences; capabilities depend on the system and require testing. Remote queries additionally require authentication, authorization, explicit policy and offline handling. Locally available, deliberately selected content is a possible initial scope.

Consider safeguards in layers: network admission and permissions; recipient controls for unwanted content and participants; community administration and reporting with visible limits; optional content protections; and separate choices for synchronization, Spotlight indexing, Siri, summarization and external services. Apple's [Sensitive Content Analysis](https://developer.apple.com/documentation/sensitivecontentanalysis) has a specific scope and applicable terms; it is not a general detector of harmful or illegal activity. Automated filtering can miss content or classify it incorrectly. A service unable to see private content cannot automatically inspect all of it; recipient-side filtering cannot establish that a network contains no harmful material.

Compare two explicit trust models: a person's devices sharing a private catalog and a community sharing information. Identify who operates each network, what they can see or control, what recipients choose, and how reports are handled. No universal filtering policy or implementation is selected.

## Transaction history and provenance

A history could help explain where an item originated, how its content changed, whether it moved between devices, and which accesses or actions occurred. These are distinct histories. A transfer record can help answer whether an item arrived only when it distinguishes sending, receipt and durable storage and records the relevant acknowledgement. A user's note or the item's source may be more useful than movement history for explaining why it was saved.

An append-only log can record corrections as later events; cryptographic techniques may make some changes detectable. Such a record does not prove an event was true or complete. Offline devices, omitted events, inaccurate reports, lost keys and incomplete acknowledgements need explicit treatment. Define record custody, verification, access and recovery. Movement metadata itself can reveal sensitive relationships, and indefinite retention can conflict with deletion. Consider a protected, minimal history with explicit retention; choose tamper evidence or longer retention only for a stated purpose.

Explore a provenance and evidence layer before committing to a permanent ledger or blockchain. Follow one saved item: identify useful events, who can assert them, who can see them and for how long, and how an answer cites evidence and expresses uncertainty. This is a proposal, not an implemented capability.

## Formal movement events and distributed histories

The user favors exploring an ISO 20022 extension for data-movement events because it offers a formal approach to their meaning. [ISO 20022](https://www.iso20022.org/about-iso-20022) supplies a methodology and shared vocabulary for financial business concepts and messages; it does not require an underlying ledger. Investigate the applicable message-development, extension and registration rules before claiming a conformant extension or deciding whether the financial scope fits. An ISO-inspired Beakr vocabulary is a separate option, not equivalent to an official extension.

An initial vocabulary might distinguish transfer requested, transfer accepted, content received, content stored, and transfer failed or expired. Each event needs precise semantics, a version and identity, the asserting party, ordering or time information, and a relationship to the transfer and item. In particular, acceptance, receipt and durable storage are distinct claims whose evidence must be defined.

Hashgraph concerns distributed consensus and event ordering. [Hedera's whitepaper](https://hedera.com/wp-content/uploads/2025/12/hh_whitepaper.pdf) describes a sharding design in which groups handle portions of a ledger; the description alone does not establish current deployment. Separate per-node histories are another possibility and are not automatically shards or a shared consensus ledger. For example, a Mac could record a request, an iPhone record receipt and storage, and the Mac record an acknowledgement. Correlated, potentially signed records can be reconciled after reconnection, but do not automatically establish a common order, Byzantine fault tolerance or truth of claims. Determine where shared agreement is necessary before choosing a ledger or consensus system.

Trace one transfer through success, interruption, retry, duplication and an offline recipient to assess the evidence available and the value of stronger agreement.

## Open questions and next exploration

Decide how edits, conflicts and deletions propagate; what an acknowledgement promises; how metadata and content are protected; how permissions and revocation affect existing copies; and how versions and retention work. Use one concrete example, such as a Ripple-related post captured on iPhone and later found on Mac, to compare delivery and synchronization before selecting mechanisms. Keep live-network work separate from disposable experiments.
