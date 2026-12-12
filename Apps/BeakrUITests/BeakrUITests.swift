import XCTest

final class BeakrUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func fixtureWithHeldChannelAction() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_TWO_NODE_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["Fixture peer controls"].waitForExistence(timeout: 15))
        let allow = app.buttons.matching(identifier: "Allow a Device…")
        XCTAssertTrue(allow.element(boundBy: 1).waitForExistence(timeout: 15))
        let member = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        allow.element(boundBy: 0).tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5)); member.tap()
        XCTAssertTrue(app.buttons["Withdraw Channel Access"].waitForExistence(timeout: 15))
        allow.firstMatch.tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5)); member.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "Withdraw Channel Access").element(boundBy: 1).waitForExistence(timeout: 15))
        app.buttons["Connect Fixture Peers"].tap()
        let connection = app.staticTexts["channelFixtureConnectionResult"]
        XCTAssertTrue(connection.waitForExistence(timeout: 15))
        XCTAssertEqual(connection.label, "Fixture peers connected")
        app.buttons["Hold Fixture Channel Action"].tap()
        XCTAssertTrue(app.staticTexts["Fixture channel action armed"].waitForExistence(timeout: 5))
        app.buttons.matching(identifier: "Open Channel").element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["Fixture channel action held"].waitForExistence(timeout: 15))
        return app
    }

    @MainActor
    func testIsolatedChannelActionDrainsOnProfileSwitch() throws {
        let app = try fixtureWithHeldChannelAction()
        app.buttons["Switch Fixture Profile"].tap()
        XCTAssertTrue(app.staticTexts["Fixture channel action cancelled"].waitForExistence(timeout: 15))
        app.buttons["Release Fixture Channel Action"].tap()
        let profile = app.staticTexts["fixtureSelectedProfile"]
        let switched = expectation(for: NSPredicate(format: "label == %@", "Fixture profile two"), evaluatedWith: profile)
        wait(for: [switched], timeout: 15)
        XCTAssertFalse(app.staticTexts["Channel open request submitted. Check its status above."].exists)
        XCTAssertTrue(app.buttons["Allow a Device…"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testIsolatedChannelActionBlocksWithdrawal() throws {
        let app = try fixtureWithHeldChannelAction()
        let withdraw = app.buttons.matching(identifier: "Withdraw Channel Access").element(boundBy: 0)
        XCTAssertFalse(withdraw.isEnabled)
        app.buttons["Release Fixture Channel Action"].tap()
        XCTAssertTrue(app.staticTexts["Channel open request submitted. Check its status above."].waitForExistence(timeout: 15))
        XCTAssertTrue(withdraw.isEnabled)
        withdraw.tap()
        XCTAssertTrue(app.buttons["Allow This Device Again"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testIsolatedChannelActionDrainsOnBackground() throws {
        try channelActionDrainsOnLifecycleChange(button: "Background Fixture Model", expected: "Fixture background completed")
    }

    @MainActor
    func testIsolatedChannelActionDrainsOnTermination() throws {
        try channelActionDrainsOnLifecycleChange(button: "Terminate Fixture Model", expected: "Fixture termination completed")
    }

    @MainActor
    private func channelActionDrainsOnLifecycleChange(button: String, expected: String) throws {
        let app = try fixtureWithHeldChannelAction()
        app.buttons[button].tap()
        XCTAssertTrue(app.staticTexts["Fixture channel action cancelled"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["channelFixtureLifecycleResult"].exists)
        app.buttons["Release Fixture Channel Action"].tap()
        let result = app.staticTexts["channelFixtureLifecycleResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        XCTAssertEqual(result.label, expected)
        XCTAssertFalse(app.staticTexts["Channel open request submitted. Check its status above."].exists)
        XCTAssertFalse(app.staticTexts["Updating channel…"].exists)
    }

    @MainActor
    private func fixtureWithHeldSavedRead() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_TWO_NODE_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["Fixture peer controls"].waitForExistence(timeout: 15))
        let allow = app.buttons.matching(identifier: "Allow a Device…")
        XCTAssertTrue(allow.element(boundBy: 1).waitForExistence(timeout: 15))
        let member = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        allow.element(boundBy: 0).tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5)); member.tap()
        XCTAssertTrue(app.buttons["Withdraw Channel Access"].waitForExistence(timeout: 15))
        allow.firstMatch.tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5)); member.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "Withdraw Channel Access").element(boundBy: 1).waitForExistence(timeout: 15))
        app.buttons["Exchange Fixture Channels"].tap()
        let result = app.staticTexts["channelFixtureExchangeResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 20))
        XCTAssertEqual(result.label, "Fixture channels exchanged")
        XCTAssertTrue(app.staticTexts["fixture reply"].waitForExistence(timeout: 15))
        app.buttons["Hold Fixture Saved Read"].tap()
        XCTAssertTrue(app.staticTexts["Fixture saved read armed"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Fixture saved read held"].waitForExistence(timeout: 15))
        return app
    }

    @MainActor
    func testIsolatedSavedReadDoesNotCrossProfileSwitch() throws {
        let app = try fixtureWithHeldSavedRead()
        app.buttons["Switch Fixture Profile"].tap()
        let profile = app.staticTexts["fixtureSelectedProfile"]
        let switched = expectation(for: NSPredicate(format: "label == %@", "Fixture profile two"), evaluatedWith: profile)
        wait(for: [switched], timeout: 15)
        app.buttons["Release Fixture Saved Read"].tap()
        XCTAssertTrue(app.staticTexts["Fixture saved read finished"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["fixture reply"].exists)
        XCTAssertTrue(app.buttons["Allow a Device…"].waitForExistence(timeout: 15))
        app.buttons["Allow a Device…"].tap()
        let member = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        XCTAssertTrue(member.waitForExistence(timeout: 5)); member.tap()
        XCTAssertTrue(app.staticTexts["No saved channel items from this device."].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["fixture reply"].exists)
    }

    @MainActor
    func testIsolatedSavedReadDoesNotCrossWithdrawal() throws {
        let app = try fixtureWithHeldSavedRead()
        app.buttons.matching(identifier: "Withdraw Channel Access").element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["Allow This Device Again"].waitForExistence(timeout: 15))
        app.buttons["Release Fixture Saved Read"].tap()
        XCTAssertTrue(app.staticTexts["Fixture saved read finished"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["fixture reply"].exists)
    }

    @MainActor
    func testIsolatedUserChannelControls() throws {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_TWO_NODE_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["Fixture peer controls"].waitForExistence(timeout: 15))
        let allow = app.buttons.matching(identifier: "Allow a Device…")
        XCTAssertTrue(allow.element(boundBy: 1).waitForExistence(timeout: 15))
        allow.element(boundBy: 0).tap()
        let member = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        member.tap()
        XCTAssertTrue(app.buttons["Withdraw Channel Access"].waitForExistence(timeout: 15))
        allow.firstMatch.tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        member.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "Withdraw Channel Access").element(boundBy: 1).waitForExistence(timeout: 15))
        app.buttons["Connect Fixture Peers"].tap()
        let connection = app.staticTexts["channelFixtureConnectionResult"]
        XCTAssertTrue(connection.waitForExistence(timeout: 15))
        XCTAssertEqual(connection.label, "Fixture peers connected")
        let open = app.buttons.matching(identifier: "Open Channel").element(boundBy: 0)
        open.tap()
        XCTAssertTrue(app.staticTexts["Channel open request submitted. Check its status above."].waitForExistence(timeout: 15), app.debugDescription)
        let send = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelSend."))
        XCTAssertTrue(send.firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        open.tap()
        XCTAssertTrue(send.element(boundBy: 1).waitForExistence(timeout: 15))
        let field = app.textFields["Text to send"].firstMatch
        field.tap()
        field.typeText("fixture user text")
        let ready = expectation(for: NSPredicate(format: "enabled == YES"), evaluatedWith: send.element(boundBy: 0))
        wait(for: [ready], timeout: 15)
        send.element(boundBy: 0).tap()
        let secondReady = expectation(for: NSPredicate(format: "enabled == YES"), evaluatedWith: send.element(boundBy: 1))
        wait(for: [secondReady], timeout: 15)
        send.element(boundBy: 1).tap()
        XCTAssertTrue(app.staticTexts["Text submitted locally; remote storage is not confirmed."].waitForExistence(timeout: 15))
        app.buttons["Verify User Channel Traffic"].tap()
        let traffic = app.staticTexts["channelFixtureUserTrafficResult"]
        XCTAssertTrue(traffic.waitForExistence(timeout: 15))
        XCTAssertEqual(traffic.label, "User channel traffic verified")
        let saved = app.staticTexts["channelSavedCount"]
        let received = expectation(for: NSPredicate(format: "label == %@", "Received channel items saved during this session: 2"), evaluatedWith: saved)
        wait(for: [received], timeout: 15)
        let savedText = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "savedChannelText."))
        XCTAssertTrue(savedText.element(boundBy: 1).waitForExistence(timeout: 15))
        XCTAssertEqual(savedText.element(boundBy: 0).label, "fixture user text")
        XCTAssertEqual(savedText.element(boundBy: 1).label, "fixture user text")
        app.buttons["Send Fixture Binary"].tap()
        XCTAssertTrue(app.staticTexts["This item is not UTF-8 text."].waitForExistence(timeout: 15))
        let closes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelClose."))
        closes.element(boundBy: 0).tap()
        let closed = expectation(for: NSPredicate(format: "enabled == NO"), evaluatedWith: closes.element(boundBy: 0))
        wait(for: [closed], timeout: 15)
        XCTAssertTrue(send.element(boundBy: 1).isEnabled)
        app.buttons["Restart Fixture Receiver"].tap()
        let restart = app.staticTexts["channelFixtureRestartResult"]
        XCTAssertTrue(restart.waitForExistence(timeout: 15))
        XCTAssertEqual(restart.label, "Fixture receiver restarted")
        XCTAssertFalse(savedText.firstMatch.exists)
        XCTAssertTrue(allow.firstMatch.waitForExistence(timeout: 15))
        allow.firstMatch.tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        member.tap()
        XCTAssertTrue(savedText.element(boundBy: 1).waitForExistence(timeout: 15))
        XCTAssertEqual(savedText.element(boundBy: 0).label, "fixture user text")
        XCTAssertEqual(savedText.element(boundBy: 1).label, "fixture user text")
        XCTAssertTrue(app.staticTexts["This item is not UTF-8 text."].exists)
    }

    @MainActor
    func testIsolatedRestorationDrainsOnBackground() throws {
        try restorationDrainsOnLifecycleChange(button: "Background Fixture Model", expected: "Fixture background completed")
    }

    @MainActor
    func testIsolatedRestorationDrainsOnTermination() throws {
        try restorationDrainsOnLifecycleChange(button: "Terminate Fixture Model", expected: "Fixture termination completed")
    }

    @MainActor
    private func restorationDrainsOnLifecycleChange(button: String, expected: String) throws {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["channelModelUIFixture"].waitForExistence(timeout: 15))
        let allow = app.buttons["Allow a Device…"]
        XCTAssertTrue(allow.waitForExistence(timeout: 15))
        allow.tap()
        let peer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        XCTAssertTrue(peer.waitForExistence(timeout: 5))
        peer.tap()
        XCTAssertTrue(app.buttons["Restore Suspended Channels"].waitForExistence(timeout: 15))
        app.buttons["Hold Fixture Restoration"].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration gate armed"].waitForExistence(timeout: 5))
        app.buttons["Restore Suspended Channels"].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration result held"].waitForExistence(timeout: 15))
        app.buttons[button].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration cancellation observed"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["channelFixtureLifecycleResult"].exists)
        app.buttons["Release Fixture Restoration"].tap()
        let result = app.staticTexts["channelFixtureLifecycleResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        XCTAssertEqual(result.label, expected)
        XCTAssertFalse(app.staticTexts["Connect to this device before restoring channels."].exists)
        XCTAssertFalse(app.staticTexts["Restoring channels…"].exists)
    }

    @MainActor
    func testIsolatedWithdrawalWaitsForRestoration() throws {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["channelModelUIFixture"].waitForExistence(timeout: 15))
        let allow = app.buttons["Allow a Device…"]
        XCTAssertTrue(allow.waitForExistence(timeout: 15))
        allow.tap()
        let peer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        XCTAssertTrue(peer.waitForExistence(timeout: 5))
        peer.tap()
        XCTAssertTrue(app.buttons["Restore Suspended Channels"].waitForExistence(timeout: 15))
        app.buttons["Hold Fixture Restoration"].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration gate armed"].waitForExistence(timeout: 5))
        app.buttons["Restore Suspended Channels"].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration result held"].waitForExistence(timeout: 15))
        let withdraw = app.buttons["Withdraw Channel Access"]
        XCTAssertFalse(withdraw.isEnabled)
        app.buttons["Release Fixture Restoration"].tap()
        XCTAssertTrue(app.staticTexts["Connect to this device before restoring channels."].waitForExistence(timeout: 15))
        XCTAssertTrue(withdraw.isEnabled)
        withdraw.tap()
        XCTAssertTrue(app.buttons["Allow This Device Again"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Connect to this device before restoring channels."].exists)
    }

    @MainActor
    func testIsolatedRestorationDrainsOnProfileSwitch() throws {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["channelModelUIFixture"].waitForExistence(timeout: 15))
        let allow = app.buttons["Allow a Device…"]
        XCTAssertTrue(allow.waitForExistence(timeout: 15))
        allow.tap()
        let peer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        XCTAssertTrue(peer.waitForExistence(timeout: 5))
        peer.tap()
        XCTAssertTrue(app.buttons["Restore Suspended Channels"].waitForExistence(timeout: 15))
        app.buttons["Hold Fixture Restoration"].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration gate armed"].waitForExistence(timeout: 5))
        app.buttons["Restore Suspended Channels"].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration result held"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Restoring channels…"].exists)
        app.buttons["Switch Fixture Profile"].tap()
        XCTAssertTrue(app.staticTexts["Fixture restoration cancellation observed"].waitForExistence(timeout: 15))
        app.buttons["Release Fixture Restoration"].tap()
        let profile = app.staticTexts["fixtureSelectedProfile"]
        let switched = expectation(for: NSPredicate(format: "label == %@", "Fixture profile two"), evaluatedWith: profile)
        wait(for: [switched], timeout: 15)
        XCTAssertTrue(allow.waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Connect to this device before restoring channels."].exists)
        XCTAssertFalse(app.staticTexts["Restoring channels…"].exists)
    }

    @MainActor
    func testIsolatedTwoModelChannelExchange() throws {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_TWO_NODE_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["channelModelUIFixture"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Fixture peer controls"].waitForExistence(timeout: 15))
        let allow = app.buttons.matching(identifier: "Allow a Device…")
        XCTAssertTrue(allow.element(boundBy: 1).waitForExistence(timeout: 15))
        allow.element(boundBy: 0).tap()
        let member = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        member.tap()
        XCTAssertTrue(app.buttons["Withdraw Channel Access"].waitForExistence(timeout: 15))
        XCTAssertTrue(allow.firstMatch.waitForExistence(timeout: 5))
        allow.firstMatch.tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        member.tap()
        let withdrawals = app.buttons.matching(identifier: "Withdraw Channel Access")
        XCTAssertTrue(withdrawals.element(boundBy: 1).waitForExistence(timeout: 15))
        app.buttons["Exchange Fixture Channels"].tap()
        let result = app.staticTexts["channelFixtureExchangeResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 20))
        XCTAssertEqual(result.label, "Fixture channels exchanged")
        app.buttons.matching(identifier: "Restore Suspended Channels").element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["No suspended channels were found on this connection."].waitForExistence(timeout: 15))
        app.buttons["Reconnect Fixture Channels"].tap()
        XCTAssertTrue(app.staticTexts["Fixture replacement route ready"].waitForExistence(timeout: 15))
        app.buttons.matching(identifier: "Restore Suspended Channels").element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["Restore requests were sent. The other device must confirm each channel."].waitForExistence(timeout: 15))
        app.buttons["Continue Fixture Reconnect"].tap()
        let reconciliation = app.staticTexts["channelFixtureReconnectResult"]
        XCTAssertTrue(reconciliation.waitForExistence(timeout: 20))
        XCTAssertEqual(reconciliation.label, "Fixture reconciliation verified")
        withdrawals.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["Allow This Device Again"].waitForExistence(timeout: 15))
        withdrawals.firstMatch.tap()
        let renew = app.buttons.matching(identifier: "Allow This Device Again")
        XCTAssertTrue(renew.element(boundBy: 1).waitForExistence(timeout: 15))
        app.buttons["Check Fixture Withdrawal"].tap()
        let withdrawal = app.staticTexts["channelFixtureWithdrawalResult"]
        XCTAssertTrue(withdrawal.waitForExistence(timeout: 15))
        XCTAssertEqual(withdrawal.label, "Fixture withdrawal verified")
        renew.element(boundBy: 0).tap()
        XCTAssertTrue(withdrawals.firstMatch.waitForExistence(timeout: 15))
        renew.firstMatch.tap()
        XCTAssertTrue(withdrawals.element(boundBy: 1).waitForExistence(timeout: 15))
        app.buttons["Exchange Fixture Channels"].tap()
        XCTAssertTrue(result.waitForExistence(timeout: 20))
        XCTAssertEqual(result.label, "Fixture channels exchanged")
        app.buttons["Reopen Fixture Store"].tap()
        let store = app.staticTexts["channelFixtureStoreResult"]
        XCTAssertTrue(store.waitForExistence(timeout: 20))
        XCTAssertEqual(store.label, "Fixture store verified")
    }

    @MainActor
    func testIsolatedChannelAccessWithRealModel() throws {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_MODEL_UI_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["channelModelUIFixture"].waitForExistence(timeout: 10))
        let allow = app.buttons["Allow a Device…"]
        XCTAssertTrue(allow.waitForExistence(timeout: 15))
        XCTAssertTrue(allow.isEnabled)
        allow.tap()
        let peer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channelGrantDevice.")).firstMatch
        XCTAssertTrue(peer.waitForExistence(timeout: 5))
        peer.tap()
        XCTAssertTrue(app.buttons["Withdraw Channel Access"].waitForExistence(timeout: 15))
        app.buttons["Restore Suspended Channels"].tap()
        XCTAssertTrue(app.staticTexts["Connect to this device before restoring channels."].waitForExistence(timeout: 15))
        app.buttons["Withdraw Channel Access"].tap()
        let renew = app.buttons["Allow This Device Again"]
        XCTAssertTrue(renew.waitForExistence(timeout: 15))
        renew.tap()
        XCTAssertTrue(app.buttons["Withdraw Channel Access"].waitForExistence(timeout: 15))
        app.buttons["Withdraw Channel Access"].tap()
        XCTAssertTrue(renew.waitForExistence(timeout: 15))
        app.buttons["Hold Next Fixture Grant"].tap()
        XCTAssertTrue(app.staticTexts["Fixture grant gate armed"].waitForExistence(timeout: 5))
        renew.tap()
        XCTAssertTrue(app.staticTexts["Updating channel access…"].waitForExistence(timeout: 15))
        app.buttons["Switch Fixture Profile"].tap()
        XCTAssertTrue(app.staticTexts["Fixture grant cancellation observed"].waitForExistence(timeout: 15))
        app.buttons["Release Fixture Grant"].tap()
        let profile = app.staticTexts["fixtureSelectedProfile"]
        let switched = expectation(for: NSPredicate(format: "label == %@", "Fixture profile two"), evaluatedWith: profile)
        wait(for: [switched], timeout: 15)
        XCTAssertTrue(allow.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Withdraw Channel Access"].exists)
    }

    @MainActor
    func testIsolatedChannelAccessPresentation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["BEAKR_ISOLATED_TEST_HOST"] = "1"
        app.launchEnvironment["BEAKR_CHANNEL_UI_FIXTURE"] = "1"
        app.launch()

        XCTAssertTrue(app.staticTexts["channelUIFixture"].waitForExistence(timeout: 10))
        let firstID = "00000000-0000-0000-0000-000000000001"
        let secondID = "00000000-0000-0000-0000-000000000002"
        let allow = app.buttons["Allow a Device…"]
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        allow.tap()
        XCTAssertTrue(app.buttons["Fixture Device — \(firstID)"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Fixture Device — \(secondID)"].exists)
        app.buttons["Fixture Device — \(firstID)"].tap()
        XCTAssertTrue(app.staticTexts["Updating channel access…"].waitForExistence(timeout: 5))
        app.buttons["Switch Fixture Profile"].tap()
        app.buttons["Finish Fixture Grant"].tap()
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Withdraw Channel Access"].exists)

        allow.tap()
        app.buttons["Fixture Device — \(secondID)"].tap()
        app.buttons["Finish Fixture Grant"].tap()
        XCTAssertTrue(app.staticTexts[secondID].waitForExistence(timeout: 5))
        app.buttons["Simulate Store Failure"].tap()
        XCTAssertTrue(app.staticTexts["Some received channel data could not be saved. It may remain only in memory."].exists)
        app.buttons["Withdraw Channel Access"].tap()
        XCTAssertTrue(app.buttons["Allow This Device Again"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Reconnect Messaging"].exists)
    }

    @MainActor
    func testMailStyleShellProvidesToolbarWindowsAndDialogs() throws {
        let app = XCUIApplication()
        app.launch()

        let composeButton = app.buttons["Compose"]
        let contactsButton = app.buttons["Contacts"]
        let networksButton = app.buttons["Networks"]
        let shareNetworkButton = app.buttons["Share Network"]
        let deviceButton = app.buttons["Device"]
        let mailboxActionsButton = app.menuButtons["Mailbox Actions"]

        XCTAssertTrue(composeButton.waitForExistence(timeout: 5))
        XCTAssertTrue(contactsButton.exists)
        XCTAssertTrue(networksButton.exists)
        XCTAssertTrue(shareNetworkButton.exists)
        XCTAssertTrue(deviceButton.exists)
        XCTAssertTrue(mailboxActionsButton.exists)

        networksButton.click()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 2))
        app.typeKey("w", modifierFlags: .command)

        contactsButton.click()
        XCTAssertTrue(app.staticTexts["Contacts Management"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["Done"].exists)
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
