# Witness Host-to-Co-Host handoff — worked example

December 15, 2026. This is a design exercise, not implemented behavior or a selected wire format. It applies the direction recorded in [Network ownership, channels and witness service](Network-Ownership-Channels-and-Witness-Discussion-2026-12-15.md): the owner can require the Witness Service; Hosts and Co-Hosts accept its functions and local storage; ordinary participants have no witness obligation. Delivery uses Beakr messaging between authorized nodes without depending on a cloud store.

## The example

A network owner enables the required Witness Service. Host **H** holds three verified Witness Objects, **A**, **B** and **C**, in its local message storage. The owner assigns node **K** as a new Co-Host, and K accepts the role and its witness responsibilities. The owner may be using a different authorized device; ownership is not tied to H or K.

For this illustration, assume H can identify the objects it must forward, H and K can authenticate and authorize one another for the service, and a successful receipt means K has verified and durably retained an object. These are proposed conditions to design and test, not claims about existing application behavior.

| Step | Host H | New Co-Host K | Meaning |
| --- | --- | --- | --- |
| 1. Assignment | Receives or learns of the owner's authorized assignment. | Accepts the Co-Host and witness responsibilities. | K is **setup in progress**; it is not yet ready to perform responsibilities requiring the witness. |
| 2. Initial set | Identifies A, B and C as the initial set and sends them as ordinary service messages using the shared messaging path. | Checks that each message is for this network and authorized recipient, verifies the contained object, and stores it locally. | A message's arrival alone is not proof of verified local retention. |
| 3. Receipts | Tracks which objects K has confirmed and retains outstanding work for later delivery. | Sends a receipt for each successfully verified and retained object. | A receipt identifies the object and its handoff; it means more than transport acceptance. |
| 4. New activity | If object **D** is created while setup is underway, queues D for K as well. | Receives, verifies, retains and acknowledges D. | The handoff needs an explicit boundary so objects created during transfer are not overlooked. |
| 5. Readiness | Checks the agreed initial set and subsequent objects through the chosen boundary, with receipts or equivalent evidence. | Confirms its retained view matches that agreed boundary and reports any gaps or conflicts. | Once policy's readiness conditions are met, K may perform Co-Host responsibilities. |

A practical candidate for the boundary is a handoff manifest listing the stable object IDs in scope, followed by an explicit completion marker for a defined point in H's local history. H also queues subsequent objects for K. The manifest and marker could themselves be service messages. Their encoding, authentication, ordering, storage and exact readiness rule remain open; a listing reflects what H knows, not proof that no other or newer object exists. If an object is intentionally excluded because of retention policy, the policy must define what evidence lets K evaluate the resulting state.

## Interruptions and repeated delivery

Suppose H sends A and B and K confirms A, then the connection drops before H receives B's receipt. H keeps B and C outstanding. When the nodes reconnect, H may send B again. K recognizes the same verified object ID and content, does not add a second logical object, and returns a receipt again. It then receives C and any D queued during setup. If K had stored B but crashed before sending its receipt, the same retry works after K restarts, provided the retained object and its identity survived the restart.

If a reused object ID arrives with different content, K reports a conflict rather than treating it as an ordinary duplicate. A receipt should only be sent after the agreed verification and durable-storage condition succeeds. If storage is full, verification fails, or the connection is lost before confirmation, the object remains outstanding and K stays in setup. Transport-level delivery acknowledgment alone must not be assumed to mean that the Witness Object was verified and retained.

If H is unavailable or lacks an object, it cannot forward that object. An authorized existing Co-Host might assist if the network policy permits; otherwise the handoff remains incomplete and the missing information is visible. If the assignment is revoked during setup, further delivery and activation must follow revocation policy. If the available hosts all restored the same older backup, their agreement does not reveal missing newer objects.

## Fit with current code

- `DataMessage` in `Sources/BeakrNetData/DataProtocol.swift` provides versioned message kinds, named operations, correlation IDs, optional idempotency keys and deadlines, and a bounded body. These are possible building blocks for service messages; they do not define Witness Objects or MIME attachments.
- `ContextChannelRecord` and `ContextChannelStore` in `Sources/BeakrNetData/ContextChannelStore.swift` retain received data with network, source, channel and message identifiers and a receive time. The store has bounded capacity and distinguishes existing records from conflicting ones. Its route owner is responsible for peer authentication and channel authorization. Its current local snapshot is not evidence of a cross-platform mail store, object-level handoff, or all the persistence guarantees this scenario would need.
- `SessionDeliveryDriver` and related core types have delivery acknowledgments. Their exact meaning and persistence must be evaluated before reusing them for a receipt that means **verified and durably retained**; the two meanings are not interchangeable by assumption.

