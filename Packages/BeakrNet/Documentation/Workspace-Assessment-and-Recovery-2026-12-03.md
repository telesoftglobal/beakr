# Workspace assessment and recovery priorities — December 3, 2026

This is a workstream assessment, not a line-by-line audit of the entire working tree. Preserve staged, unstaged and untracked changes, live identities and all existing recovery copies. R1 remains accepted within its documented limits.

## Current evidence

XYZ's existing approved iPhone renewal was recovered. The iPhone displayed access expiry January 1, 2027 at 12:22 AM and certificate expiry January 1 at 3:27 PM, saw the Mac online, and the user confirmed messaging in both directions. The focused `joiningMembershipInstallationIsIdempotent` test passed on an iPhone 17 simulator, including an expired other member and rejection of an expired joining credential. This is not proof of automatic renewal.

A workspace copy was created at `/private/tmp/beakr-workspace-backup-20261203-tWInCl/Beakr`; a checksum comparison of regular files and symbolic links found no differences at that time. Temporary storage is not durable. The copy does not include external app data or Keychain identity material. Existing recovery copies remain untouched.

## Workstreams

| Work | Status and remaining boundary |
| --- | --- |
| Automatic credential renewal | Signed requests, verification, scheduling, persistence, ownership and recovery have prototypes and focused tests. They are not an integrated production workflow. Shared trust ownership, protected checkpoints, policy, compatibility, Keychain integration and session handoff remain open. Keep automatic renewal disabled. |
| R1.1 logical Data channels | Controls and model actions have two-channel, independent-close, saved-data, mutual-TLS and Bonjour fixture evidence. Production Keychain and discovery together, physical devices, crash recovery and durable remote acknowledgement remain unestablished. Scope and acceptance remain open. |
| Profile lifecycle and storage | Admission, cancellation, ownership, startup consistency and removal changes have targeted tests. Mailbox operation admission and draining at retirement remain a documented integration question. |
| Messaging and Shared Status | Existing R1 messaging is accepted within recorded limits, and XYZ's live exchange works. Shared Status has separate acceptance and limits. Do not repeat accepted checks without a specific reason. |
| Concurrent participation and future protocols | A standalone participation controller and designs exist. App messaging and presence still center on one selected network; concurrent participation, bridging and later protocol profiles are future work. |
| Workspace | The working tree contains extensive staged, unstaged and untracked work. Preserve all of it. `git diff --check HEAD` reported a trailing blank line at the end of `R1.1-Compatibility-Design-Proposal.md`. |

## Recovery package characterization — December 12, 2026

The `recoveryPackageIsNotNetworkBound` disposable test passed: two independently created trust states with the same environment and generation both accept the same recovery package when their callers supply the same trusted recovery key. The signed package does not identify a network or the prior authority. This demonstrates a conditional cross-state replay risk if a recovery key is trusted for more than one applicable state; it does not establish that such a key is configured for XYZ. A versioned network-bound recovery contract and independently trusted rollback baseline remain design work. No live network, existing identity or Keychain item was used.

### Candidate network-bound recovery contract

This is a review proposal, not a supported restore procedure or a change to version 1. A future recovery authorization should sign a distinct protocol version and domain, the intended network ID and environment, an independently established recovery-key identity and authorization epoch, the expected prior authority and trust generation, a strictly newer target generation, the replacement authority public key and ID, a unique recovery operation ID, and a bounded validity interval. Canonical encoding must bind every field, including version; unknown versions and mismatches fail closed. Decide whether the expected prior authority is mandatory when it is irretrievably lost; do not use an unverified value merely to satisfy the field.

The verifier must obtain the expected network, authorized recovery public key, current authorization epoch and minimum accepted generation from a separately trusted baseline, not from the package being verified. Compare the signed prior state with that baseline and reject conflicts, stale generations, revoked recovery authorization and ambiguous provenance. A generation number stored only in the same rollbackable backup does not prove freshness. The baseline's enrollment, secure storage, distribution, loss, update, revocation and offline availability remain unresolved product and security decisions; signatures alone cannot create those guarantees.

On interruption, retain evidence and prevent competing authority owners from publishing conflicting generations. A future installation must define ownership and draining, persistent intent before irreversible operations, idempotent retry of the exact operation, crash recovery for key custody and trust updates, and explicit handling of divergent peer state. Do not automatically overwrite newer state or assume an unavailable key is absent. There is no claim that the existing advisory lease, Keychain access, backups or app startup implement this contract.

