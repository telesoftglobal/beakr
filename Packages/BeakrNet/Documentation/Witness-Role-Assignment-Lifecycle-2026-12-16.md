# Host and Co-Host assignment lifecycle — worked example

December 16, 2026. This is an exploratory example, not an implemented role protocol. It builds on the [Witness handoff discussion](Witness-Host-to-Co-Host-Handoff-Example-2026-12-15.md) and the existing authority-signed membership and credential-revocation records reviewed there. Ordinary participants have no Witness Service responsibility. A network owner may require the service as a condition of Host and Co-Host operation.

## People, devices and authority

Owner O is a person or organization, not a device. O acts using an authorized device. Network authority A is assumed to be empowered by O to issue the records in this example; how O delegates or recovers that authority remains a separate design question. H is a Host, and K is an eligible network-member device considered for Co-Host. Valid membership and credentials are prerequisites in this example, not proof of the Co-Host role.

An assignment would identify at least its network, unique assignment ID, node, role and scope, issuing authority and applicable policy; it should be verifiable under the network's trusted authority. If the service is required, K must accept the Witness Service responsibilities and storage before becoming ready. The representation of acceptance and the relation between owner, authority and device credentials are open. No existing membership snapshot is claimed to contain this proposed assignment.

## Assignment, revocation and reassignment

| Event | O and authority A | Host H | Device K |
| --- | --- | --- | --- |
| Assign | O authorizes K for Co-Host; A issues assignment **R1** for this network and role. | After verifying the authority and K's eligibility, H begins a Witness handoff scoped to R1. | K verifies R1, accepts its responsibilities and remains in setup while the required handoff is incomplete. |
| Ready | A's records still show R1 valid according to the evidence available. | H receives the required handoff evidence under the chosen policy. | K reports readiness for the defined boundary. Ongoing operations still follow the network's freshness and availability policy. |
| Revoke | O directs A to revoke R1; the authorized revocation is retained and distributed. | Once H verifies and applies the revocation, it stops treating R1 as active and stops new disclosure under R1. Outstanding handoff work is closed or otherwise handled by policy, not marked delivered without a receipt. | Once K learns and verifies the revocation, it stops acting under R1. Revocation cannot erase data K already received. |
| Reassign | O later authorizes the same device for a new assignment **R2**, with a different assignment ID. | H verifies R2 and its prerequisites, then begins or resumes a handoff under the policy for R2. | K accepts R2 and meets the readiness requirements again. An R1 receipt or plan does not automatically establish R2 readiness. |

The policy may permit reuse of an already retained, verified object during R2 setup, provided K gives evidence appropriate to R2 and the applicable boundary. It need not retransmit identical bytes merely because the role was reassigned. Conversely, possession of an old copy or an R1 receipt is not automatically a current R2 acceptance. Exact receipt rules and whether a Co-Host can assist with the handoff remain open.

## What an offline node knows

Suppose H is offline when A revokes R1. Until H receives and validates the revocation or other evidence of a newer state, H only knows the last state it retained. It cannot infer that R1 remains current merely because the saved record is signed. K may be offline too and have the same limitation. On reconnection, H and K should validate and apply the newer information, surface conflicts, and stop using R1 as policy requires. If R2 has also been issued, its distinct ID prevents the old R1 handoff from silently becoming the R2 handoff.

A practical policy could allow ordinary non-authority activity with last-known information while requiring fresher evidence before forwarding sensitive witness objects or activating a Co-Host. Another policy could pause all relevant role activity when freshness cannot be established. The owner-facing choice, the freshness evidence and the effect of outages are not yet selected. A time limit alone depends on a trustworthy-enough clock and does not prove that no revocation happened within the interval. Network availability and user experience need to be considered alongside the desired assurance.

## Recovery and limits

After restart, a node would restore and verify its retained membership, assignment, revocation and handoff evidence, then apply policy before resuming the role. A retained generation can help reject an older incoming record relative to the retained baseline. If both records and their baseline were rolled back together, or every reachable node has old records, their agreement cannot reveal a missing newer revocation. Independently retained evidence or another failure domain could help, but neither an external cloud nor a single central witness is assumed.

Important unresolved cases include competing authorized updates, a lost owner device, authority-key rotation, revoked membership versus revoked role, the order of acceptance and assignment, incomplete evidence, expiry and clock skew, and how R1 obligations and receipts are retained after R2 starts. These need explicit rules before implementation. This example does not select a wire format, signed-record schema, consensus algorithm, storage engine or production API.

## Offline policy: proposed discussion starting point

A private-area network may lose contact with its authority or other Hosts for an extended period. An owner-configured policy can balance availability against the chance that a node acts on authorization that was revoked while it was disconnected. The following is a proposal to discuss, not a selected default or existing implementation. Ordinary participants are not required to host witness records or perform witness duties.