A MIME label could help identify a Witness Object if the chosen message store can inspect or index it efficiently. The representation and store behavior are not yet selected. Platform-native storage can differ while messages and object verification follow a common cross-platform contract.

## Decisions and a small test

Before implementing the handoff, decide who can authorize a Co-Host and send or receive each object; how a stable object ID relates to message IDs; which objects belong to the initial set; how the setup boundary and concurrent new objects are recorded; what a verified durable receipt means; and what happens on retention limits, conflict, revocation and loss of H. Decide whether an existing Co-Host may assist and what K is allowed to do before readiness. Keep reported timestamps as context rather than proof of ordering or completeness.

A first disposable test could use generated identities and temporary storage: deliver A, interrupt after K stores B but before H receives B's receipt, restart K, retry B, deliver C and D, and verify one logical copy of each and readiness only after the agreed conditions. Separate cases should reject an unauthorized sender or wrong network, surface a conflicting object ID, and leave setup incomplete when an object cannot be retained. This tests the messaging contract without touching the live network or selecting a witness database.

## Proposed readiness and receipt contract — December 16

The following is a starting proposal for discussion and a disposable test. It does not select a database, MIME format, signature scheme or production protocol.

### One defined boundary

1. The network owner authorizes K's assignment. K accepts the required Witness Service responsibilities; its state is **setup in progress**. H checks that the assignment remains valid before sending witness information.
2. H selects a **handoff boundary** in its own retained, verified history and creates an authenticated handoff description identifying the network, H, K, assignment, handoff instance, boundary, and the required object IDs and content digests through that boundary. Its selection follows the network's eventual retention and recovery policy; for this example, A, B and C are required. The description is delivered using ordinary service messages.
3. H establishes a recoverable delivery obligation for K before or consistently with establishing the boundary: every applicable object created after it, including D, is queued for K. The boundary and obligation must survive an interruption without a window in which an object can be missed. The precise implementation is open and must be tested; timestamps or message arrival order cannot establish this guarantee.
4. K verifies the assignment, description, object identity, integrity and applicable authorization, retains each required object, and rebuilds the witness working view required by policy. K remains in setup if an object is missing, invalid, conflicting, outside capacity, or its retained state is uncertain.
5. K sends an authenticated **boundary-ready receipt** naming the assignment and handoff, the boundary and the digest of the handoff description. It asserts that every required object in that description is verified and retained and that the required local working view is ready. H validates that receipt against the active assignment and its handoff record. K may then assume the responsibilities policy permits; H records the receipt so it can distinguish completion from a lost response. How K and H communicate activation, and which responsibilities require H's confirmation, remains a policy decision.

Readiness covers the specified boundary, not all future events or proof of the globally newest state. D and later objects use the established outstanding-delivery obligation even if they arrive after K becomes ready. Whether a network additionally requires K to be caught up to a later boundary or continuously reachable before particular authority operations is a separate policy decision. If that policy requires D before activation, H can issue a new boundary and K acknowledges that boundary instead; a stream of new objects must not silently move the original boundary.

### What an object receipt means

For each object, K can send an authenticated service receipt containing the network, assignment and handoff identifiers, K's identity, the stable object ID and content digest. The proposed meaning is: **K verified the object and its authorization for this context and retained the exact object in local storage using the agreed persistence contract**. The receipt is about that object, not readiness for the entire handoff. A matching retained object may produce another receipt after a retry; the same ID with different content is a conflict, not a duplicate.

The persistence contract must say which interruptions it covers. At minimum, the disposable test should close and reopen K's store and recover both the object and its identity after a process restart. That test alone does not establish survival of power loss, storage failure, rollback or deletion; those guarantees require their own storage contract and evidence. K must not issue a positive receipt if a write fails or its outcome is uncertain. H retains or can reconstruct its outstanding obligations across restart and only clears one after validating the matching receipt. Loss of a receipt causes a safe retry, not a second logical object.

A transport acknowledgment and an object receipt answer different questions. The existing `DeliveryAcknowledgement` names a network, session and message; the session driver also offers an `acknowledgeAfterCommit` hook. Neither fact alone establishes the proposed object verification and retention semantics. Assess whether the shared messaging path can carry and persist the required service receipt and retry state before adding new machinery.

