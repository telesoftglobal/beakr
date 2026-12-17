# Co-Host invitation and acceptance — worked example

December 16, 2026. Exploratory design agreed in discussion; this flow is not implemented and does not select a message command protocol. It extends the [Host and Co-Host lifecycle](Witness-Role-Assignment-Lifecycle-2026-12-16.md) and [Witness handoff example](Witness-Host-to-Co-Host-Handoff-Example-2026-12-15.md). A network owner is a person or organization and may act through an authorized device. Ordinary participants need not operate the Witness Service.

## Authority and invitation

The owner or an explicitly delegated authority approves an eligible member node for Co-Host. An existing Host can deliver the invitation using ordinary Beakr service messaging; its authority to send a message does not itself grant permission to approve or create a role. A node may request the role, but cannot grant it to itself merely by adding itself to a permission set. The exact owner-to-authority delegation mechanism remains to be designed.

In the example, authority A authorizes Host H to invite member device K under assignment **R1**. The invitation identifies the network, intended node, proposed Co-Host role and scope, unique assignment and invitation identities, issuing authority, applicable requirements, and any invitation expiration. If the network requires Witness Service, it states that accepting the role entails the service and local storage responsibilities. The recipient must be able to verify the authorization and that the invitation was meant for it; the invitation message alone is not proof that its sender can grant the role.

Whether the authority signs an assignment included with the invitation or the message refers to a separately retrievable signed record is open. So are identity and message formats, service discovery, key management, and who can see or delegate an invitation. These decisions belong to the future message command protocol and role-authorization design.

## Worked flow

| Stage | Action | Result |
| --- | --- | --- |
| Approval | Owner or authorized delegate approves K; A issues or records assignment R1. H is authorized to send the invitation. | R1 is authorized for the identified network and K, subject to acceptance, validity and policy. K is not yet ready. |
| Invitation | H sends K an ordinary service message referencing R1, the proposed responsibilities and invitation validity. | If K is offline, delivery can be attempted later, subject to expiry and network policy. |
| Verification and choice | K verifies the network, its identity, the issuing authority and assignment, and checks known revocation and expiration. K accepts or declines. | A decline is recorded and does not activate the role. An acceptance identifies K and R1 and acknowledges the required Witness responsibilities. |
| Setup | If K accepts and R1 remains valid, the Host forwards the required Witness Objects under the handoff policy. | K verifies and retains the required objects. Assignment, acceptance and receipt of one object do not alone imply readiness. |
| Ready | K meets the handoff boundary and other applicable network policy requirements, and the required readiness evidence is verified. | K can perform the Co-Host responsibilities permitted by policy. |

An acceptance should be authenticated and correlated to the specific invitation and assignment. The Host or authority should be able to distinguish a delivery acknowledgement from an acceptance, a decline, a setup result and readiness. Duplicate invitations or replies should be handled without creating additional assignments or repeating harmful work. An acceptance lost in transit may be retried; what durable state is required at each node remains to be specified.

## Expiry, revocation and offline operation

An invitation's expiry limits the offer to accept; it does not automatically define the lifetime of an already accepted assignment. Policy must define the relevant clock and what happens when a timely acceptance is delivered late. A conservative candidate is to leave ambiguous cases pending for revalidation rather than silently activating them. If a new invitation is needed, decide whether it refers to the existing still-valid assignment or requires a new one; do not infer that rule from the message ID.

If R1 is revoked before acceptance or readiness, a node that learns and verifies the revocation stops using R1 and does not activate the role. A rejection or cancellation message is not alone proof of revocation; the applicable evidence must be verified. If K or H is offline, neither can act on an update it has not received. Existing Hosts and Co-Hosts may use last-known verified authorization under the working policy, with an owner-selected stricter option; the policy for activating a new Co-Host must still specify the required evidence. No cloud or always-online public service is presumed.

If the same device is later reassigned as **R2**, the new assignment is distinct from R1. Its acceptance and readiness must be scoped to R2. The network may permit K to reuse previously retained, verified objects during the new handoff, provided it supplies evidence appropriate to R2 and the applicable boundary. A prior R1 receipt does not automatically establish R2 readiness.

## Open decisions before implementation

Define the delegated approval authority, assignment and invitation state transitions, node identity and authentication, how responsibilities are presented and accepted, expiry and clock behavior, revocation evidence, message correlation, durable retry, handoff boundary and readiness. Specify how authorization changes during setup and how failures or conflicts are reported. The message command protocol can then express the agreed operations without making an invitation message itself the source of authorization.