Disposable acceptance cases should cover the same recovery key used for two networks; changed network, environment, prior authority, baseline, generation or key; replay, expired authorization and revocation; corrupted or unsupported encodings; two competing owners; interruption at every durable transition; and missing or rolled-back baseline. Test independent processes and actual signed hosts where relevant, with generated identities and temporary stores. Compare usable recovery after total device loss against split-brain prevention and key-custody risks before making a product decision. No live XYZ data or credentials are needed for these tests.

## Recovery-point inventory

Source inspection, without accessing secret values or modifying live data:

- `AuthoritativeNetworkCreator.authorityBundleURL` resolves a profile-specific `Beakr/Authorities/<profile-id>` directory under the app's user-domain Application Support directory. Sandboxing and the running app identity determine the actual container location; do not infer or overwrite a live path from this description.
- `AuthoritySecretStore` stores authority signing key, certificate-authority key and TLS password in Keychain; newly added entries request `AfterFirstUnlockThisDeviceOnly`. The node signing key requests the same attribute. On macOS, these queries do not explicitly select the data-protection Keychain. Apple documents that accessibility attributes apply to generic-password items in that implementation when data-protection Keychain or synchronization is selected, and that macOS `SecItem` otherwise defaults to the file-based Keychain. The effective protection and migration behavior of existing Mac items must therefore be measured, not inferred from the requested attribute. The code does not establish a portable export or successful restoration on another Mac.
- `DevelopmentAuthorityConfigurationStore` splits profile configuration between Keychain credentials and `UserDefaults`. Profile trust snapshots, enrollment checkpoints, profile and Context registries, message stores, authority bundle and preferences also need coherent treatment; a workspace copy is insufficient.
- A consistent recovery point must account for active writers, version and authority identity, signed membership/revocation generations, profile-to-Context bindings, permissions, secure handling and rollback. Copying independently while writers run or restoring old authority state could create inconsistent or stale state. Do not restore, export keys, stop hosting or operate on XYZ as a fixture without a defined and separately reviewed procedure.
- No portable live-authority backup or restore has been demonstrated by this inspection. Test any procedure with a disposable authority and identity before claiming recoverability. The durable workspace-backup destination remains to be selected.

## Recommended order

1. Preserve a durable workspace copy and establish a separately tested authority-data and identity recovery strategy. Do not overwrite existing backups.
2. Define and prove one shared authority/profile trust ownership and startup-recovery boundary with disposable stores and competing writers before connecting renewal.
3. Resolve renewal authority policy, version compatibility, durable installation, certificate/session handoff and scheduling. Test expiry, interruption, revocation, outage and retry on disposable networks before physical-device validation.
4. Agree the R1.1 two-channel release contract and close only its relevant evidence gaps.
5. Plan concurrent network participation after its ownership and isolation requirements are defined.

## Initial ownership map for renewal

- Embedded authority, `NetworkBootstrap`, authority server and credential tool call `AuthorityTrustStateCoordinator.open`; the exclusive opening path is separate and its adoption is not established for those production callers. Existing characterization demonstrates stale separately opened coordinators can overwrite one another. A lease must have a stable identity outside replaceable bundles, span rotation and handoff, and be used by every cooperating writer; old or noncooperating binaries remain a compatibility problem.
- The application joining installer writes membership, revocation and configuration in sequence. Bootstrap, explicit refresh and LAN startup independently access the same trust artifacts. The configuration store splits Keychain and preferences, so a file lock alone does not make the whole tuple atomic.
- LAN startup opens a membership directory and revocation store and retains long-lived in-memory controllers. A replacement must coordinate and drain these owners, not merely replace files. Existing process-local profile and maintenance coordination does not exclude other processes or uncoordinated writers.
- Before production integration, define acquisition before opening mutable state, a stable profile-bound lock root, protected durable recovery checkpoints, cancellation and failed-drain ownership retention, an explicit running-controller handoff, and a policy for older binaries. Use deterministic disposable fixtures for competing open/write, restart at each commit boundary, failed writes, cancellation and stale generation. This map is a starting point, not a claim of enforcement.

References: [renewal progress and limits](Automatic-Credential-Renewal-2026-12-02.md), [next milestones](Next-Milestones.md), [runtime inventory](Network-Identity-Runtime-Inventory-2026-11-20.md), and [channel workflow](R1.1-Grant-Withdrawal-Workflow-Note.md).

## Bounded authority ownership contract — initial source trace