### Recheck and failure behavior

The assignment and relevant permissions must still be valid when K becomes ready. Revocation, conflicting objects, an invalid handoff description or missing required objects stops readiness and is reported. An authorized alternative Co-Host may supply missing objects only if policy allows; the receiver still checks the same object identities, contents and authorization. H's manifest describes H's selected known history and is not independent proof of completeness or freshness. Detecting and resolving conflicting or universally stale histories remains a separate problem.

A focused test should cover a boundary containing A, B and C; D created immediately after it; a lost B receipt; K restarting after storing B; and H restarting while D is outstanding. Verify the boundary does not move, K becomes ready only after its stated conditions, D remains owed until confirmed, and retries produce one logical object. Also test an object arriving at the boundary/obligation transition, revocation before readiness, mismatched content under an existing ID, and an uncertain storage result. Test any stronger power-loss promise separately.

## Initial storage experiment

A focused disposable test, `WitnessHandoffStorageExplorationTests`, exercises the existing context channel store with a synthetic object body and generated network, node and message identifiers. After a successful write, it retires and reopens the store to model a lost receipt and retry: repeating the same scoped message ID and body is recognized as already present, while changing the body under that ID reports a conflict. Sending the same body under a new message ID inserts another record. Thus current message-level duplicate detection alone does not establish object-level deduplication across new messages or different senders; the eventual handoff needs a stable object identity and validation appropriate to that purpose.

This is a storage-only experiment. It does not exercise actual message transport, cryptographic identity or object verification, a real receipt, process termination, a durable Host outbox, assignment or readiness. Reopening a store in one process is narrower than a process-restart or power-loss test. The full handoff and interruption scenario above remains to be implemented and evaluated.

A second fixture creates an ephemeral signing key and signs synthetic object bytes containing a generated network and object identifier. It passes those bytes through the existing Data message encoder and decoder, stores the result, reopens the store and verifies the signature. The test also checks that a different public key and altered bytes fail signature verification. Its array-based encoding and fixed operation are test-only examples, not a selected Witness Object format. The test calls the codec directly; it does not send over a network, establish authorization or enforce network binding, issue receipts, or test process termination.

A further test-only receiver fixture checks an assumed authorized sender and verifies signed claims and network scope before calling the existing channel store. It rejects another sender, a different signed network, another signing key and modified claims, leaving the store empty. For an accepted object it creates a synthetic receipt after the store reports success; after retiring and reopening the store, a retry with the same scoped message ID yields the same receipt and one record. This models a lost receipt but does not implement a real receipt message, authenticate a transport peer, persist a sender's outstanding obligations, test an actual process crash, or establish power-loss durability. The receipt and receiver are test-local examples rather than production protocol decisions.

A further test-only receiver fixture checks an assumed authorized sender and verifies signed claims and network scope before calling the existing channel store. It rejects another sender, a different signed network, another signing key and modified claims, leaving the store empty. For an accepted object it creates a synthetic receipt after the store reports success; after retiring and reopening the store, a retry with the same scoped message ID yields the same receipt and one record. This models a lost receipt but does not implement a real receipt message, authenticate a transport peer, persist a sender's outstanding obligations, test an actual process crash, or establish power-loss durability. The receipt and receiver are test-local examples rather than production protocol decisions.

## Initial sender-obligation experiment

A test-local sender fixture queues a synthetic Data envelope in `PersistentDataState`, retires and reopens it, and checks that the envelope is still pending. The fixture validates a synthetic signed receipt against the expected Co-Host, network, message, object ID and content digest before requesting exact-envelope removal. Wrong object, digest, signing key and sender leave the message pending; a matching receipt removes it, and the removal remains visible after reopening. A repeat receipt finds no pending envelope. This uses generated identities, temporary files and an in-process reopen; receipt validation and its object binding exist only in the test, and no actual transport, process termination or power-loss guarantee is established.

The existing Data queue's `pending(now:)` removes expired outgoing messages, and `commitDeliveryOutcome` is specifically for Beakr text messages and transport acknowledgments. Neither automatically supplies the proposed Witness Object receipt or a permanent witness obligation. Before using this queue for a handoff, define expiry, visible failure, requeue or recovery and what evidence remains when an object is no longer pending. The test's 60-second envelope expiry is a fixture parameter, not a chosen witness policy. Separately test interruptions between durable object creation and recording the obligation; this experiment does not establish an atomic boundary between them.

## Initial sender-obligation experiment