| Situation | Candidate behavior with last-known valid evidence | When relevant revocation or conflict is known |
| --- | --- | --- |
| Ordinary participation | Permit the ordinary activities the network's membership and service policies allow, independently of whether the participant hosts a witness. Availability still depends on the relevant credential and service rules. | Apply the applicable membership or service restriction; a Witness-role change alone need not revoke ordinary membership. |
| Existing Host or Co-Host using locally retained Witness Objects | Permit inspection and local operation where owner policy allows, with the last verified evidence and its age or uncertainty available to the operator. | Preserve the records and surface the conflict; pause any action policy forbids. A revoked role no longer authorizes its witness responsibilities once the node learns and accepts the revocation. |
| Forwarding a Witness Object to an existing Co-Host | Allow under last-known authorization only if owner policy explicitly permits the resulting disclosure risk; otherwise retain it as outstanding and wait for required evidence. | Stop forwarding under a revoked assignment and report the undelivered obligation. Revocation cannot recover copies already disclosed. |
| Assigning or activating a new Co-Host | Hold the new role in setup until authorized assignment, acceptance, handoff and the freshness evidence required by network policy are available. | Do not activate an assignment known to be revoked or conflicting. |
| Changing authority or another sensitive network rule | Require whatever additional authorization and witness evidence the owner-defined policy specifies; if that evidence is unavailable, leave the operation pending or reject it with a clear reason. | Do not silently resolve conflicting authorized records or treat a stale witness as proof of the latest state. |

A useful user-facing distinction could be **last verified**, **verification due or unavailable**, **revoked**, and **conflicting evidence**. These are descriptions of a node's evidence, not proof that the network is globally current. The owner could set the evidence and availability rules per network; exact names, defaults, times, operations and overrides remain undecided.

For example, H last verifies K's assignment on Monday, loses contact with A on Tuesday, and O revokes K on Wednesday. If H cannot learn that revocation, a policy permitting forwarding based on Monday's record may disclose a new object to K on Thursday. A policy requiring a fresh authority check avoids that particular disclosure but blocks forwarding while A is unavailable. There is no purely local check that reveals Wednesday's unknown event. Owner-controlled co-hosts may help distribute signed updates when reachable; the design does not require an Internet or third-party cloud service.

When H reconnects, it should verify the updates against the trusted authority, apply known revocations and conflicts, reconcile outstanding delivery and role state, and explain any operation that remained pending. A saved older signed snapshot or a timestamp cannot alone prove no update was missed. Define how the current evidence is obtained, the clock assumptions, what happens when all copies are stale, and which operations each policy permits before selecting implementation or presenting an assurance to the owner.

## Working direction agreed with the owner

The owner agreed to try allowing existing Hosts and Co-Hosts to exchange Witness Objects using their last-known verified authorization, with a network-owner option to require a more recent authorization check. This is a working design direction, not implemented enforcement or a guarantee that the last-known assignment is current.

Before sending, a Host checks the evidence available to it and applies the network's chosen policy. A receiving Co-Host independently checks the evidence available to it and rejects a delivery under an assignment it knows is revoked or conflicting. Either party that learns a revocation can distribute the verifiable update through ordinary messaging; the precise verification, delivery, rejection and acknowledgement formats remain open. When an attempted delivery is rejected or held, the sender retains the unresolved obligation and makes its reason visible according to policy. Rejecting a message does not by itself prove that the rejection is authentic or establish that a recipient actually erased prior copies.

A new or reassigned Co-Host remains in setup until its assignment is verified, it has accepted the required Witness responsibilities, and the required handoff is complete. Evidence from an older assignment must not automatically establish readiness for the new one. Owner-selected strict policy may also require a defined recent authorization check; its source, age, clock assumptions and behavior when unavailable remain to be designed. Ordinary participants have no Witness hosting obligation. If both parties are disconnected from newer revocation information, last-known authorization may permit a delivery that a later update would have prohibited; an optional stricter policy trades some availability for reduced exposure to that case.

`WitnessOfflinePolicyModelTests` is a small test-only illustration of the decision table and assignment-readiness prerequisites. It assumes callers supply correct evidence classifications; it does not verify signatures, establish freshness, authenticate a rejection, implement networking, configure an owner-facing policy or enforce a production role. Both focused model tests pass.

## Rejection after a known Co-Host revocation

The agreed direction is that a Co-Host which knows its assignment is revoked rejects a Witness Object delivered under that assignment. The proposed response is an ordinary Beakr service message referring to the delivery, object and assignment. It may carry or refer to an authority-signed role-revocation record so that the Host can verify the underlying reason. Once the Host verifies the applicable revocation, it stops delivery under that assignment and records the obligation as closed by revocation rather than delivered. If a response is lost, the Host may learn the update later through another authorized node. A rejection cannot ensure that previously received information has been deleted. If the sender already knows the assignment is revoked, it should not send the object.

The actual message command protocol remains future work. It must define message types, object and attempt correlation, authentication and authorization, revocation proof and distribution, replay and duplicate handling, failure reporting, retention, and behavior under new assignments. The Co-Host response is not itself proof of a revocation unless the applicable evidence is verified. How to authenticate the responder and how to handle an unverifiable or unavailable proof remain open.

A disposable test checks that a test-local sender model closes only a matching assignment/object/recipient obligation after verifying a synthetic authority signature over matching revocation claims; forged evidence and mismatched object or assignment leave it outstanding, and a repeated rejection is harmless. It does not authenticate the response itself, use the real credential-revocation record as a role revocation, send messages, persist the obligation, or implement the future protocol. Role-revocation records and their freshness rules remain unimplemented.