This is a proposed contract and disposable-test plan, not a production guarantee. Source inspection identified these distinct entry points:

| Entry point | Observed behavior requiring coordination |
| --- | --- |
| `EmbeddedAuthorityNode.start` | Runs rotation recovery before reading the manifest and opening the unleased trust coordinator; it refreshes revocations immediately after opening. Ownership must cover recovery and the entire active coordinator lifetime, including orderly shutdown. |
| `NetworkBootstrap` | Creates and populates a trust ledger in a staging bundle and then moves the bundle to its final location. Ownership must cover creation, destination admission and promotion; a lock inside the moved bundle is insufficient. |
| `AuthorityKeyRotationInstaller` | Stages replacement metadata and a new ledger, then promotes multiple files during recovery. The same authority owner must span key custody, all stages, promotion and recovery, with explicit failure retention and no running stale coordinator. |
| `BeakrNetAuthorityServer` | Opens an independently supplied ledger path and serves using a long-lived coordinator. |
| `BeakrNetCredentialTool` | `trust-approve` and `trust-remove` open a caller-supplied ledger and mutate it. A tool must use the same stable authority identity and owner as the host, or refuse the operation. |

The current `openExclusively` is internal, optional, and protects only participants that use the same lock file. `open` remains public and unleased. The lock rejects symlink leaf files and unexpected hard-link counts at open, but a replaced ancestor or lock inode, differently chosen root, older binary, or direct file writer can defeat its assumptions. Do not present it as a production-wide lock.

The disposable `replacedAuthorityLockFileCharacterization` test passed on macOS: moving the locked file aside and opening the original pathname permits a second lease while the first remains held. Each inode independently rejects another cooperating lease. This confirms the documented replacement limitation; it is not a fix or evidence that the live lock directory can be replaced.

The disposable `exclusiveCoordinatorExcludesSeparateProcess` test passed on macOS. A real experimental exclusive coordinator held the lease before and after a ledger rename while a separate cooperating process failed to acquire it; the process acquired it after coordinator release, and a reopened coordinator retained the rename. This joins coordinator-lifetime and cross-process primitive evidence but does not integrate the production host or exclude old and noncooperating writers.

The disposable `authorityLeaseAcrossRotation` test passed on macOS using the actual rotation installer. A test-owned experimental lease outside the bundle excluded a cooperating second lease across preparation, key-activation marker and recovery/ledger promotion, then was reacquired after release. The test supplies the ownership discipline externally: production rotation, key custody, host startup and old binaries do not yet participate, and no crash or cross-process rotation handoff was tested.

The `authorityLeaseReacquisitionForRotation` fixture now releases its first lease after either preparation or the key-activated marker, reacquires under a new owner and completes idempotent installer recovery while excluding another cooperating owner. Both cases passed as part of all 12 rotation-installer tests on macOS. Key activation is modeled by the marker, not actual Keychain custody; both owners run in one process and the test does not simulate a crash or establish production enforcement.

The separate `authorityLeaseReacquiredAfterProcessExit` test passed on macOS: after the fixture staged rotation, a cooperating child process held the lock and was killed; a new owner acquired the same lock and completed installer recovery. The child did not itself stage or commit the rotation, and the activation marker models key custody. This demonstrates lock release on process death plus recovery of an already-staged fixture, not a crash at an arbitrary write boundary or real Keychain recovery.

### Proposed first increment

1. Define an authority identity and a stable lock-root mapping that all supported entry points can derive or receive; describe how arbitrary command-line ledger paths bind to it and fail closed when identity is uncertain. Ensure the lock lives outside a replaceable bundle and its containing directory has an explicit trust and replacement policy.
2. Acquire ownership before rotation inspection/recovery, mutable ledger open, creation or promotion. Keep it until all coordinator work and server endpoints have stopped and drained. A failed stop or ambiguous write must not be treated as a clean release. Define how the owner is handed to nested operations without reentering a non-reentrant lock.
3. Specify migration and downgrade behavior: a new advisory lock cannot force an older or direct writer to cooperate. Do not enable production renewal until supported writers and versions are accounted for; installation or operational controls may be necessary.
4. Keep device-profile trust ownership a separate, coordinated boundary. Define acquisition order and avoid holding a lock across callbacks that can recursively acquire it. No cross-process or Keychain atomicity follows from the authority lease alone.

### Acceptance evidence for a disposable fixture

