# Isolated Bonjour fixture

Run `bash Tools/BonjourFixture/run.sh` from the repository to build and run the
focused macOS host-isolation and selected-profile Bonjour tests. The runner
creates a disposable project in the system temporary directory, uses a distinct
bundle identifier, and declares the test-only Bonjour service. It prints the
temporary directory containing the Xcode result bundle. It requires Xcode and
`/opt/homebrew/bin/openssl`; the test fails the runner's result check if skipped.

The fixture supplies its own identities and trust. Passing does not establish
production Keychain provisioning, physical-device behavior, crash recovery, or
durable remote acknowledgement.