A test-local sender fixture queues a synthetic Data envelope in `PersistentDataState`, retires and reopens it, and checks that the envelope is still pending. The fixture validates a synthetic signed receipt against the expected Co-Host, network, message, object ID and content digest before requesting exact-envelope removal. Wrong object, digest, signing key and sender leave the message pending; a matching receipt removes it, and the removal remains visible after reopening. A repeat receipt finds no pending envelope. This uses generated identities, temporary files and an in-process reopen; receipt validation and its object binding exist only in the test, and no actual transport, process termination or power-loss guarantee is established.

The existing Data queue's `pending(now:)` removes expired outgoing messages, and `commitDeliveryOutcome` is specifically for Beakr text messages and transport acknowledgments. Neither automatically supplies the proposed Witness Object receipt or a permanent witness obligation. Before using this queue for a handoff, define expiry, visible failure, requeue or recovery and what evidence remains when an object is no longer pending. The test's 60-second envelope expiry is a fixture parameter, not a chosen witness policy. Separately test interruptions between durable object creation and recording the obligation; this experiment does not establish an atomic boundary between them.

## Expiry experiment

A disposable test now exercises two paths in the existing `PersistentDataState` using an expiring synthetic Witness delivery. When the caller records an expiry obligation for the exact queued envelope after expiry but before queue cleanup, the obligation and envelope are still present after retiring and reopening the store. No delivery outcome is recorded. In contrast, if the sender store is reopened at or after the expiry time before the obligation is recorded, the current restore path filters out the expired envelope; a later attempt to record that obligation returns `missing`, and neither an expiry obligation nor a delivery outcome is present in that store. Calling `pending(now:)` can also remove expired outgoing entries. Therefore an empty queue alone cannot establish delivery or retain a Witness handoff obligation across every restart path.

The existing expiry record is described by its API as a cross-store cleanup obligation; it is not yet a Witness retry policy or a verified receipt. A future design needs durable evidence of the witness delivery obligation independent of incidental queue expiry, and a way to inspect and retry or explicitly report it. The experiment opens temporary stores in one process with a controlled clock; it does not test process termination, power loss, real transport or host/co-host activation. No production behavior was changed.

## Expiry experiment

A disposable test now exercises two paths in the existing `PersistentDataState` using an expiring synthetic Witness delivery. When the caller records an expiry obligation for the exact queued envelope after expiry but before queue cleanup, the obligation and envelope are still present after retiring and reopening the store. No delivery outcome is recorded. In contrast, if the sender store is reopened at or after the expiry time before the obligation is recorded, the current restore path filters out the expired envelope; a later attempt to record that obligation returns `missing`, and neither an expiry obligation nor a delivery outcome is present in that store. Calling `pending(now:)` can also remove expired outgoing entries. Therefore an empty queue alone cannot establish delivery or retain a Witness handoff obligation across every restart path.

The existing expiry record is described by its API as a cross-store cleanup obligation; it is not yet a Witness retry policy or a verified receipt. A future design needs durable evidence of the witness delivery obligation independent of incidental queue expiry, and a way to inspect and retry or explicitly report it. The experiment opens temporary stores in one process with a controlled clock; it does not test process termination, power loss, real transport or host/co-host activation. No production behavior was changed.

## Retained object and delivery attempt: existing-store fit

The direction under consideration is to retain the Witness Object and its obligation to an authorized Co-Host independently of any one expiring delivery message. A message is then an attempt to deliver the object; expiry of that attempt must not be interpreted as a receipt or erase the underlying obligation. A later attempt may use a different message ID while referring to the same object ID and content. Only a validated receipt matching the applicable network, recipient, object and content would satisfy that recipient's obligation. Keep retention after fulfillment, revocation, retry limits and operator visibility subject to network policy; fulfillment need not delete the Witness Object itself.

The current code offers useful pieces, but the reviewed paths do not yet establish this complete relationship:

