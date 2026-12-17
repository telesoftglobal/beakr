# Disposable macOS environment: setup and verification

This procedure prepares a candidate environment for later review. It does not
authorize running Keychain queries or the experiment. The candidate documented
below is not yet fully verified.

1. Choose an existing, independently owned macOS VM or create a new one using an
   available virtualization application. Record its owner, unique identifier,
   host location, macOS version and intended test operator. Apple's
   [macOS VM installation guide](https://developer.apple.com/documentation/virtualization/installing-macos-on-a-virtual-machine)
   describes restore-image and VM setup for its Virtualization framework; the
   steps depend on the virtualization application and host. Do not alter or
   reuse an existing VM unless its owner has identified it as disposable.
2. Install a fresh guest and create a dedicated local test user. Do not migrate
   another user, import Keychains or credentials, sign into an Apple Account,
   enable iCloud Keychain, or attach the user's home folder or Beakr storage.
   Disable shared folders, clipboard and other integration where the chosen VM
   software permits; document any integration that cannot be disabled. Record
   guest `sw_vers` and `id -un`, and verify the session is the intended guest and
   test user, not the host. Do not regard those commands alone as proof of
   isolation.
3. Verify from the VM configuration and installation record that its disk and
   user data are separate from the host's production account. Verify the guest
   has no migrated Beakr profiles or real secrets by inspecting setup history and
   configuration, without reading or enumerating Keychain items. Record the
   evidence and the scope of what could not be verified. If any boundary is
   uncertain, stop; a fresh account on the user's machine is not automatically
   equivalent to a VM.
4. Transfer only the built inert `KeychainScopeHost.app` through a controlled
   channel; do not transfer a developer private key, provisioning credentials,
   Beakr profiles or unrelated user files. Record its origin and compare a
   cryptographic digest before and after transfer. In the guest inspect the app's
   signature, embedded entitlements and provisioning, and establish whether the
   guest accepts the signed artifact. Record the executable's bundle identifier,
   team, access group and guest OS. A changed or unverified signature requires a
   new review; do not claim this host has Beakr's identity.
5. Choose a guest-local nonsecret manifest location and a controlled evidence
   export method that does not expose the host's personal files. Confirm how an
   operator will preserve the guest and manifest after an interrupted operation.
   Define who owns the VM and how it could later be retired without affecting
   other VMs or the host; no automatic deletion or snapshot rollback is part of
   this procedure. Confirm free space and access needed to preserve evidence.
6. Record each preflight item in the inventory as verified with supporting
   evidence, failed, or unknown. Verify separately that the inert host can launch
   in the guest without Beakr startup. Stop if anything is unknown; do not use a
   manually supplied `safe` flag as evidence. Experiment implementation and a
   separately authorized run follow only after this review.

Successful guest setup will not prove that Keychain queries, exact cleanup or
recovery work. Those remain separate tests with their own scope and evidence.

## Candidate working VM — December 8, 2026

- The user created `VM-MacOS-XCode-Working` in UTM from a macOS 27.2.1 restore image, selecting Set Up as New and the local `beakrtest` account. The user is the intended operator. The guest reported macOS 27.2.1, build 26B131, and 8 GB RAM. No user migration or Apple Account sign-in was performed during setup; Xcode Accounts was empty. This setup history is evidence, not an inspection of all guest data.
- UTM showed a separate package in its Documents container, a disk-image name and MAC address distinct from the clean baselines. Host access to the container was denied, so the virtual machine identifier and underlying storage separation have not been independently verified. The two clean baselines share a configured machine identifier and MAC address; do not run them together. The fresh working VM's identity also remains unverified.
- Clipboard sharing was disabled. A temporary read-only Xcode share was removed; the guest no longer showed My Shared Files. Xcode 27.2's copied app passed signature verification and opened. Optional non-macOS components were not selected; external agent access was set to Never. A later read-only transfer share was removed and saved after the host launch check. Other integration and networking boundaries remain to be reviewed; shared networking is configured.
- A launch-only variant was compiled from the inert `Apps/KeychainScopeHost/KeychainScopeHostApp.swift`, with ad hoc signing, bundle identifier `net.beakr.experimental.InertLaunchOnly`, and no Keychain access-group entitlement. Its executable SHA-256 was `811cd59fb57745d27acce2441d93606188671c2642dc5110b44459971bf7c809` on both host and guest. The guest reported its signature valid and displayed the disabled-experiment window. This is not the original provisioned artifact, has no developer team or configured access group, and does not establish Keychain behavior or equivalence to Beakr. The host-side temporary artifact is in `/private/tmp/beakr-inert-host-tFQqgcTN`; temporary storage is not durable.
- The SD-card copy of the clean Xcode VM matched the source disk image, auxiliary storage, screenshot and snapshot metadata by SHA-256; parsed configuration differed only in descriptive notes. Metadata and restoration were not fully verified. Preserve both clean baselines and all recovery copies.
- The user created `Documents/Beakr-Keychain-Evidence` in the guest and saved a nonsecret setup record there. This is a candidate evidence location, not yet a demonstrated durable export or experiment manifest. Terminal on the host was also denied access to the UTM container; the machine-identifier comparison did not complete.
- On December 9 the guest reported 21.29 GB available; the host reported about 187 GiB available. The user identified `VM-MacOS-XCode-Working 2` as a backup; its identity and consistency have not been assessed. UTM's global preference to regenerate MAC addresses on clone was off when observed; this does not establish the identities of existing VMs.
- A nonsecret setup record was copied from the guest through a temporary writable share of the dedicated host folder `Tools/KeychainScopeHost/Evidence-Export-20261209-z41H35`. Its text was readable on the host and consistent with the displayed guest record; no byte-level comparison was performed. The share was removed and the removal saved. This demonstrates one export path, not durable backup, interruption recovery or a general permission to export sensitive data. The original remains in the guest, alongside a duplicate created during the first unsuccessful copy attempt.
- Still unknown: the working VM's unique machine identifier and complete integration boundary; actual signed experiment host and provisioning; durable evidence backup, interruption preservation and eventual retirement procedure. No Keychain items were enumerated or modified and no experiment was run. Stop before the experiment until the preflight and separately authorized scope are complete.

## Resumed preflight — December 16, 2026

The requested work order is test and code cleanup, then the VM and Keychain investigation, then Co-Host invitation and Witness handoff. The working tree was clean before this note. The current `KeychainScopeHost` target specifies automatic code signing and `KeychainScopeHost.entitlements`, whose access group is based on `$(AppIdentifierPrefix)net.beakr.experimental.KeychainScopeHost`. The user previously reported an intended future Apple Developer organization enrollment; its current status must be confirmed before choosing a signing route. The project configuration alone does not establish an available provisioning profile, the VM's registration, the signed app's actual entitlements, or successful guest launch with those entitlements.

A UTM and an Apple Virtualization process were observed on the physical Mac, but this does not identify the running VM or establish its state. The previously documented working VM, backup, clean baselines, disabled clipboard, and removed transfer share are historical observations and require current confirmation where relevant. Do not change identities, enable shares or run Keychain operations based solely on those observations. No signing asset or Keychain item was changed by this preflight.

## Resumed preflight — December 16, 2026

The requested work order is test and code cleanup, then the VM and Keychain investigation, then Co-Host invitation and Witness handoff. The working tree was clean before this note. The current `KeychainScopeHost` target specifies automatic code signing and `KeychainScopeHost.entitlements`, whose access group is based on `$(AppIdentifierPrefix)net.beakr.experimental.KeychainScopeHost`. The user previously reported an intended future Apple Developer organization enrollment; its current status must be confirmed before choosing a signing route. The project configuration alone does not establish an available provisioning profile, the VM's registration, the signed app's actual entitlements, or successful guest launch with those entitlements.

A UTM and an Apple Virtualization process were observed on the physical Mac, but this does not identify the running VM or establish its state. The previously documented working VM, backup, clean baselines, disabled clipboard, and removed transfer share are historical observations and require current confirmation where relevant. Do not change identities, enable shares or run Keychain operations based solely on those observations. No signing asset or Keychain item was changed by this preflight.
