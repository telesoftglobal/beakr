# BeakrNet Next Milestones

## Automatic credential renewal and live recovery — December 2, 2026

The XYZ Mac authority approved the iPhone renewal. After recovery of the saved enrollment with an existing configuration, both devices went online and exchanged messages in both directions. The authority changed from Approved — Waiting for Device to Registered after the iPhone restarted. The iPhone displayed access expiry January 1, 2027 at 12:22 AM and certificate expiry January 1 at 3:27 PM. The physical iPhone build passed. The focused installer regression, including an expired member, passed on the iPhone 17 simulator on December 2; the enrollment protocol suite previously passed six tests. Preserve the existing authority, profiles, records, workspace changes and recovery copies.

The app trust bootstrapper obtains a transport certificate when missing or expired; it does not proactively use the package certificate renewal scheduler. Existing recovery retries transient failures and checks revocation freshness, while expired or revoked device access fails closed. No automatic access-credential renewal endpoint or app flow was found in the reviewed paths. Certificate renewal alone does not extend device access. A saved request or staged approval is now recovered before validating an existing configuration, and pending confirmations retry at startup.

The next milestone is unobtrusive renewal before expiry under authority policy. Require proof of possession and current, non-revoked membership; preserve role, scopes and capabilities unless the authority explicitly changes them. Never automatically restore revoked or expired access. Define a replay-resistant, bounded and idempotent renewal contract, durable replacement and overlap, current revocation checks, policy changes, retry behavior and session-safe certificate rotation. Keep usable credentials until a verified replacement is durably installed. Background execution is opportunistic; retry on launch, foreground and network recovery. An expired credential or an authority policy requiring approval needs clear administrator-assisted recovery.

Validate on disposable networks with deterministic clocks: online renewal, authority outage and recovery, interruption at persistence boundaries, duplicate requests and lost replies, expiry while offline, revocation and removal, wrong identity or network, policy changes, stale revocation evidence, certificate rotation and messaging continuity. Complete the focused installer regression separately. Do not use XYZ as a test fixture.

## Future design: application requirements and recovery — December 2, 2026

The user proposes a clear UI listing the requirements needed to use Beakr, potentially as a table. Each requirement should show its current state; when a requirement fails, its row should explain the problem, display the relevant alert or error, and provide a Go To action that opens the appropriate place to resolve it when such an action is available. The purpose is to make recovery discoverable at the point of failure.

Design should distinguish operating-system permissions from network authority availability, signed trust freshness, and device membership credentials: they have different remedies, and an expired credential may require action by the network authority. Define which requirements apply to which features, how their states are established, and what to show when Beakr cannot fix a condition directly. This is a note for future design; no additional implementation or testing is requested now.

This roadmap begins after the completed transport and certificate-lifecycle foundation in Milestones 1–5. It distinguishes channel transport semantics, which already exist, from application protocols carried by those channels.

The package boundaries, dependency direction, regression-risk model, and required test layers for this work are defined in [Package Architecture and Testing](Package-Architecture-and-Testing.md).

## Completion first; future selectable protocol profiles — November 25, 2026

The user proposes **R1.1** for completing and stabilizing the current BeakrNet implementation with multi-channel behavior, followed by **R2** for the later extensible-protocol direction. Define and agree a concrete R1.1 completion target including lifecycle, permission, recovery and test evidence. Separate that target from concurrent participation in multiple networks and from future protocol adapters. The bounded channel slice described below is an agreed working direction; its precise scope and release acceptance remain open. Current ownership findings should be prioritized according to their relevance to that target rather than treated as an unlimited prerequisite program.

R1 remains accepted within its documented scope and evidence limits: the integrated application centers on authenticated LAN messaging and one selected messaging/presence network. Calling its application workflow single-channel is useful shorthand only if it does not erase the existing Control, Data and Blackboard foundations. Independently identified application-facing logical channels and their full lifecycle are not established by that acceptance.

For later work, investigate versioned per-network communication profiles selectable at creation, with invitation/negotiation rules, explicit handling of existing networks, meaningful capability differences and safe unsupported-profile behavior. The November 25 R1/R2 separation clarification below supersedes the earlier assumption that R2 must default to R1 wire compatibility; handling of existing profiles and stored information remains a separate decision. Consider modular protocol packages and link adapters, including possible combinations, without assuming that a package target must immediately become a separate Swift package. Reuse and inventory the existing Core, Control, Data, Blackboard, Host and RelayTransport components before proposing extraction. Future diagnostics may recommend a profile from observed components and conditions, with reasons and uncertainty; user choice and trust decisions remain explicit. Any standards-compatibility claim requires appropriate interoperability evidence. No new profile, package split, mesh or Bundle Protocol implementation is authorized by this entry.