| Existing piece | What it currently provides | Gap for this scenario |
| --- | --- | --- |
| `PersistentDataState` outgoing queue | A recipient-addressed Data envelope can be persisted and reloaded while unexpired. | The envelope is an attempt and can be removed on expiry; the queue alone is not a durable, recipient-specific Witness Object obligation. |
| Expiry obligation | `recordExpiryObligation` can preserve a specific expired envelope for cross-store cleanup when called before it is filtered out. | The previous experiment shows this depends on call order; it does not itself define Witness retry or receipt semantics. |
| Application `OutgoingMessage` and `ContextMailboxMetadata` | The app retains text-message metadata, destination, state and optional attempt information. | This is app-level text-message presentation and metadata; the reviewed model has a `String` body and does not define a signed Witness Object, per-object handoff receipt or a reusable service-obligation contract. |
| `ContextChannelStore` | Stores bounded incoming channel records and detects duplicates within its scoped message key. | It is described as a received-record store, not a sender's object-to-recipient obligation store. A new message ID or sender does not by itself deduplicate the underlying object. |
| `StoredDeliveryOutcome` | Retains evidence associated with a text-message delivery outcome. | Its existing commit path is scoped to the `beakr/text-message` operation and delivery acknowledgment, not the proposed object verification and retention receipt. |

A candidate shared-store design would have an immutable object record with stable identity and content, plus an obligation for each authorized recipient recording whether an appropriate receipt has been accepted. Delivery attempts reference that obligation and may expire independently. A single locally recoverable update or an explicitly recoverable sequence is needed when an object, obligation, attempt or receipt is recorded; otherwise interruption could leave a missing obligation or incorrectly cleared one. This describes required behavior, not a decision to create a new database, a selected schema, or proof that the present mailbox metadata supplies it.

Before implementation, trace the same object sent to two Co-Hosts, an expired first attempt, a later retry with a new message ID, a duplicate or invalid receipt, a revoked Co-Host and a restart between state changes. Decide how a shared store exposes outstanding, expired-attempt and completed states to services without putting internal Witness messages in the ordinary user inbox. An existing Co-Host forwarding the same object may have a different message and sender identity; object verification and duplicate detection must remain tied to the object's identity and authorization rather than that message ID alone.


## One object, two Co-Hosts — worked example

This example explores the shared-message-store direction; it is not implemented behavior or a selected schema. Network owner O requires the Witness Service. Host H holds verified object W. Co-Hosts K1 and K2 are separately authorized and have accepted their witness responsibilities. Assume H has established one obligation for W to each recipient using a locally recoverable process.

| Event | K1 obligation | K2 obligation | Object and delivery behavior |
| --- | --- | --- | --- |
| H establishes both obligations | Outstanding | Outstanding | H retains W with its stable object identity and content. Each obligation is scoped to the network, recipient and applicable role assignment. |
| K1 stores W and returns a valid receipt | Satisfied | Outstanding | H verifies the receipt for K1 and W. K1's receipt does not satisfy K2's obligation. W remains retained according to policy. |
| K2 is offline and its first message expires | Satisfied | Outstanding | The expired message is a failed or expired attempt, not a receipt. H retains enough information to report and retry K2's obligation. |
| H retries K2 with a new message ID | Satisfied | Outstanding | The new attempt refers to the same W. A message ID identifies the attempt; it is not the identity of W. |
| Authorized Co-Host K1 also forwards W to K2 | Satisfied | Outstanding until a valid K2 receipt is accepted | K2 checks K1's authority to forward and verifies W. If W is already present, it recognizes the same object and content even though the sender and message ID differ. |
| K2 returns a valid receipt | Satisfied | Satisfied | H can record the receipt if the protocol allows K2's receipt to satisfy H's obligation regardless of the authorized delivery route. Whether and how K1 forwards that receipt is a design decision. |

For this example, a matching receipt identifies the network, assignment or handoff, K2, W and its content digest and is authenticated under the eventual service rules. A duplicate valid receipt is harmless. A receipt for K1 cannot satisfy K2's obligation; a wrong object, content, network, assignment or unauthorized signer is rejected. If the same object ID appears with different content, preserve and report a conflict rather than silently accepting either as a duplicate. If H cannot validate a receipt or its persistence is uncertain, it retains the obligation as unresolved.

### Removal and interruption

If O revokes K2's Co-Host role before K2 confirms W, H must stop unauthorized future disclosure. A proposed local state is **closed by revocation**, distinct from **satisfied**: no receipt has been claimed, and the event or policy basis for closing the obligation remains inspectable. Whether the network requires another Co-Host to be assigned, how to handle a receipt that was issued before revocation but arrives afterward, and what access to already retained records K2 loses are policy decisions. Revocation does not erase copies already in K2's possession. If K2 is later reassigned, treat the new assignment separately so that an old receipt cannot silently satisfy a new requirement unless policy expressly allows it.

