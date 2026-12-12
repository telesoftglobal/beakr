# Keychain Scope Host scaffold

The `KeychainScopeHost` target in `Apps/Beakr.xcodeproj` is an inert macOS app
for the proposed disposable Keychain experiment. Its active source is
`Apps/KeychainScopeHost/KeychainScopeHostApp.swift`. The source and Info.plist
in this directory are the original scaffold; the target does not use them.
The host has no Keychain, Beakr profile, networking, or experiment code.

Before adding or running an experiment, review the host's signing and
provisioning, create and verify the disposable environment, and implement the
exact scope and recovery requirements in the runtime inventory. Running an
experiment requires separate authorization. Do not run it in the user's normal
account or attach it to the ordinary test suite.

See [Disposable-Mac-Setup.md](Disposable-Mac-Setup.md) for the proposed guest
setup and evidence to retain. No disposable environment has yet been verified.