The underlying product goal remains retrieval, user-controlled storage and sharing of useful information among networked Apple devices. The exploratory possibility of a full-function no-charge single-network edition, additional-network or protocol entitlements, and the unresolved definitions of those terms are recorded in [Product Goals](Beakr-Product-Goals.md#possible-future-licensing). They are not current restrictions or a licensing implementation plan.

### R1.1 candidate completion target: two logical Data channels — November 25, 2026

**Compatibility direction — December 1.** The user clarified that R1.0
backward compatibility is not required for R1.1. Earlier compatibility work and
its limitations remain historical evidence, and R1's accepted scope and signoff
are unchanged. This clarification does not itself authorize a wire-format change;
material design choices remain subject to discussion.

**Selected-profile Bonjour fixture — December 1, focused follow-up.** A temporary reduced copy of the app-hosted test retained the Bonjour branch and its setup while omitting the other branches of the large shared test method. On macOS, the isolated-host assertion and selected-profile Bonjour test both passed: the fixture discovered the peers, established mutual TLS, opened two channels, sent data, and verified the receiving Context store after orderly reopening. This is evidence for the extracted fixture, not a passing run of the full original test method; the earlier route timeout was not reproduced or explained. Identities and trust are fixture-supplied, and production Keychain provisioning, physical devices, crash recovery, and durable remote acknowledgement remain unverified. The temporary test result is at `/private/tmp/beakr-fixture-isolated-build/Logs/Test/Test-Beakr-2026.12.01_23-17-48--0500.xcresult`.

**Selected-profile Bonjour fixture — December 1, earlier investigation.** A new isolated
macOS app-hosted fixture uses a test-only Bonjour service, generated
identities and mutual TLS, with the selected-profile model actions and temporary
Context stores. Its first build failed on a connection-factory initializer;
the initializer was corrected. The next run passed host isolation but failed
before establishing a route: the browser reported `NoAuth` for the generated
service type, which is not declared by the app host. This does not establish
why authorization was denied or indicate a channel or TLS failure. The test
now requires both the isolated-host flag and a separate fixture bundle identity,
and attempts orderly shutdown on errors. The ordinary host-isolation assertion
passed and the fixture was skipped with that gate. A separate temporary host
configuration declares `_beakrtest._tcp` and uses a distinct bundle identity;
its ad hoc signed host passed the isolation assertion, but the channel test
failed because no route appeared within 30 seconds. Its browsers and listeners
reported ready; the available logs do not establish whether advertisements were
observed or why admission did not occur. Fixture-only discovery and admission
diagnostics were added and a focused rerun is in progress. An earlier command reported success
with zero tests selected and is not evidence. The first sandboxed command could
not access Xcode caches, and a signed build without a fixture provisioning
profile failed before tests. This fixture is not passing evidence.
Its supplied identities and trust do not
exercise production Keychain provisioning or establish physical-device behavior.

**Model actions over mutual TLS — December 1.** The disposable
selected-profile fixture was changed to open and send through the model actions
after its fixture-supplied mutual-TLS connection is admitted. Two focused runs
passed host isolation but failed waiting for both channels to reach open after
the model reported open submissions. A diagnostic run showed both new channels
open on both peers after renewal, alongside retained `closedUnconfirmed` IDs;
the fixture had selected an old ID because renewal clears the model's displayed
status cache. The fixture now obtains its baseline from the manager's retained
state. The corrected fixture and host-isolation assertion passed: the model
actions opened and sent on two channels before and after withdrawal and renewal,
and the receiving Context store reopened with the four expected records. The
fixture supplies identities, trust, listener events and connections; it does
not establish production discovery, physical-device behavior, crash recovery
or durable remote acknowledgement. The earlier direct-route fixture results
remain historical evidence.

**Bonjour and two channels — November 30.** A standalone macOS package test
passed using the production Network-framework Bonjour adapters and a uniquely
identified disposable `_beakrtest._tcp` listener. It discovered the fixture,
negotiated two channels, exchanged data and verified the receiving Context store
after orderly reopening. The fixture supplies grants, signed identities, a PSK
TLS configuration and certificate metadata; this does not combine discovery
with the app activation workflow, production mutual TLS or Keychain, and does
not establish physical-device behavior, crash recovery or remote durable
acknowledgement. The existing loopback two-channel and ordinary Bonjour tests
also passed after fixture selection was restricted to its own node identity.

**Channel-action background and termination — November 30.** Two isolated UI
tests held a submitted open action while invoking the model's background or
termination callback. Both passed: cancellation was observed, callback
completion waited for the held action, and its old status was not displayed.
The request may already have reached the peer. These fixture-invoked callbacks
do not establish OS suspension, process-kill or physical-device behavior; see
the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Channel-action lifecycle checks — November 30.** Two isolated UI tests held
an open-channel result after local submission. The focused simulator run passed:
profile switching cancelled and drained the action without publishing its result
on the new profile, and withdrawal remained disabled until the action finished.
The open request may already have reached the peer; cancellation does not retract
it. These controlled cases are not exhaustive race or device evidence. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Saved-view lifecycle checks — November 30.** Two isolated UI tests now hold
a nonempty saved-record read before publication, then switch profiles or withdraw
the grant. Both passed after releasing and completing the old read; its text was
absent from the withdrawn view and from the newly granted profile's view. The
tests use fixture-supplied peers and controlled gates, and do not exhaust all
lifecycle races. See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Saved channel viewer validated — November 30.** The isolated two-model UI
test now sends two text items through the app controls and fixture-supplied
non-UTF-8 data, verifies their display on the receiving model, then orderly
restarts that model with a fresh LAN manager and regrants access. Both text
items and the non-text indicator reappear from the reopened Context store. The
focused viewer and profile-switch regression tests passed, as did the writer's
peer-scoping and retirement test. The initial restart fixture reused a stopped
manager with a retained provision and failed; a fresh manager corrected that
fixture before the passing run. This does not establish crash recovery, live
devices or production discovery. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Saved channel viewer in progress — November 30.** The app now has a
peer-scoped saved-item view that reads through the runtime-owned writer, shows
UTF-8 text and identifies non-text data. The focused writer test passed peer
filtering, retirement and orderly reopening, and a macOS app build passed. A
two-model simulator UI test was extended to check display after restarting the
receiver and regranting access, but its Xcode build did not return during the
run; that UI behavior remains unverified. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**User channel controls — November 30.** For a locally granted peer, the app
now displays process-local channel IDs and states, opens and closes channels,
and submits bounded UTF-8 text. It labels local submission as not confirming
remote storage and reports the number of received items saved during the current
runtime. An isolated two-model UI test granted both peers, opened two channels
through the controls, sent on each, closed one while the other remained usable,
observed the receiver's save count and verified both records after orderly
store reopening. Two related UI regressions and a macOS app build passed. The
fixture supplies trust and an in-memory connection; the app does not yet expose
received record contents, and production discovery, physical devices and durable
remote acknowledgement remain unverified. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Restoration background and termination — November 30.** Two isolated UI
fixtures held a restoration result and invoked the model's background or
termination callback. Both focused simulator tests passed: cancellation was
observed, lifecycle completion waited for the held operation, and the stale
no-route result was not displayed. These are fixture-invoked model callbacks,
not OS suspension, process-kill or physical-device evidence. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Restoration lifecycle checks — November 30.** Isolated UI fixtures now hold
a restoration result while switching profiles or requesting withdrawal. The
first withdrawal run exposed a busy-admission conflict; the control and model
now prevent withdrawal while restoration is in progress. The focused simulator
tests passed: profile switching cancelled and drained the held operation without
publishing its result on the new profile, and withdrawal was available after
restoration completed. The two-model exchange test also passed. Other lifecycle
interleavings and physical devices remain unverified; see the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Explicit channel restoration — November 30.** The channel-access controls
now offer an explicit restoration request for the granted peer. The model uses
selected-profile lifecycle admission and distinguishes no route, no suspended
channels, submitted requests and failure; submission is not displayed as peer
confirmation. The isolated two-model UI test passed a fixture-controlled route
replacement followed by the actual control, channel reopening and orderly store
reopening. A separate isolated UI run passed the no-route message. The macOS app
build passed. Production discovery, real-device behavior, lifecycle race coverage
for this new action and automatic reconciliation remain unverified. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**UI fixture reconnect — November 30.** The isolated two-model UI test now
uses a fixture-only action to end its connection, verifies the surviving
channel is suspended on both models and the old route rejects a send, establishes
a replacement connection, explicitly reconciles that channel and sends again.
The focused simulator run passed, including orderly reopening with the new record.
This uses test-supplied in-memory connections; it does not establish automatic
reconciliation, production discovery or physical-device behavior. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**UI fixture withdrawal check — November 30.** After both fixture users withdraw
their local grants, the isolated two-model UI test now verifies that neither LAN
manager exposes a channel route and that a captured old route rejects a send.
It then renews both grants, exchanges data and verifies both stores on orderly
reopening. The focused simulator test passed. This local fixture check does not
establish peer-side closure acknowledgement or production discovery; see the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Bidirectional UI fixture — November 30.** The isolated two-model UI test now
also sends replies on the second channel before and after independent close, in
both the original and renewed exchange. After orderly shutdown, both temporary
Context stores reopened and matched all six original-direction records and four
replies. The focused simulator test passed. The connection and trust are
fixture-supplied; this is not production discovery, physical-device behavior
or durable remote acknowledgement. See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**UI fixture independent close — November 30.** The isolated two-model UI test
now closes one of its two channels on each exchange, observes that channel closed
and the other open on both models, and sends another item on the remaining
channel. The focused simulator run passed and its orderly store-reopening check
verified six records across four distinct channel IDs. The connection and trust
remain fixture-supplied; this is not production discovery or device evidence.
See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**UI fixture store reopening — November 30.** The isolated two-model UI test
now stops both models after the exchanges, retires their profile runtimes and
reopens the receiver's temporary Context store. It passed with exactly four
records matching the channel IDs, message IDs, bodies, network and source from
both exchanges; the four channel IDs were distinct. The fixture uses supplied
trust and an in-memory connection, so this does not add TLS, production
discovery, crash-recovery or durable remote-acknowledgement evidence. The macOS
app build also passed. See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Two-model UI fixture — November 30.** A focused isolated Debug UI test now
grants access through the actual controls on two disposable models, opens two
distinct channels, and observes the receiving session accept both data envelopes.
It withdraws and renews both grants through the controls and repeats the exchange.
The fixture supplies matching signed membership, certificate identities and an
in-memory connection; it does not test TLS, production discovery, durable remote
acknowledgement or store reopening. Both this test and the existing single-model
UI test passed on the dedicated simulator. See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Two-model access-action fixture — November 30.** A disposable macOS fixture
now invokes the same model grant, withdrawal and renewal actions used by the
channel-access controls on both nodes. With fixture-supplied signed membership,
silent discovery and mutual-TLS connections, it exchanged data on two distinct
channels before withdrawal and on two fresh channels after renewal; the receiver's
Context store was reopened after shutdown to check the four records. The initial
run exposed a late stopped-LAN membership update that could prevent renewal; the
observer now ignores stopped-manager results. The focused fixture passed twice
after that fix, along with the isolated-host assertion. This is model-level
evidence, not a UI-driven peer test, real-device discovery or remote withdrawal
acknowledgement. See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Real-model UI fixture — November 30.** A focused isolated Debug UI test on
the disposable iOS simulator now exercises the actual model and channel-access
controls with temporary profiles, generated identities and signed fixture trust.
It grants and withdraws access, then switches profiles while a renewed activation
is paused, observes cancellation and checks that the new profile's controls are
reset. The first run exposed a status-observation defect, which was fixed before
the passing run. Discovery is silent and there is no connected peer; the fixture
does not establish production discovery, remote closure or real-device behavior.
The launched app's startup logs were unavailable in the test console; the Debug
source gate and fixture-only marker establish the isolated launch path. A macOS
app build also passed. See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Channel-access controls — November 30.** The active-network details now offer
an explicit local grant to one listed device, withdrawal, renewal for that same
device and a messaging reconnect action. The model keeps the displayed grant
scoped to the current profile runtime and reports storage-drain failures. Access
is process-local; membership alone does not grant channel access, and local
withdrawal does not confirm peer closure. The macOS and generic iOS Simulator
app builds passed, as did a disposable signed-membership model fixture and the
isolated-host assertion. A focused iOS Simulator UI test exercised the actual
panel with synthetic in-memory state in a Debug-only isolated launch. It did
not test real grant actions, live devices, or production discovery. The controls
do not open or send channel data and do not provide automatic peer reconciliation
or durable remote acknowledgement. See the [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md).

**Current implementation update — November 29.** The selected-profile model
has internal explicit-peer activation, renewal and exact-provision local
withdrawal under lifecycle admission. Withdrawal distinguishes stale requests,
replacement during stop and post-stop errors; ordinary messaging recovery is
explicit. Disposable model fixtures cover selected-profile activation and
withdrawal across profile switch, backgrounding and termination callbacks.
The controlled two-model mutual-TLS fixture now covers two-channel exchange,
local withdrawal, explicit ordinary-message reconnect, both models renewing,
two fresh channels and orderly Context-store reopening. The fixture supplies
grants, identities, trust, listener events and connections; the other peer's
withdrawal and configuration clearing are also fixture-driven. See the
[workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md) for exact evidence,
earlier failed assertions and limitations.

At the November 29 handoff, the normal app had no user-facing grant or
reconciliation workflow; the later channel-access controls described above
supersede the grant portion of that snapshot. Release scope and authorization
policy remain open. Production Bonjour,
Keychain setup, live-device behavior, crash durability, remote acknowledgement
and accepted-R1 interoperability are not established by these fixtures. The
November 27 and earlier entries below are historical snapshots; this update
does not change R1's documented acceptance or claim R1.1 acceptance.

**Direction agreed November 25; detailed contract and release acceptance remain to be settled.** Complete a bounded post-R1 vertical slice over the existing authenticated LAN foundation: two authorized nodes in one Beakr network establish two independently identified logical Data channels, exchange distinguishable application data on both while both are open, and close each independently. A small test workflow may stand in for an eventual information source and data store. The channel kind remains Data; these are two instances, not two physical connections or two networks. Preserve the existing Control, Data and Blackboard foundations and R1's accepted scope.

**Current working status — November 26.** The [compatibility design and evidence](R1.1-Compatibility-Design-Proposal.md) now records an opt-in implementation beyond the initial lifecycle model below. On the shared authenticated LAN foundation it negotiates channel capability, binds channel messages to a connection, and maintains bounded, network- and peer-scoped process-local channel state. A Context-derived store and runtime-owned writer can persist committed Data when explicitly provisioned. Channel identities and duplicate tracking are not restored across process restart; stored Data and channel lifecycle have different persistence guarantees. This is not yet a production channel workflow or R1.1 acceptance.

The strongest combined two-channel fixture uses real Network-framework loopback transports, signed LAN handshakes and revocation verification, explicit test grants, test-PSK TLS and injected certificate metadata. It exercises registry routing, distinct channel Data, independent close and store reopen. Separate app tests exercise runtime-owned Context writers using in-memory transports. These fixtures do not together prove the full application LAN workflow, production certificate authentication or permission management. A separately built November 18 comparator communicates ordinarily in both handshake roles while channel capability remains unavailable; it is not established as the accepted R1 baseline. The proposal records test scope and additional recovery and replay evidence.

Subsequent evidence extends those fixtures: a disposable loopback test now exercises two channels through production mutual TLS and the LAN connection controller, while a separate app-runtime test uses the signed LAN handshake and verified revocation snapshot with runtime-owned Context writers over in-memory frames. The latter supplies certificate metadata; neither test starts the app LAN manager or establishes production channel permission management. See the compatibility proposal for the exact boundaries.

The app-runtime test now also starts both app LAN managers using a disposable runtime-factory override and their own registries and leases. Discovery is silent, connections are supplied directly, and the framed handshake uses injected certificate metadata; production Bonjour, Keychain identity, TLS and membership-based peer selection are not combined with that app test. The loopback mTLS test remains separate.

The app-manager fixture has since gained a loopback TCP mode in addition to its in-memory mode. It exercises the signed handshake, two-channel exchange, route replacement and Context persistence through the managers on real local sockets. Certificate metadata and listener events remain test-supplied; this mode does not use TLS or production Bonjour. See the compatibility proposal for the membership-resolver and separate mutual-TLS evidence.

A later macOS fixture combines both app LAN managers and their Context stores with production mutual TLS on disposable loopback connections. It passed the two-channel exchange, controlled reconnect and persistence checks. Listener events and grants remain test-supplied, and the production Bonjour and Keychain-backed factory, production permission workflow, live devices and accepted-R1 interoperability remain separate gaps. See the compatibility proposal for the fixture's OpenSSL dependency and exact scope.

**Current handoff — November 27.** The internal opt-in path now supports
peer-checked grant withdrawal and renewal, configuring a provision on a stopped
LAN manager, peer-scoped channel-status snapshots, and caller-driven batch
reconciliation. The disposable mutual-TLS app-manager fixture passed using
configured provisions, manager-level reconciliation and status snapshots;
its listener events, connections and grants were supplied by the fixture.
Package fixtures also passed withdrawal, renewal, reconnect and a gated
route-stop case. The shared Beakr Debug test host was isolated in the recorded
app runs; other schemes, Release tests and UI-test launches remain unverified.
The [workflow note](R1.1-Grant-Withdrawal-Workflow-Note.md) records individual
results and limits.

At the November 27 handoff, the normal app constructed its manager without a
provision and exposed no channel-grant or reconciliation workflow. The later
channel-access controls described above supersede the grant portion of that
snapshot. A provision is fixed for each LAN
registry; changing it requires LAN to stop, and the manager retains configured
provisions until explicitly cleared or replaced. The selected profile runtime
and its Context attachment are owned by NodeBootstrapModel, which also controls
LAN startup, profile switching and background shutdown. A usable coordinator
must serialize an explicit peer choice with those lifecycle transitions, clear
stale provisions when their attachment retires, and handle restart failure
without implying that ordinary communication or a remote receipt is guaranteed.
Membership, authentication and channel grant remain separate. No UI, automatic
peer reconciliation, production discovery, live-device or accepted-R1
interoperability claim follows from the fixtures.

Unilateral withdrawal closes channels locally but can leave the peer's slots
occupied. A controlled reconnect plus peer-initiated reconciliation recovered
one such slot using existing messages; the app does not yet coordinate that
operation, and an unreachable peer remains unresolved. Channel and duplicate
state remain process-local, while saved records survive orderly store reopening.
R1 remains accepted only within its historical scope and evidence limits.

**Earlier handoff — November 26.** The combined app-manager mutual-TLS fixture now exercises two runtime-owned Context stores over loopback, signed LAN admission, two channels, independent close, controlled route replacement and explicit reconciliation. Both reconciled channels carry replies that survive orderly reopening; test-grant withdrawal rejects new channel sends while ordinary messaging continues. This is a disposable controlled proof with supplied listener events and test grants, not production Bonjour, Keychain setup, a user-facing permission workflow, live-device validation or crash recovery. The default package suite and focused app test passed in their recorded runs; see the [compatibility evidence](R1.1-Compatibility-Design-Proposal.md) for exact scopes and skipped suites.

The remaining work depends on the intended completion scope:

- **Authorization and operation:** decide whether the bounded release uses a test workflow or a user-facing workflow, and define how channel grants are selected, persisted, withdrawn and surfaced. Current grants and writer provisioning are explicit fixture inputs; network membership alone is not a channel grant.
- **Failures and recovery:** agree how to present uncertain sends and store-drain failures, and how a user or workflow retries them. Channel lifecycle and duplicate state are process-local; stored received records survive orderly reopening, but channels are not restored after restart and no durable remote acknowledgement is established.
- **Compatibility:** locate and verify the accepted R1 source/build and test against it, or explicitly agree the remaining evidence limitation before a release compatibility claim. The independently built November 18 comparator is useful evidence but is not identified as accepted R1.
- **Deployment evidence:** decide which production discovery, Keychain, device and interruption scenarios the selected workflow requires; existing disposable loopback evidence does not establish them.

These are remaining decisions and evidence, not authorization for a new wire format, user-data migration, additional protocols or a package split. R1's historical acceptance and evidence limitations remain unchanged.

**Bounded proof assessment — November 26.** The opt-in two-node slice has
demonstrated the agreed two-channel behavior in controlled fixtures: authenticated
loopback admission, two independently identified channels, distinct Data,
independent closure, explicit reconnect reconciliation and orderly Context-store
reopening. The strongest combined app-manager fixture uses mutual TLS, signed
membership and revocation inputs, test-provisioned grants and injected listener
events. A separately built November 18 peer continues ordinary messaging when
capability is unavailable; it is not identified as the accepted R1 build. These
observations support the bounded proof within those limits, not R1.1 release
acceptance or a general compatibility claim.

**Recommended next implementation boundary.** Keep the existing opt-in wire and
network foundations and add an explicitly provisioned application workflow for
one network and one authenticated peer. The workflow should obtain a peer-scoped
grant separately from network membership, attach the existing Context writer,
surface capability and storage failures, and stop admission before recovery or
retirement. Initially treat grants and channels as session-scoped, require an
explicit new grant and fresh channels after process restart, and retain already
saved Context records. A successful local send is not a receipt. This is a
proposed minimal operational contract, not an implemented production permission
policy; the user-facing selection and persistence of grants, handling of
uncertain sends, and release evidence must be decided before presenting it as a
finished product feature. The normal app currently constructs its LAN manager
without a channel provision; fixtures explicitly supply one.

The connection registry now provides an opt-in lookup for the provisioned
peer's sole active LAN channel route. It returns no route for a different peer,
an inactive route or multiple concurrent routes; this deliberately leaves
multi-route selection for a separate policy. The focused registry test passed
for matching and mismatched provisions, an ambiguous second route and removal;
Xcode BuildProject passed. The returned owner still enforces its own capability,
grant and route-generation checks. This lookup is not yet connected to app UI.

The app LAN manager now exposes that lookup for its active runtime and checks
its lifecycle generation again after the registry call. The mutual-TLS fixture
passed while using manager-returned owners to open, exchange and reconcile two
channels; it also checked wrong-peer lookup, replacement and shutdown. This is
an internal opt-in API, not peer-selection UI or a guarantee that a returned
route stays active after lookup.

The manager also exposes a snapshot of channel availability: route unavailable,
negotiating, available with a version, or capability unavailable. A silent
peer is not identified as an older release or a downgrade. The focused mutual-TLS
fixture passed checks for available and route-unavailable states across
disconnect, reconnect and shutdown; manager-level negotiation and timeout
cases are not established by that run. Channel admission still rechecks state.

A later attempt to add a silent-peer case to the mutual-TLS manager fixture did
not produce a result before the Xcode action was stopped; its experimental test
changes were removed. The existing in-memory package silent-peer test passed in
a separate run. Manager-level negotiating and timeout reporting therefore
remain unverified; the cause of the incomplete Xcode run was not established.

**Test-host isolation finding — November 27.** The Xcode action continued
after the tool wait was terminated and its later console log reports a passing
manager test. The experimental source was removed while that action was still
in progress, so the log alone does not establish which fixture source was built
or whether the silent-peer assertions ran. Do not count this as manager-level
silent-peer evidence. More importantly, the test-host log also shows the normal
Beakr application startup loading a non-fixture profile and starting Bonjour.
The channel fixture itself uses temporary profiles, but the hosted process is
not proven isolated from existing app data or the live local network. The log
does not establish whether existing data changed. Avoid further hosted runs until
the host startup and storage/network isolation are explicitly addressed; use
package tests and disposable resources in the meantime. R1's historical
acceptance and its evidence limitations remain unchanged.

**Isolated hosted-test follow-up — November 27.** The shared Beakr scheme's
Debug Test action now explicitly sets `BEAKR_ISOLATED_TEST_HOST=1`. In that
mode the host skips normal app-model construction, storage ownership and
content views, so their startup tasks do not run. A focused host-isolation test
passed, and its console log included the suppression marker without normal
app-startup or Bonjour markers. Build-for-testing passed. This applies to this
configured Debug Test action; other schemes, test plans, Release builds and UI
test launch behavior have not been validated. UI tests may require a separate
isolated configuration that intentionally starts their app under test.

With that host configuration, the focused app-manager mutual-TLS test passed
after a test-only connection suppressed outgoing capability frames. The manager
reported negotiating then unavailable, a channel open failed unavailable, and
an ordinary message was recorded afterward. The normal two-channel fixture then
continued. The host log again showed the suppression marker. Both nodes were
current test code, not a verified accepted-R1 build; the fixture used generated
identities and manually supplied connections and listener events. This is not
live-device, production Bonjour or accepted-R1 interoperability evidence. The
test-host correction does not retroactively establish whether prior hosted runs
changed user data.

The same focused mutual-TLS test now verifies that manager lookup returns no
route between controlled disconnection and reconnect. A retained old owner
rejects new sends both in that gap and after replacement, and neither attempted
body appears in the reopened Context store. The test passed; it does not model
a send already admitted before disconnection or all route-change races.

**Provisioning increment — November 26.** The app's Context attachment now
offers an explicit one-peer provisioning operation. It creates a network- and
peer-scoped in-memory grant, attaches the existing writer, requires a drain-result
callback, and withdraws that grant when the attachment retires. It rejects the
local node and a second attachment, and excludes recovery while provisioning is
in progress. The mutual-TLS app-manager fixture uses this operation and passed;
the focused recovery and one reported retirement parameter case also passed.
The operation is opt-in and is not yet connected to peer selection or a user
interface. Authentication, membership and capability remain independent checks;
this does not persist grants, add a wire format, or establish release acceptance.

The attachment can now explicitly recover a provision while LAN ownership is
free, preserving its drain-result callback with the replacement writer. The
focused app-runtime recovery test passed through a failed reopen, retry, two
new channels and a reported successful drain. Recovery remains caller-driven;
this does not surface failures in the product UI or recover a process-local
queue after process exit.

Route notifications and explicit provision drains now share one result-reporting
path. The app recovery fixture observed the initial save, an induced failure and
the successful explicit retry through the same callback; its focused Xcode test
and 15 package route tests passed. A reported save is local storage progress,
not a remote delivery acknowledgement.

The runtime attachment now admits result callbacks only from its current
writer while the attachment is active and not recovering. The focused recovery
test passed after checking that explicit late drains from a replaced writer and
from a retired attachment do not reach the callback. A callback admitted before
replacement or retirement may still finish later; the test does not establish a
callback-drain fence or UI lifecycle handling.

A separate gated app-runtime test now confirms the admitted-callback boundary:
runtime retirement completes while an already admitted callback is paused,
that callback can finish afterward, and a later drain from the retired
provision does not invoke it again. The focused Xcode test passed. Consumers
must account for that admitted callback; no callback-draining shutdown policy
or UI integration is established by this test.

A focused app-runtime test also passed when a drain-result callback explicitly
withdrew its own peer grant: the callback returned and subsequent channel
attachment failed unauthorized. This covers that reentrant operation without a
LAN route; it does not establish that all callback-driven lifecycle operations
are safe or provide remote closure confirmation.

The provisioned attachment now also exposes explicit peer-checked withdrawal.
It closes local channel states without claiming remote closure; repeating the
same withdrawal is harmless, and wrong-peer or retired requests are rejected.
The focused mutual-TLS app-manager test passed, including ordinary messaging
after withdrawal. This remains an internal operation with no production grant UI.

Proposed acceptance outcomes:

1. A network-scoped channel identity, participants and bounded lifecycle are defined and represented end to end. Both channels can coexist on the supported session/transport without mixing their data or permissions; closing one leaves the other usable. Duplicate create/close and invalid or stale channel IDs have defined results.
2. Only authenticated, authorized participants may create, join, send or close as allowed by the chosen contract. Reject wrong-network, nonmember, unauthorized, closed and unsupported-version requests without applying their data. Specify what happens if membership or permission changes while a channel is open.
3. Bound channel count, participants, message size and retained work; report capacity and persistence failures explicitly. State ordering, acknowledgement, duplicate and offline behavior without promising exactly-once delivery.
4. Specify and test disconnect/reconnect and restart. Either restore a persistent channel from trustworthy retained state or report it closed and require explicit recreation; do not claim restoration without evidence. Define what happens to queued work and permissions in the selected policy.
5. Demonstrate the real dispatch, admission, transport and storage boundaries using disposable two-node fixtures, plus focused component and compatibility tests. Distinguish controlled local evidence from any separately authorized live Apple-device validation; preserve R1's accepted evidence limits.
6. Preserve R1's accepted baseline and design R1.1 as compatible with R1 apart from its additional multi-channel capability, using a common network foundation. The current version-3 envelope rejects other schema versions and contains a channel kind but no logical-channel instance ID. Define and test exactly how existing R1 peers, identities, membership, trust, permissions, Contexts and saved data interact with R1.1; do not claim interoperability merely from shared models. Channel-instance features unavailable to an R1 peer must have explicit behavior. Wire-format decisions do not authorize deletion or migration of user data.

**Ownership and retirement in this target.** Channel state and any admitted durable operation need an unambiguous owning network/runtime and must not cross attachment or profile replacement. If this slice uses the existing profile Data actor and permits operations concurrent with profile retirement, resolve the observed admission/drain race sufficiently to prevent retirement overtaking admitted channel work, while preserving offline mailbox behavior. A production-wide exclusive inbox lease, replay-diagnostic presentation, simultaneous multi-network controller integration, and every general-purpose recovery mechanism are not automatically prerequisites; include a specific item only when the chosen slice actually depends on it, and record residual limitations. Existing standalone fixtures and actor-local checks are evidence for their tested scopes, not proof of an integrated multi-channel system.

**Evidence and decisions before implementation.** Existing [channel contract tests](../Tests/BeakrNetCoreTests/ChannelContractTests.swift) cover kind encoding and validation, Data/Control/Blackboard tests cover selected codec and authorization rules, and transport/relay tests cover selected handling of kinds. None of those establishes dynamic logical-channel creation or this end-to-end slice. Agree whether the milestone needs a user-facing channel workflow or a test-only workflow, whether the channels are persistent or explicitly recreated after restart, and the authorization and compatibility rules. Then map the existing code to those decisions and implement only the remaining gaps. Additional network-protocol selection, packaging changes, radio mesh, BPv7 and licensing remain later work.

**First working contract and model.** Start with a test-driven, two-participant, ephemeral Data-channel slice; no user-facing channel UI is assumed for the first proof. Treat a channel as scoped to a network and a unique instance, with a creator and one peer. Both participants must be currently authenticated and explicitly authorized by the eventual real policy; the creator opens and closes, either participant may send, wrong-network and nonparticipant traffic fails before delivery, and duplicate operations, limits and errors must be defined. Require bounded per-network channels, payload and retained work, and explicit backpressure. These are initial design choices, not a final permission or wire contract.

On a transport interruption, do not infer successful delivery or channel closure merely from disconnection. For the first proof, process restart closes ephemeral channels: further use fails until explicitly recreated with a fresh instance; queued data from a previous lifetime must not silently enter a new channel. Session/instance freshness, duplicate handling, reconnect, cleanup and stale-message rejection require concrete design and tests before that behavior can be claimed. Do not infer permanent closure at a remote peer merely from a local restart or an unacknowledged close.

The [test-only lifecycle model](../Tests/BeakrNetCoreTests/LogicalDataChannelModelTests.swift) exercises two isolated channels, bounded payload/counts, participant and network checks, independent close and a fresh empty model after restart. Its focused Swift package test passed on November 25. It supplies authorized nodes directly and has no actual authentication, network, wire encoding, storage, revocation, reconnect or durable generation protection; it is a design probe, not milestone completion. The version-3 envelope fixture and strict version rejection remain unchanged. Next, establish how the accepted R1 baseline is independently preserved and specify the R1.1 on-wire representation and compatibility decision before integrating real dispatch and delivery.

**R1/R1.1/R2 compatibility clarification — November 25, 2026.** The user's latest direction supersedes the earlier suggestion that R1.1 need not communicate with R1: R1 and R1.1 should be compatible, with multi-channel capability added by R1.1, and should share a common extensible network foundation. The user clarified that reworking R1's shared foundations as needed is acceptable. Preserve the accepted R1 behavior and recorded evidence while specifying and testing any changed implementation; historical acceptance is not a claim that later changes are already validated. The concrete interoperability and upgrade contract remains to be designed and demonstrated. R2 is later work; the user previously indicated willingness to break backward wire compatibility for R2 if R1 remains independent. The present workspace has one `Packages/BeakrNet/Package.swift`, on `main`, with extensive staged and unstaged post-R1 work; this observation does not establish a separate R1 package or identify which commit is the accepted baseline. Preserve existing work. This clarification does not itself authorize deleting data, publishing, committing or discarding workspace changes.

## Node and routing design guidance

Future networking work must follow [First-Class Node and Mesh Design Goals](Node-Identity-Routing-and-Relay-Principles-2026-10-30.md): device-neutral node roles, separate identity and routes, explicit relay authorization, and independent authority hosting and network participation. Its proposed work sequence does not alter existing release acceptance or authorize additional transport implementation.

## Proposed core feature priorities — November 20, 2026

This foundation-first ordering organizes the recent personal-network discussion. It is a proposed development order, not an approved release schedule or a requirement to finish each layer completely before beginning the next. Existing capabilities are foundations, not claims that all application-facing work is complete.

1. **Node identity, addressing, membership and trust:** preserve network-scoped identities, credentials and authority; distinguish identity, logical destination, route, reachability and permission. Define service and channel addressing with items 2–3.
2. **Core communication channels:** define Control, Data and Blackboard contracts independent of transport and higher-level services.
3. **Dynamic logical channels:** define authorized creation, participants, use, closure, lifetime, recovery and resource limits; begin with bounded Data exchange. The agreed initial direction scopes each logical channel to one network.
4. **Concurrent network participation:** independently manage enabled networks' trust, peers, queues, storage and recovery; distinguish participation from the network viewed or used to compose. Automatic startup versus explicit per-network controls remains open.
5. **Service and node capabilities:** distinguish supported capabilities, permissions and current availability for services across device types and execution constraints.
6. **Ownership, hosting and delegation:** define owner, creator, host, co-host and participant responsibilities, scoped grants and recovery. Whether co-host means administrator, alternative service host or both remains open.
7. **Connection and service monitoring:** extend existing status work with permissioned availability and performance measurements, defined freshness and bounded resource cost.
8. **Permissioned remote administration:** begin with authorized inspection, followed by scoped target-validated changes, safe retries, clear outcomes and local confirmation as appropriate.
9. **Gateways:** define service roles that retrieve or maintain external information, including access, output, storage, configuration and host availability, without assuming a Mac.
10. **Cross-network bridging:** explicitly authorize selected information movement between distinct networks, defining direction, provenance, filtering, replies, loop and duplicate handling, offline delivery and withdrawal. A bridge is separate from an external gateway.

A proposed first phase designs items 2–4 together and develops a bounded end-to-end slice: two authorized nodes create and use a Data channel with an explicit network boundary, while the application independently maintains participation in two networks. Verify isolation and independent recovery before extending the slice. This proposal does not authorize implementation or require a completed general channel framework.

Related design: [Channel Model](Channel-Model.md#channel-kinds-and-dynamic-logical-channels--november-20-2026), [Concurrent Participation](BeakrNet-Multi-Network-Planning-and-Discussion.md#concurrent-participation-discussion--november-20-2026), [Cross-network Bridging](BeakrNet-Multi-Network-Planning-and-Discussion.md#cross-network-bridging--november-20-2026), and [Node and Service Principles](Node-Identity-Routing-and-Relay-Principles-2026-10-30.md#personal-network-services-discussion--november-20-2026).

The [candidate per-network runtime ownership design](Network-Identity-Runtime-Inventory-2026-11-20.md#candidate-per-network-runtime-ownership--november-21-2026) separates displayed selection from independently owned participation. A [standalone participation controller](Network-Identity-Runtime-Inventory-2026-11-20.md#standalone-participation-controller--november-21-2026) now passes controlled lifecycle and display-selection fixtures; integration with real runtimes and the app remains proposed work.

The [proposed owning-profile authority transition and recovery contract](Network-Identity-Runtime-Inventory-2026-11-20.md#proposed-owning-profile-authority-transition-and-recovery-contract--november-21-2026) describes cross-store coordination, crash recovery, trust and compatibility boundaries beyond the existing authority-bundle installer. It is a design for review, not an implemented startup gate or a seamless transition for other members.

The selected initial authority-recovery direction is a non-mutating [surviving-key continuity assessment](Network-Identity-Runtime-Inventory-2026-11-20.md#selected-first-authority-recovery-direction-surviving-key-continuity--november-22-2026), conditional on an independently trusted authority anchor and generation. The anchor's custody and rollback protection remain open; this direction does not authorize automatic hosting, key replacement or live recovery.

## Cross-cutting network robustness — November 20, 2026

The user confirmed a robust network is the primary development goal; applications follow. These are evaluation areas, not a claim that existing components are absent or a request to rebuild them. Preserve the accepted R1 scope and use existing implementation and evidence.

1. **Contract and failures:** specify behavior for offline nodes, clock disagreement, full storage, route changes and interrupted operations; distinguish delivery, acceptance and processing without promising exactly-once network delivery.
2. **Identity and authority recovery:** specify device or authority-key loss, replacement, ownership transfer, renewal, revocation and co-host failure without creating conflicting authorities.
3. **Discovery and routes:** discover and authenticate eligible peers, handle stale observations and multiple routes, choose permitted paths and recover independently; discovery is not identity proof.
4. **Durability and storage:** bound queues and retention; specify expiry, deduplication, pressure, cancellation, interrupted writes, cleanup and restart recovery.
5. **Versioning and compatibility:** negotiate versions and capabilities, diagnose unsupported peers, and define safe mixed-version upgrades and downgrade behavior. Record interoperability limits explicitly.
6. **Path security:** specify hop-by-hop versus end-to-end protection, intermediary visibility and modification, and trust boundaries across relays, gateways and bridges.
7. **Resources and platforms:** bound connections, energy, memory, storage and radio use; model platform execution opportunities and background limits without promising continuous availability.
8. **Observability:** distinguish discovery, authentication, authorization, routing and delivery outcomes, with actionable privacy-safe diagnostics.
9. **Testing and interoperability:** use repeatable multi-node tests for loss, delay, outages, restarts, mixed versions, revocation and competing routes; test claimed standards interoperability against other implementations where applicable.
10. **Configuration and mistakes:** define safe defaults, scope, confirmation and recoverability for network removal, host shutdown, identity reset and authority replacement.
11. **Time and ordering:** specify clock-skew assumptions for credentials and expiry; use causal or version information where concurrent changes cannot safely rely on wall clocks.
12. **Node and service lifecycle:** distinguish configured, permitted, running and reachable states, with explicit supervision, shutdown and recovery per network.

Next planning step: inventory each area against current code, documented contracts and tests, identifying established scope, evidence limits and actual gaps before selecting implementation. The inventory itself does not reopen accepted R1 results or authorize destructive live tests. Design of channel semantics and concurrent participation can proceed based on the inventory; no new universal protocol or standards API is assumed.

## Initial workspace review and proposed inventory — November 20, 2026

The initial review found substantial existing foundations: network profiles and identities, membership and trust maintenance, authenticated LAN and relay components, persistent delivery facilities, and Control, Data and Blackboard modules. Corresponding test suites exist. Their presence is a starting point for tracing actual contracts and evidence, not proof that every proposed scenario is covered. This review was not a complete code-to-test inventory and did not run tests, builds or live device interactions.

The documented application boundary is currently one selected messaging and presence runtime, alongside multiple saved networks and independently hosted authorities. Concurrent isolated messaging participation remains a design goal. Control, Data and Blackboard have existing foundations; independently identified and authorized logical channel instances and their full lifecycle remain proposed work. A cross-network bridge has its own authorization and provenance requirements and is distinct from an external gateway. Existing Shared Status and foreground monitoring work provide bounded service examples, subject to their recorded evidence limits; live monitoring and UI verification remain pending.

Starting plan: perform a read-only inventory of network identity and runtime ownership. The [initial identity and runtime inventory](Network-Identity-Runtime-Inventory-2026-11-20.md) records the first source and test review and identifies the next trace. Trace one saved network through identity, membership, trust, storage, runtime creation, discovery and messaging; then examine a second profile and selection changes. Identify which boundaries are already network-scoped and which application decisions assume one selected runtime. Follow with channels and delivery through those boundaries, then assess the proposed two-network/Data-channel slice. Record a compact linked inventory and candidate next steps; implementation and live testing require separate authorization.

Proposed inventory approach:

1. Start with network-scoped identity, membership and trust, runtime ownership and network isolation. Trace those boundaries through storage, routing, delivery, channel kinds and proposed logical instances. Examine the shared boundaries of concurrent participation and logical channels before selecting implementation.
2. For each requirement, record its scope, current owner and code, documented contract, specific test or operational evidence, evidence limits, and actual gap or unresolved decision. Examine what tests establish; a test filename alone is neither a passing result nor proof of live interoperability.
3. Track adjacent concerns: node and service capabilities and roles, monitoring, remote administration, external gateways, explicit bridging, transport-specific capabilities and future standards-compatible APIs, security, compatibility, recovery, resources, diagnostics and multi-node testing. The initial focused pass is not an exhaustive audit of these areas.
4. Use the findings to identify reusable components, prioritize decisions and propose bounded increments, including whether the two-network/Data-channel slice is appropriately scoped. Do not assume a new universal protocol, standards API or replacement foundation.

R1 remains accepted within its documented scope and [evidence limitations](R1-Issues.md#accepted-r1-evidence-limitations). The inventory is planning work, not an implementation authorization, a new R1 acceptance gate or permission for destructive live tests. Preserve existing work and avoid repeating accepted checks without a specific reason.

## Dynamic channel design discussion — November 20, 2026

The user identified Control, dynamically allocated Data channels and Blackboard as core communications capabilities independent of higher-level monitoring, administration and gateways. The [channel model](Channel-Model.md#channel-kinds-and-dynamic-logical-channels--november-20-2026) records the distinction between existing semantic channel kinds and proposed independently identified, authorized logical instances, open lifecycle and network-scope decisions, and a bounded Data-channel vertical slice. Design alongside concurrent network participation; neither the proposed sequence nor a separate administrative channel kind is approved implementation. The milestone narrative below includes historical descriptions of work subsequently marked complete; consult each milestone's status and current code before inferring a missing implementation.

## Current baseline

BeakrNet already preserves explicit Control, Data, and Blackboard channel identity through encoding, queueing, relay and LAN delivery, route handoff, acknowledgement, duplicate suppression, expiry, and capability negotiation. The relay protects bounded Control capacity without starving application traffic. Authenticated sessions survive relay-to-LAN-to-relay changes without changing the envelope or repeating an accepted application operation.

The missing layer is typed meaning above the envelope:

- Control needs stable payload schemas and dispatch rules, including advisory authenticated peer-lifecycle transitions.
- Data needs an application messaging contract, correlation, authorization, and durable node-side delivery state.
- Blackboard needs a replicated-state model, repository contract, synchronization protocol, and explicit conflict behavior.

The relay must continue treating application payloads as opaque. Transports carry envelopes and enforce negotiated limits; they do not decode application Data or Blackboard state.

## Ordering and dependencies

```text
Milestone 6: Typed Control protocol
        ↓
Milestone 7: Application Data protocol
        ↓
Milestone 8: Blackboard replication
        ↓
Milestone 9: Reliable large Data transfer
        ↓
Milestone 10: Host API, storage, and lifecycle integration
        ↓
Milestone 11: Production operations

Milestone 12: Additional transports and federation
    begins only after an explicit product decision
```

Control comes first because Data and Blackboard synchronization require common error, cancellation, pressure, and synchronization-hint behavior. Ordinary Data comes before large transfers so correlation, authorization, idempotency, and persistence are proven without chunking complexity. Blackboard follows the ordinary Data boundary but keeps its own semantic channel and repository.

## Cross-cutting rules

Every milestone must preserve these constraints:

- A channel is semantic identity, not a priority class or payload-size class.
- Compact and full representations remain the same logical operation when they represent the same content.
- Transports never reclassify a channel or interpret application payloads.
- Exactly-once network delivery is not promised. Stable IDs, acknowledgement, durable deduplication, and idempotent application operations provide effectively-once acceptance where required.
- Authorization is checked after authentication and before application dispatch or state mutation.
- Unknown payload versions fail explicitly and do not partially mutate state.
- Payload contents, credentials, keys, and private state stay out of diagnostics by default.
- Deterministic clocks, schedulers, repositories, and transports remain injectable for tests.
- New wire formats require canonical encodings, independent versioning, size bounds, and golden fixtures.

### Application state follow-up

Consolidate application connectivity decision-making after Release 1 stabilization. Transport lifecycle, authenticated-peer presence, network availability, and transition timing should feed one authoritative state reducer; sidebar, mailbox, member, status, and accessibility presentations should consume shared semantic labels and styles instead of maintaining parallel mappings.

### Network colour model — agreed and implemented November 9

User approved local operational health independent of peer presence: green for ready with zero peers or connected; blue for starting/reconnecting/discovery; red for unavailable, failed or Local Network permission denied. Saved networks not selected for messaging remain grey. Device counts continue to report peer presence separately. Authority hosting remains independently blue when running.

Mac and iPhone now share one colour mapping for network and status presentations. Network Status information and the no-peer explanation reflect this model. Existing state transitions and the 15-second initial discovery settling interval are unchanged. Both platform builds passed; live visual check pending.

### Authority-managed capability follow-up

After Release 1 stabilization, preserve the authority-owned policy, member capability, and negotiated-configuration boundaries described in [Authority-Managed Network Capabilities](Authority-Managed-Network-Capabilities.md). Custom compression and encryption providers remain deferred until their provider contracts, trust requirements, negotiation, compatibility testing, failure behavior, and administrative interface are explicitly designed.

### Mac Network Parameters window placement — completed November 9

User confirmed that View Parameters retains resized width and height across close/reopen and a full application restart, while opening beside the live right edge of Column 1 and top-aligned with the main window. Placement is constrained to the main display's usable bounds. This supersedes the earlier proposal for vertical centring and recalculating content-based height on each opening. Content remains scrollable as the device list grows. Settings retains its accepted resizing and relative-placement behavior.

### Post-R3 authority-state invalidation

Replace latency-sensitive authority polling with a lightweight authenticated invalidation event. When network-wide authority state changes, including a network rename, the authority sends connected members only the Network ID and newest signed-state generation. A member whose stored generation is older fetches and verifies the complete signed membership and revocation state before changing local application state. The notification is advisory and must never directly authorize or apply a name, role, service policy, membership, or revocation change.

Connection establishment must also exchange the current authority-state generation so an offline member refreshes immediately after reconnecting even when it missed the original notification. Periodic authority refresh remains a fallback safety net.

Required post-R3 test cases:

- A connected member learns of a network rename within seconds, fetches the newer signed generation, and updates the name without changing Network ID or active-network selection.
- An offline member misses the notification, reconnects, detects the generation mismatch during authenticated session establishment, and fetches the new name.
- A current or future-generation notification does not mutate application state until the corresponding signed authority snapshot is fetched and verified.
- Duplicate and stale notifications are idempotent and do not trigger repeated state changes or downgrade the stored generation.
- Malformed, unauthenticated, wrong-network, and unauthorized notifications are rejected without fetching or mutating state.
- A notification for one Network ID cannot refresh or rename another saved network.
- If notification delivery fails, startup, reconnection, manual Refresh, and periodic maintenance still converge on the current signed authority state.

## Milestone 6: Typed Control protocol

Define canonical, versioned payloads for the reserved Control namespace and a bounded codec/dispatcher. The initial implemented vocabulary should cover delivery acknowledgement, session liveness, queue pressure, synchronization hints, advisory peer lifecycle, and protocol errors. Capability and protocol negotiation remain authoritative in the authenticated LAN handshake; an envelope may report or request renegotiation but cannot override the signed transcript. Route availability and peer-lifecycle notices remain advisory and never authorize a route.

Implement this milestone as the platform-neutral `BeakrNetControl` target within the existing BeakrNet Swift package. `BeakrNetControl` depends only on `BeakrNetCore`; it is not a separate Xcode application project and must not import Apple UI, networking, or Keychain frameworks.

The milestone should provide:

- A versioned Control payload discriminator and canonical encoding.
- Typed payloads rather than payload-type strings with unvalidated bytes.
- Source, destination, session, and payload consistency validation.
- A dispatcher that separates protocol handling from application callbacks.
- Unknown-version and unsupported-message responses without reflection or amplification.
- Per-message authorization and rate/resource bounds.
- Acknowledgement integration without creating acknowledgement loops.

Exit criteria:

- Every reserved Control payload has a concrete schema or is explicitly reserved and rejected.
- Malformed, oversized, unauthorized, replayed, and unsupported Control payloads fail closed.
- Control traffic still cannot be durable or carry application state.
- Mixed Control/Data/Blackboard traffic preserves bounded fairness through relay and LAN handoff.

## Milestone 7: Application Data protocol

**Status: Complete.** Implemented by the platform-neutral `BeakrNetData` target with canonical typed messages, bounded dispatch, durable outgoing and incoming state, restart-safe idempotency results, explicit cancellation, and unchanged relay/LAN retry behavior.

Add the application-facing reliable message boundary above raw envelopes. Begin with bounded messages and request/response; do not add chunked files or live media yet.

The milestone should provide:

- Namespaced, versioned application operation identifiers.
- Typed message, request, response, cancellation, and application-error metadata.
- Correlation IDs distinct from Message ID and Session ID.
- Authorization before dispatch and idempotency keys for mutations.
- Durable outgoing node queues and durable incoming deduplication records across restart.
- Explicit deadlines, cancellation behavior, backpressure, and bounded response sizes.
- An application handler protocol that does not expose transport selection.

Exit criteria:

- A request can start on one authenticated route, retry unchanged on another, and produce one application mutation and one correlated response.
- Restart tests preserve pending work and incoming deduplication.
- Unknown operation versions and unauthorized operations produce bounded failures without invoking handlers.
- Control remains responsive under sustained Data load.

## Milestone 8: Blackboard replication

**Status: Complete.** Implemented by the platform-neutral `BeakrBlackboard` target with canonical synchronization, causal multi-value records, explicit conflicts, authorized durable repositories, generation-bound compaction, bounded subscriptions, and route-independent operation identity.

Define Blackboard as replicated application state rather than a differently prioritized Data message. Begin with a small, generic repository and synchronization laboratory before selecting product-specific schemas.

The design gate must settle:

- Space, record, replica, operation, and subscription identifiers.
- Snapshot and operation-journal canonical formats.
- Causal metadata and compaction boundaries.
- Per-space membership and read/write authorization.
- Conflict representation and resolution ownership.
- Retention, tombstones, attachment references, and storage limits.

Wall-clock last-write-wins must not become the implicit conflict policy. If the first model cannot merge concurrent edits safely, it must retain an explicit conflict for application resolution. Clock values may support diagnostics and retention, but must not silently determine authorship or causality.

The first implementation should support named spaces, deterministic snapshots, incremental synchronization from a known cursor or causal frontier, offline operations, duplicate operation rejection, explicit conflicts, subscriptions, and restart-safe repositories. Attachments remain references to Data transfers rather than Blackboard blobs.

Exit criteria:

- Two replicas can edit offline, reconnect in either message order, and converge or expose the same explicit conflict.
- Snapshot plus journal recovery produces the same canonical state as uninterrupted operation.
- Unauthorized space access, rollback, invalid causal metadata, and compaction-boundary mismatches fail closed.
- Synchronization survives relay/LAN handoff without changing operation identity.

## Milestone 9: Reliable large Data transfer

**Status: Complete.** Implemented by `BeakrNetTransfer` with canonical manifests and chunks, SHA-256 verification, bounded restart-safe staging, resume ranges, sender backpressure, cancellation, expiry, storage-pressure cleanup, verified publication, and route-handoff continuation.

Extend Data with bounded transfer manifests and chunks after ordinary messaging is stable. This milestone covers downloadable files and store-and-forward media, not live audio or video samples.

The milestone should provide content length and digest commitments, bounded chunks, resume offsets or chunk maps, staging storage, integrity verification before publication, cancellation, progress, backpressure, expiry, storage-pressure handling, and garbage collection. Control traffic must continue progressing during transfers.

Exit criteria include interruption and restart recovery, corrupt- and duplicate-chunk rejection, storage-limit enforcement, cancellation cleanup, final digest verification, and successful continuation across route handoff.

## Milestone 10: Host API, storage, and lifecycle integration

**Status: Complete.** Implemented by `BeakrNetHost` with application-facing service contracts, ordered durable recovery, lifecycle and permission degradation, storage-pressure admission, trust maintenance, synchronization state, atomic checkpoints, and privacy-safe diagnostics.

Expose supported application concepts rather than requiring applications to construct envelopes. Define repository protocols and host coordinators for messages, Blackboard state, transfer staging, pending work, credentials, and diagnostics. Add foreground/background lifecycle hooks, visible synchronization state, and privacy-safe diagnostic export.

Apple background execution and notifications are hints and bounded opportunities, not guaranteed delivery. APNs must trigger a refresh; it must not carry authoritative Blackboard state. UI work should consume these APIs but remain outside BeakrNetCore.

Exit criteria include process termination and relaunch, device lock, background-task expiration, denied Local Network and notification permissions, storage pressure, credential renewal during queued work, and deterministic recovery of user-visible state.

## Milestone 11: Production operations

**Status: Complete.** Implemented by `BeakrNetOperations` with validated deployment configuration, secure custody requirements, deterministic layered rate limits, bounded privacy-safe audit and telemetry, integrity-committed backup verification, atomic restore activation, custody readiness, and fail-safe rollout drills.

Turn the existing protocol boundaries into a deployable service profile. This includes authority-key custody, enrollment and revocation HTTP hosting, service authentication, rate limits, abuse controls, backups, audit retention, privacy-safe telemetry, operational dashboards, deployment configuration, and selection of the offline revocation grace window.

Development PSKs and filesystem authority keys are prohibited in the production profile. Deployment tests must cover key rotation and recovery drills, restore from backup, endpoint overload, clock disagreement, stale revocation state, partial rollout, and rollback without weakening trust rules.

## Milestone 12: Additional transports and federation

WatchConnectivity, Bluetooth Low Energy, Wi-Fi Aware, specialized real-time media, and relay federation remain independent decision-gated projects. Each must declare capabilities and carry the existing authenticated envelope/session model without inventing a parallel identity system.

A transport should be added only when a concrete product scenario requires it and the laboratory can measure reachability, payload size, background behavior, energy use, ordering, and handoff. Relay federation additionally requires loop prevention, metadata minimization, administrative trust, and store-and-forward ownership rules.

## Explicit non-goals for Milestones 6–8

- No general mesh or relay federation.
- No WatchConnectivity, Bluetooth Low Energy, or Wi-Fi Aware implementation.
- No live-media packet transport.
- No rule engine, MCP surface, Siri/App Intents layer, or public Internet API.
- No product-specific Blackboard schema or automatic conflict resolution without an approved policy.
- No weakening of authentication, revocation freshness, envelope bounds, or route eligibility to simplify application protocols.


## Minor feature request: authority hosting status in Networks — November 7, 2026

Status: implemented November 9, 2026; Mac build passed. Visual confirmation pending; not an additional R1 acceptance requirement.

User reports that per-network Authority Hosting status is currently visible only in app Settings, not in View Parameters (Network) from the Networks list. Request: make stopped/running hosting visible through the existing authority icon on each network row, potentially using a slash for Stopped.

Proposed presentation for implementation review: normal authority icon for Running, slashed icon for Stopped, a distinct warning for Unavailable/failed, and a subtle progress indication for Starting. Provide a tooltip/accessibility label such as “Authority hosting: Stopped.” Also consider exposing the same read-only status in View Parameters (Network). Exact symbols and transitional presentation remain design details, not implemented behavior.

Scope the indicator to known local authority hosting on this Mac; a client cannot infer that an authority is stopped merely from failed reachability. Preserve the distinction between authority ownership, hosting availability and messaging connectivity. Keep messaging colour/presence independent; displaying status must not start/stop hosting or switch networks. This request does not add Host/Co-Host service roles or simultaneous messaging/presence networks.

November 9 implementation: the Networks settings sidebar now reuses the local authority hosting indicator already present on main network rows. Stopped adds a slash, running stays green, starting/stopping pulse orange, and failure uses a red warning. Missing observed state is Checking rather than Stopped. The independent Mac Network Parameters window includes the same read-only indicator with text. Tooltips and accessibility labels describe the local hosting state. No hosting actions or messaging semantics changed. My Mac BuildProject passed19:28:27; live visual confirmation remains pending. The preceding proposal records the original request.

November 9 visual follow-up: user confirmed the hosting state display and checkmark-before-authority order. The accepted authority symbol is now person.badge.key.fill (green running) and person.badge.key (muted outline stopped), replacing server.rack and the custom slash. Transitional and failure presentations retain their state semantics.


## Feature proposal: reset semantics and recovery — November 9, 2026

Status: recorded for design review; no reset behavior or implementation authorized. “Factory Reset” is a working name, not a defined operation. User identified its meaning and consequences as important enough to resolve before implementation.

Review alongside the broader application Settings and main-window information architecture. Decide whether distinct actions are needed for restoring application preferences, clearing remembered-device metadata, resetting a device's local Beakr state, and retiring an owned network/authority. These are candidate scopes, not approved reset modes.

The design must specify:

- Exactly which settings return to which defaults, and how defaults change across app versions.
- What happens to profiles, network memberships, device identities, keys/certificates, authority ownership and hosting, saved permissions, remembered devices, message history, attachments and pending work.
- Whether each effect is local only or requires a coordinated network action; deleting local credentials must not be described as revoking remote membership or removing remote copies.
- Backup/export, recoverability, re-enrollment and consequences for other devices when this device owns an authority.
- Preview and confirmation of the exact affected scope, plus behavior after cancellation, interruption or partial failure.
- Clear names and placement that distinguish preference restoration from destructive data or identity removal.

Do not infer a destructive factory-reset action from this feature entry. Resolve the product contract and review it before implementation; existing profiles, permissions and history remain untouched.

## Deferred review: network parameters, duplicate pages, and trust recovery — November 9, 2026

User explicitly deferred this work until tomorrow (November 10). Review Settings/Networks and independent View Parameters together before further implementation. They duplicate network/device/authority information but differ in hosting controls and local-device health presentation.

The R1-E8-Test message “saved trust information has expired” maps to LANHandshakeError.staleRevocationSnapshot, not necessarily device certificate expiry. The revocation snapshot freshness limit is 24 hours plus allowed clock skew. Current UI does not expose the specific snapshot generation/expiry timestamps. Show which information is stale, the issuing network authority, last update, expiry, and an appropriate direct recovery action. Distinguish starting local authority hosting from refreshing signed trust data; do not imply missing peers caused this failure. Recovery has not been live-confirmed in this sequence.

User accepts the network disclosure group's multi-row highlight as useful context for network, authority and devices. Do not narrow it as an unsolicited correction. Existing icon, colour and window behavior changes remain in place. No further parameters redesign or trust-recovery implementation authorized for tonight.

November 9 later clarification: user reconsidered the grouped network selection after seeing its active blue highlight. Network-only header selection is now implemented with separate disclosure control and child rows (Mac build passed21:27:29; visual check pending), superseding the earlier instruction to retain the grouped highlight. This does not reopen the deferred parameters/trust review.

## Settings consolidation — November 10, 2026

The user authorized the first UI migration, superseding the November 9 deferral of duplicate-page work. Implemented a two-column local Settings window: This Device, Networks, Services. Networks provides instance disclosures with shared parameters, devices, registration and hosting controls. Main-window View Parameters opens that same Settings destination; the independent Mac parameters page is removed. Services > Messaging uses the existing single selected messaging network. Device membership/identity stays within its network context.

Mac and iPhone builds pass; visual review and live menu-latency verification are pending. Preserve existing Settings window alignment and resizing. Review repeated View Parameters requests while Settings is already open, disclosure layout at narrow sizes, and all existing creation/join/hosting actions. The menu-time selection mutation has been removed as a suspected contributor to popup delay, not a measured fix.

Later steps: deeper-panel toolbar history; explicit Local/Remote target selection and capability-dependent remote controls; specific trust freshness/issuer/expiry and recovery presentation. Remote configuration and trust protocol changes are not implemented. Reset semantics remain a design proposal only.


## Automatic network credential recovery — November 17, 2026

User authorized the credential recovery core and UI changes, superseding the earlier deferred trust-recovery work. Selecting a messaging network now prepares its credentials and starts its locally owned authority when needed. Automatic retries respect a persisted explicit Stop Hosting; explicit messaging selection or Start Hosting can restart it. Selecting another network does not stop existing authorities. Member devices never start a local authority for a remotely owned network.

Credential recovery coalesces attempts, cancels/drains on profile changes and backgrounding, and retries transient authority unavailability with capped backoff (2–30 seconds), foreground and path recovery. Existing valid signed caches remain usable. Expired or revoked access and invalid signed records remain fail-closed; refresh does not grant permissions. Missing or expired transport certificates use the existing authenticated enrollment flow. Ordinary LAN restart failures retain their existing recovery behavior.

Mac and iPhone network panels now expose Refresh Network Credentials, specific preparation/waiting/authority-stopped/authority-failed/expired/revoked states, authority identity, access and device-certificate expiry, and signed revocation record update/freshness dates. Details currently describe the selected messaging network. Network header status takes precedence over generic Connection failed. Existing pencil edits, Network ID alignment and service selection presentation are preserved.

Validation: 12 package hosting/preferences tests passed. Isolated iOS simulator recovery/regression selections passed (11 executions plus the additional unavailable-endpoint test). The broader application suite initially had 86/89 passing; two relevant regressions were fixed and passed focused reruns. The unrelated inboxSaveFailureRetainsSenderQueue persistence assertion passed on targeted rerun without modification. Final iOS simulator build-for-testing, physical iPhone destination build (18:27:33), and My Mac build (18:27:49) passed. Scoped source diff whitespace check passed. Xcode destination restored to My Mac. No live app launch, live credential mutation, or physical-device recovery validation performed; live startup recovery and UI review remain pending.