After a restart, H needs to recover W, both obligation states and any accepted receipt evidence. If K1's receipt was accepted but H stopped before its update became recoverable, H may retry K1; a valid duplicate receipt must not cause a second logical object. If an attempt to K2 expired or was lost, H should still see K2 as unresolved and be able to schedule another attempt under policy. The object-to-obligation creation and receipt-to-satisfaction updates must either be recoverable together or have an explicit reconciliation procedure. An in-process store reopen does not establish those guarantees for an interrupted process or power loss.

### Minimum information to explore

- **Object:** network scope, stable object ID, immutable content or durable reference, content digest and verification information. The format and signing rules remain open.
- **Per-recipient obligation:** object reference, recipient and assignment or handoff scope, state such as outstanding, satisfied or closed by revocation, and the evidence needed to justify a terminal state. Receipt retention and access rules remain open.
- **Attempt:** obligation reference, message ID and enough status to distinguish pending, expired or failed attempts for retry and reporting. An attempt's lifetime is separate from the obligation's lifetime.

These are logical relationships, not a requirement for three separate files, tables, services or databases. The same shared platform-native message storage may support them if it can provide the required retention, scope and recovery behavior. Ordinary participants do not acquire witness storage or delivery obligations.

A disposable test should first cover independent recipient outcomes, an expired attempt followed by a new message ID, same-object forwarding from another authorized sender, wrong-recipient and duplicate receipts, revocation, and reopening between transitions. The current tests exercise pieces of message storage and fixture receipt validation; they do not yet test this complete two-recipient flow or establish atomic persistence and real network delivery.

### Disposable two-recipient model result

`WitnessTwoRecipientModelTests` models independent recipient states in a test-only JSON fixture. It reopens the fixture after one receipt, expires an actual Data queue attempt, makes a new attempt with a different message ID, models a second sender forwarding identical content, and checks duplicate/wrong-object receipts and a separate revocation case. The test passes. Its object deduplication, receipt acceptance and revocation are simple test-local assumptions; they do not authenticate senders or receipts, implement a service, prove crash-safe updates, or establish that the current shared store supports these operations. Reopening test files within one process is not a process-crash or power-loss test.

### Interrupted obligation creation: disposable model

A test-local fixture stores a synthetic object together with an intended-recipient plan, then simulates stopping before any obligations have been added. After reopening the fixture in the same process, a reconstruction step creates the two missing obligations. Repeating the step preserves already satisfied and revoked states. A fixture containing the object without a recipient plan cannot identify which obligations are missing. This illustrates why recovery needs a retained, authoritative basis for the recipient set; merely retaining the object is insufficient.

The fixture assumes its saved plan is correct and authorized. It does not decide how a plan is authenticated, versioned, changed for reassignment or revocation, or recovered if the object and plan themselves are only partly written. Its reconstruction and JSON snapshot are test-only, not existing shared-store behavior; it does not launch or kill a process or prove power-loss durability. A real design must also keep completion and revocation evidence from being overwritten or recreated as outstanding during recovery.

### Authenticated recipient-plan fixture

A further test-local model signs exact plan bytes containing a version, network, object ID and digest, and recipient and assignment identifiers. On reopening, the fixture checks a preselected signing key and compares the signed scope with its assumed current assignment list before accepting the plan. The test rejects altered recipient claims, a different signer or network, a missing assignment and reassignment under a new assignment ID. The three two-recipient model tests pass.

The fixture deliberately assumes the signing key and current assignment list are already trusted and current. A valid signature proves neither that the signer was authorized nor that the plan and assignment list are fresh: revocation and a restored older plan need authoritative evidence and explicit recovery policy. Exact-list comparison is only a test assumption, not a proposed rule for dynamic membership. The fixture does not specify a production encoding, perform actual role enrollment, or establish process-crash or power-loss durability.

### Authenticated recipient-plan fixture

A further test-local model signs exact plan bytes containing a version, network, object ID and digest, and recipient and assignment identifiers. On reopening, the fixture checks a preselected signing key and compares the signed scope with its assumed current assignment list before accepting the plan. The test rejects altered recipient claims, a different signer or network, a missing assignment and reassignment under a new assignment ID. The three two-recipient model tests pass.

The fixture deliberately assumes the signing key and current assignment list are already trusted and current. A valid signature proves neither that the signer was authorized nor that the plan and assignment list are fresh: revocation and a restored older plan need authoritative evidence and explicit recovery policy. Exact-list comparison is only a test assumption, not a proposed rule for dynamic membership. The fixture does not specify a production encoding, perform actual role enrollment, or establish process-crash or power-loss durability.