## Comparison with current network invitations

The existing code offers patterns to study, but a network-join invitation and the proposed invitation for an existing member to accept a Co-Host role have different purposes. This is a focused code review, not a claim that the Co-Host flow is implemented.

- `NetworkInvitation` carries an authority signature, network and authority identifiers, an invitation ID, validity times and service scopes. Its join path verifies the authority and signature, validity, invitation consumption and the joining node's signed request before issuing a credential. The consumption ledger is optional in that implementation, so persistence must not be assumed for every configuration.
- The enrollment flow has an `EnrollmentInvitation`, a node-signed `EnrollmentRequest`, and an authority-signed `EnrollmentApproval` linked by IDs. The invitation includes a secret and expiration. These are useful examples of correlation and signed messages, but their semantics and credential issuance need not be reused unchanged for a role invitation.
- `DeviceRole` currently has only `member`, and enrollment request validation requires `.member`. It does not implement a Co-Host role, role assignment or acceptance of Witness responsibilities. The separately named `AuthorityRole.primary` is not a Co-Host assignment.
- The app's `InvitationLink` encodes invitation text into an HTTPS URL and parses it back. That encoding is a presentation and transfer mechanism; it does not itself authenticate or authorize an invitation. The proposed existing-member Co-Host invitation could use ordinary Beakr messaging without requiring this link or an external website.

Potential reuse should be decided by behavior: trusted authority verification, network and target-node binding, unique invitation and assignment IDs, expiration, authenticated acceptance, retry and duplicate handling, and durable state transitions. The Co-Host flow additionally needs delegated approval, required Witness responsibilities, assignment revocation and setup/readiness. An enrollment invitation's secret, time rules and consumption model should not be copied automatically; assess each against offline delivery and already-enrolled nodes. A signed invitation also cannot by itself establish that the recipient's assignment remains current after a later revocation.

A useful next design artifact is a small state-transition table for approval, invitation, acceptance or decline, setup, readiness, expiry and revocation, including which party persists each event and what happens when messages are repeated or lost. The future message command protocol can then carry those events; no wire format or implementation is selected here.

## Comparison with current network invitations

The existing code offers patterns to study, but a network-join invitation and the proposed invitation for an existing member to accept a Co-Host role have different purposes. This is a focused code review, not a claim that the Co-Host flow is implemented.

- `NetworkInvitation` carries an authority signature, network and authority identifiers, an invitation ID, validity times and service scopes. Its join path verifies the authority and signature, validity, invitation consumption and the joining node's signed request before issuing a credential. The consumption ledger is optional in that implementation, so persistence must not be assumed for every configuration.
- The enrollment flow has an `EnrollmentInvitation`, a node-signed `EnrollmentRequest`, and an authority-signed `EnrollmentApproval` linked by IDs. The invitation includes a secret and expiration. These are useful examples of correlation and signed messages, but their semantics and credential issuance need not be reused unchanged for a role invitation.
- `DeviceRole` currently has only `member`, and enrollment request validation requires `.member`. It does not implement a Co-Host role, role assignment or acceptance of Witness responsibilities. The separately named `AuthorityRole.primary` is not a Co-Host assignment.
- The app's `InvitationLink` encodes invitation text into an HTTPS URL and parses it back. That encoding is a presentation and transfer mechanism; it does not itself authenticate or authorize an invitation. The proposed existing-member Co-Host invitation could use ordinary Beakr messaging without requiring this link or an external website.

Potential reuse should be decided by behavior: trusted authority verification, network and target-node binding, unique invitation and assignment IDs, expiration, authenticated acceptance, retry and duplicate handling, and durable state transitions. The Co-Host flow additionally needs delegated approval, required Witness responsibilities, assignment revocation and setup/readiness. An enrollment invitation's secret, time rules and consumption model should not be copied automatically; assess each against offline delivery and already-enrolled nodes. A signed invitation also cannot by itself establish that the recipient's assignment remains current after a later revocation.

A useful next design artifact is a small state-transition table for approval, invitation, acceptance or decline, setup, readiness, expiry and revocation, including which party persists each event and what happens when messages are repeated or lost. The future message command protocol can then carry those events; no wire format or implementation is selected here.