- Two independently constructed cooperating owners for the same authority contend before either reads or writes; the loser cannot mutate. Different authority identities can proceed independently.
- Hold ownership across staged bundle move, rotation preparation and each recovery/promotion stage; competing startup, tool mutation and coordinator open fail closed. Reopen and retry after each injected failure or cancellation; preserve existing bytes and the intended generation.
- Verify the lock is retained while admitted asynchronous work drains, including failed shutdown, and that a stale handle cannot release a successor. Test actual independent processes as well as actors; a same-process fixture alone is insufficient evidence for cross-process exclusion.
- Exercise aliases, replaced paths and lock-root failure under the chosen filesystem threat model; explicitly document what cannot be protected from an uncooperative or older writer.
- Test bootstrap and rotation separately from ordinary startup, including destination collision and interrupted promotion. A test of a lock primitive alone does not establish the complete handoff.

No live authority, profile, Keychain item or network record was inspected or changed for this trace. The existing stale-writer characterization remains a demonstrated risk, not a passing production ownership test.

### Embedded-host lifetime follow-up

The app's `restore(profile:)` performs key-rotation recovery and may migrate TLS authority material before constructing `EmbeddedAuthorityNode`; acquisition inside the node's `start` would therefore be too late to protect those operations. Creation also passes through bundle staging, Keychain saves and host startup, so an ownership handoff must not create an unlocked gap or recursively acquire the same non-reentrant lock.

The embedded server's stop closes its listener, cancels tracked connections and awaits their tasks. Separately, public administration methods such as `renameNetwork`, `removeMember` and `approveEnrollment` capture actor references and suspend; `EmbeddedAuthorityNode.stop` clears stored references but does not visibly track and drain these direct calls. Actor reentrancy therefore requires a deterministic fixture to establish whether an admitted administrative mutation can outlive stop and its proposed lease. This is a source-level risk to investigate, not a reproduced live data loss. A lease released merely when the stored `trust` property becomes nil would not itself prove all captured users are finished. Include admission closure, draining, overlapping stop/start, cancellation and failed startup in the ownership design.

The disposable `capturedHandleWorkOutlivesStop` test passed on macOS. It demonstrates that `AuthorityHostingCoordinator` reports stopped while a previously captured synthetic handle can complete a paused mutation if the supplied stop closure does not drain it. The generic coordinator delegates that responsibility to its adapter. This does not invoke `EmbeddedAuthorityNode` or prove that a real administration call outlives its stop; that remains a separate test and integration requirement.

The opt-in `renameOutlivesStopCharacterization` subsequently passed with an actual `EmbeddedAuthorityNode`, a disposable loopback authority bundle, and a Debug-only pause immediately after rename captures its trust coordinator. Stop returned while the call was paused; after release, the rename completed and reopening the disposable ledger showed the changed name. This establishes the controlled interleaving for rename, not all administration methods or an observed XYZ failure. The Beakr iPhone build passed after adding the test hook. Before using a lifetime lease, introduce and test administration admission and drain so stop retains ownership through admitted calls; update this characterization to assert the selected corrected contract when implemented.

The embedded node now closes direct administration admission when stop begins and waits for admitted asynchronous administration calls after stopping its server, before releasing its coordinator references. Concurrent stop callers wait for the same shutdown; a new start is rejected while stop is in progress. The corrected real-node fixture holds an admitted rename, verifies another rename and a start are rejected, then releases the rename and completes shutdown; it and the existing two-authority endpoint restart test passed on macOS. The Beakr iPhone build also passed. This drain can wait indefinitely for a non-returning administration call; it is not a deadline or forced-cancellation policy. Startup, server requests, key custody, other processes and authority-ledger ownership still need the broader integration contract; this change does not enable automatic renewal or claim crash recovery.

A separate real-node disposable fixture reproduced stop returning while startup was suspended after opening and refreshing its trust coordinator. The node now invalidates startup, stops a pending server, and waits for startup to finish its cleanup before completing stop. The corrected fixture verifies shutdown remains pending and a new start is rejected until the suspended start resumes and reports cancellation. All three opt-in endpoint integration tests passed on macOS, and the Beakr iPhone build passed. The fixture controls one startup checkpoint; it does not cover every listener, filesystem or process-termination interleaving. As with administration, a non-returning startup can delay stop indefinitely.

The startup fixture now additionally pauses after constructing and registering the pending listener. A generation/cancellation check was added before listener start. Both controlled startup checkpoints, the administration drain test and the existing two-authority restart test passed; the Beakr iPhone build passed. This does not cover cancellation after the listener has entered its asynchronous start or process termination.

The controlled startup and administration fixtures now cancel their stop callers after shutdown begins. Both still wait for the held operation to drain, and all three endpoint integration tests passed on macOS. This covers cooperative task cancellation at those gates, not forced process termination or an operation that never returns.

The administration fixture now holds two admitted real-node renames, releases them one at a time and checks stop remains pending after the first completes. Both writes finish before shutdown, the final ledger reflects the second rename, and all three endpoint integration tests passed on macOS. This covers two calls at the injected gate, not every administration operation or arbitrary scheduling.

The fixture subsequently added a third admitted rename with an invalid empty name. Shutdown stayed pending until that call returned its validation error, then completed; the reopened ledger retained the last valid rename. The focused real-node test passed on macOS. This verifies the admission count is released on that error path, not that every possible storage error is recoverable.

The same fixture now also cancels a fourth caller while its admitted rename is paused. Shutdown waits for it; after release, the current implementation completes and persists the rename despite caller cancellation. The focused test passed. This is a controlled characterization: cancellation is not proof that an admitted authority mutation did not occur. A future API contract should define cancellation and ambiguous outcomes before callers automatically retry or report that no change occurred.

That characterization has since been corrected for cancellation observed before the rename is handed to the trust coordinator: asynchronous administration checks cancellation before admission, and rename checks again immediately before its coordinator call. The fixture now confirms a cancelled paused rename returns `CancellationError`, does not change the last valid name, and is drained before stop returns. All three endpoint integration tests and the Beakr iPhone build passed. The check is not atomic with the actor hop or persistence; cancellation after the check can still produce a committed or ambiguous outcome. Other administration operations only gain the initial admission check and do not acquire a new commit-time guarantee.

Broader regression after these changes: all 46 `AuthorityTrustStateCoordinatorTests` and all 7 `AuthorityHostingCoordinatorTests` passed with Swift Testing on macOS. The Beakr Mac build passed; Xcode was restored to Beakr and 360-iPhone-Dev. These are disposable tests and a build, not a live authority deployment or a full-suite result.

## Device trust ownership and startup ordering — initial source trace

The following are observed code paths, not a complete enumeration of every indirect package caller:

| Path | Current behavior and implication |
| --- | --- |
| Enrollment approval installation | `ApplicationJoiningMembershipInstaller` verifies the joining credential and membership, writes membership and revocation snapshots, then saves the credential and settings. A failure can leave a partially updated tuple; the existing staged-approval recovery is essential. |
| Ordinary trust bootstrap | `DevelopmentNodeTrustBootstrapper.enrollAndRecover` loads the node identity and existing TLS identity, installs a replacement certificate when missing or expired, and restores or refreshes revocations. It can write Keychain and trust files outside the experimental renewal lease. |
| LAN startup and maintenance | `ApplicationLANRuntimeManager` loads revocations, opens a membership directory and constructs refresh controllers holding live state. Replacing on-disk snapshots alone cannot update those objects or existing sessions. |
| Explicit and startup recovery | `NodeBootstrapModel` opens membership directories independently and recovers saved enrollment before ordinary configuration validation. Pending renewal recovery must be ordered with this existing enrollment recovery, not bypass it. |
| Profile lifetime | `ProfileLANOwnership` and `ProfileMaintenanceTaskCoordinator` offer process-local experimental maintenance and drain primitives. Maintenance may coexist with LAN; the primitives do not provide a trust-storage lock and no production maintenance caller was found in the inspected references. |
| Renewal step prototype | `CredentialRenewalInstallationCoordinator` relies on an injected store to compare the complete state and validate at the actual commit. `CredentialTrustOrdinaryAccess` is an unconnected admission prototype. Neither supplies an app storage adapter or protects nonparticipating writers. |

### Required integration ordering

1. Bind the owner to the exact profile lifetime and stable profile identity. Before opening mutable trust state, acquire the shared trust boundary and determine whether enrollment or renewal recovery is pending using durable, independently protected evidence. Missing or unreadable expected evidence must not be silently treated as a clean profile.
2. Resolve interrupted transactions under that owner before ordinary bootstrap, refresh or LAN admission can observe the trust tuple. Preserve valid existing credentials until a verified replacement is recoverable; a failed operation may have committed and must be inspected on retry.
3. For replacement while LAN is active, close relevant admission and drain in-flight refresh and session work, then install or recover under ownership and create or explicitly refresh the live controllers from verified state. Specify whether the existing session is retained or replaced; do not infer that a file write updates it.
4. Before profile switch, background shutdown, delete or forget retires the profile, cancel and drain admitted maintenance and retain ownership on uncertain failure. LAN stop and profile retirement are distinct: supported offline mailbox work must remain possible when only LAN stops.
5. Establish an acquisition order for profile lifetime, device trust and any authority ownership. Do not await an operation that needs a lock already held by its caller. Avoid network calls under a long-held global lock unless a bounded, cancellable protocol and shutdown behavior are defined.

### Disposable validation for the first integration

Use a temporary profile, simulated Keychain/configuration adapter and controlled clocks and gates. Demonstrate that startup cannot open a partial trust tuple, and that a second refresh or installer cannot enter during recovery. Interrupt before and after each membership, revocation and credential write, reopen the stores and verify the exact recovered state. Hold a refresh or installation while profile shutdown begins; verify cancellation is drained before retirement and failed drain keeps admission closed. Exercise existing staged-enrollment recovery alongside pending renewal, stale profile generations, clock expiry during commit, wrong identity, revoked access and an unavailable authority. Test actual process restart and real Keychain behavior separately before any production claim.

This trace did not implement an adapter, run a new test, establish a protected checkpoint, or access live profile data. It does not authorize automatic renewal or replace the authority-side ownership contract above.

The focused pending-renewal persistence test now also replaces a response-bearing snapshot with a valid earlier request-only snapshot. A supplied checkpoint for the later bytes rejects the rollback without changing the older bytes; restoring the expected bytes permits verified read. The test passed on macOS. The checkpoint is fixture-supplied and in memory: there is still no protected persistent checkpoint adapter, and an unprotected or rolled-back checkpoint cannot provide this guarantee.

### Checkpoint Keychain feasibility

Apple's current Security documentation distinguishes the macOS file-based and data-protection Keychains. The data-protection implementation depends on the host executable's signing and access-group entitlements and is available in a user login context; it is not automatically interchangeable with a command-line test process or an authority daemon. `SecItemUpdate` documentation does not establish an atomic compare-and-swap, so a read-then-update needs the separately enforced shared ownership boundary. An absent checkpoint is ambiguous between first initialization, deletion, migration and lost Keychain access; initializing it to empty in all cases would erase the rollback signal. Keychain access errors must remain distinct from absence, and backup/restore and device-only behavior must be tested under the actual signed host and platform.

The repository's `Tools/KeychainScopeHost/README.md` calls for a verified disposable environment and prohibits running that experiment in the normal account. No such environment is established here. No Keychain item was created, read, exported or deleted, and no production checkpoint adapter is enabled. Before implementing one, establish the initialized-state anchor and migration rules, choose the host/signing/access group and custody model, define cooperating-writer ownership and interrupted update recovery, and validate on the dedicated disposable host. Apple references: [macOS Keychain implementations](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains) and [generic-password item attributes](https://developer.apple.com/documentation/security/ksecclassgenericpassword).

The existing inert `KeychainScopeHost` target built successfully on December 3. Local signature verification passed; its identifier is `net.beakr.experimental.KeychainScopeHost` and its signed Keychain access group is scoped to that experimental host, not established as Beakr's group. The Debug executable SHA-256 was `e3b650f57c06d9e09deae5b2a80aa541da79d1b548889ee36573bb7138b3ccb1` and its Debug dylib SHA-256 was `7763277d4c9137d33d56fbb49a82579d75271c3acb63e4f6cab9a864f0628bc6`. These identify two files in an ephemeral Xcode build, not a complete bundle digest or proof that a guest accepts it. The artifact was not launched or transferred. Xcode was restored to Beakr and 360-iPhone-Dev. A disposable VM, isolated guest account and controlled transfer remain unverified.

### Disposable ordinary-admission cancellation check

The focused `ordinaryTrustAdmissionCancellationDrainsPendingRead` test passed on macOS using Swift Testing and a separate temporary build. It holds the prototype's pending-state read, cancels its caller, verifies a cooperating trust writer remains excluded until the read drains, then verifies ordinary work did not start and the lease can be reacquired. This tests the unconnected prototype and a cooperating writer only; it does not establish app integration, protected pending state, cross-process coverage or Keychain behavior. The package scheme exposed no test targets in Xcode, so the test was run with Swift Package Manager. Xcode was restored to Beakr and 360-iPhone-Dev.
