import XCTest

/// Walks the main line against the local dev stack and saves a screenshot of
/// every screen, in light and dark. Not part of CI (needs the backend from
/// aidrobe-BE `scripts/dev-up.sh` and `scripts/dev-seed-wardrobe.py`):
///
///     TEST_RUNNER_WALKTHROUGH_DIR=/tmp/aidrobe-shots xcodebuild test \
///       -project Aidrobe.xcodeproj -scheme Walkthrough \
///       -destination 'platform=iOS Simulator,name=iPhone Air' -skipPackagePluginValidation
@MainActor
final class WalkthroughTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = true
    }

    func testWelcomeAndOnboarding() {
        launch(onboarded: false)
        let enter = app.buttons["开发版本：以测试账号进入"]
        XCTAssert(enter.waitForExistence(timeout: 10))
        shot("01-welcome")
        enter.tap()
        for step in 1...3 {
            settle(step == 3 ? 6 : 2.5)
            shot("01\(["a", "b", "c"][step - 1])-onboarding-\(step)")
            let skip = app.buttons["跳过"]
            guard skip.exists else { break }
            skip.tap()
        }
    }

    /// Every page beyond the main line; read-only.
    func testMorePages() {
        launch(onboarded: true)
        XCTAssert(app.tabBars.buttons["问问"].waitForExistence(timeout: 60))
        app.tabBars.buttons["问问"].tap()
        settle(3)
        // Ask reopens the latest conversation; start fresh so the starter prompts show.
        let fresh = app.buttons["新对话"].firstMatch
        if fresh.exists, scrollIntoOpenArea(fresh) {
            fresh.tap()
            settle(2)
        }
        shot("40-ask")
        app.buttons["周五面试穿什么"].tap()
        // With an answer model the page shows the answer and its garments; without one, a quiet note.
        let answered = app.buttons["有帮助"].waitForExistence(timeout: 45)
        settle(2)
        shot(answered ? "40a-ask-answer" : "40a-ask-unavailable")
        app.buttons["新对话"].firstMatch.tap()
        settle(3)
        shot("40c-ask-new")
        push("该不该买", shot: "41-should-i-buy")
        push("出行打包", shot: "42-packing", stay: true)
        let trip = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '杭州'")).firstMatch
        if trip.waitForExistence(timeout: 3) {
            trip.tap()
            settle(3)
            shot("43-packing-detail")
            back()
        }
        back()

        app.tabBars.buttons["我的"].tap()
        settle(2)
        push("全部记录", shot: "45-journal")
        push("收藏穿搭", shot: "45b-favorites")
        app.swipeUp()
        shot("44-profile-links")
        push("衣橱洞察", shot: "46-insights", scrollShot: "46b-insights-more")
        push("记住的偏好", shot: "47-memory")
        push("数据与隐私", shot: "48-privacy")
    }

    /// Runs the real shopping pipeline with the existing synthetic DEBUG photo.
    /// It checks continuity and persistence, not recognition or styling quality.
    func testShoppingContinuesTheDesignAndReplaysSavedChoice() {
        launch(onboarded: true, extra: ["-aidrobe.display.appearance", "light", "-AidrobeShoppingDemo"])
        guard app.tabBars.buttons["问问"].waitForExistence(timeout: 60) else { return XCTFail("Ask tab unavailable") }
        app.tabBars.buttons["问问"].tap()
        settle(3)
        let newConversation = app.buttons["新对话"]
        if newConversation.exists {
            guard reveal(newConversation, towardTop: true) else { return XCTFail("Cannot start a fresh design") }
            newConversation.tap()
            settle(2)
        }
        sendDesignMessage("周末出去玩，想鲜艳一点，保留衣橱里的黑裤子。")
        let shopping = app.buttons["ask.shopping"]
        guard shopping.waitForExistence(timeout: 90), waitUntilEnabled(shopping), reveal(shopping) else {
            return XCTFail("The design did not expose its shopping entry")
        }
        shot("70-shopping-design")
        shopping.tap()

        let result = app.staticTexts["shopping.result"]
        guard result.waitForExistence(timeout: 90) else { return XCTFail("Shopping evaluation did not finish") }
        let frozenText = result.label
        XCTAssert(app.descendants(matching: .any)["shopping.designContext"].exists)
        shot("71-shopping-result")
        let later = app.buttons["shopping.choice.later"]
        guard reveal(later) else { return XCTFail("Purchase choice is not reachable") }
        later.tap()
        let saved = app.staticTexts["shopping.choice.saved"]
        guard saved.waitForExistence(timeout: 20) else { return XCTFail("Purchase choice was not saved") }
        XCTAssert(saved.label.contains("再想想"))
        shot("72-shopping-choice-saved")

        let resume = app.buttons["shopping.continue"]
        guard reveal(resume) else { return XCTFail("Cannot return to the design") }
        resume.tap()
        settle(2)
        let purchase = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ask.purchaseDecision.'")).firstMatch
        guard purchase.waitForExistence(timeout: 20), waitUntilHittable(purchase) else {
            return XCTFail("Returning did not reveal the purchase result in the original conversation")
        }
        let purchaseIdentifier = purchase.identifier
        XCTAssert(purchase.label.contains("再想想"))
        shot("73-shopping-in-conversation")
        sendDesignMessage("那先不买了，继续用已有衣服搭，保持刚才想尝试的风格。")
        guard waitUntilEnabled(app.buttons["新对话"], timeout: 90) else { return XCTFail("Continuation did not finish") }
        let updatedChoice = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "这次不买"), object: purchase
        )
        guard XCTWaiter.wait(for: [updatedChoice], timeout: 20) == .completed else {
            return XCTFail("The conversation did not refresh the natural-language purchase choice")
        }
        shot("74-shopping-continue-design")

        app.terminate()
        launch(onboarded: true)
        guard app.tabBars.buttons["问问"].waitForExistence(timeout: 60) else { return XCTFail("Ask tab unavailable after restart") }
        app.tabBars.buttons["问问"].tap()
        let restored = app.buttons[purchaseIdentifier]
        guard restored.waitForExistence(timeout: 30), reveal(restored, towardTop: true) else {
            return XCTFail("Saved purchase is missing after restarting")
        }
        XCTAssert(restored.label.contains("这次不买"))
        restored.tap()
        guard result.waitForExistence(timeout: 30) else { return XCTFail("Historical decision did not replay") }
        XCTAssertEqual(result.label, frozenText)
        guard reveal(saved) else { return XCTFail("Saved choice is missing from historical decision") }
        XCTAssert(saved.label.contains("这次不买"))
        shot("75-shopping-replayed")

        let reassess = app.buttons["shopping.reassess"]
        guard reveal(reassess) else { return XCTFail("The saved candidate cannot be reassessed") }
        reassess.tap()
        let evaluate = app.buttons["shopping.evaluateLatest"]
        guard evaluate.waitForExistence(timeout: 30), reveal(evaluate) else {
            return XCTFail("Latest design conditions were not presented for confirmation")
        }
        XCTAssertFalse(app.buttons["shopping.pickPhoto"].exists)
        shot("76-shopping-review-new-conditions")
        evaluate.tap()
        guard result.waitForExistence(timeout: 90), reveal(resume) else {
            return XCTFail("The saved candidate was not reassessed without another photo")
        }
        resume.tap()
        let assessments = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ask.purchaseDecision.'"))
        let appended = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: assessments)
        guard XCTWaiter.wait(for: [appended], timeout: 20) == .completed else {
            return XCTFail("Reassessment replaced the original purchase record")
        }
        let latest = assessments.allElementsBoundByIndex.first { $0.identifier != purchaseIdentifier }
        guard let latest, waitUntilHittable(latest) else { return XCTFail("The new assessment was not revealed") }
        shot("77-shopping-both-assessments")
        guard reveal(restored, towardTop: true) else { return XCTFail("Original assessment disappeared") }
        restored.tap()
        guard result.waitForExistence(timeout: 30) else { return XCTFail("Original assessment is no longer readable") }
        XCTAssertEqual(result.label, frozenText)
        guard reveal(saved) else { return XCTFail("Original purchase choice disappeared") }
        XCTAssert(saved.label.contains("这次不买"))
    }

    private func sendDesignMessage(_ text: String) {
        let input = app.descendants(matching: .any)["ask.message"]
        guard input.waitForExistence(timeout: 15) else { return XCTFail("Design input unavailable") }
        input.tap()
        input.typeText(text)
        let send = app.buttons["ask.send"]
        guard waitUntilEnabled(send) else { return XCTFail("Design message cannot be sent") }
        send.tap()
    }

    private func waitUntilEnabled(_ element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: element)
        return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
    }

    private func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: element)
        return XCTWaiter.wait(for: [visible], timeout: timeout) == .completed
    }

    private func reveal(_ element: XCUIElement, towardTop: Bool = false) -> Bool {
        for _ in 0..<10 {
            if element.exists, element.isHittable { return true }
            if towardTop { app.swipeDown() } else { app.swipeUp() }
        }
        return element.exists && element.isHittable
    }

    private func scrollIntoOpenArea(_ element: XCUIElement) -> Bool {
        let bar = app.navigationBars.firstMatch
        let tabs = app.tabBars.firstMatch
        for _ in 0..<6 {
            let top = bar.exists ? bar.frame.maxY : app.frame.minY
            let bottom = tabs.exists ? tabs.frame.minY : app.frame.maxY
            if element.frame.minY >= top, element.frame.maxY <= bottom { return element.isHittable }
            if element.frame.minY < top { app.swipeDown() } else { app.swipeUp() }
            settle(1)
        }
        return false
    }

    /// Opens a row, screenshots the page (and optionally one scroll down), and comes back.
    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
        settle(1)
    }

    private func push(_ label: String, shot name: String, scrollShot: String? = nil, stay: Bool = false) {
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        guard row.waitForExistence(timeout: 5) else { return XCTFail("no row \(label)") }
        // A row scrolled under the navigation or tab bar still counts as hittable, but a tap lands on the bar.
        guard scrollIntoOpenArea(row) else { return XCTFail("row \(label) is not reachable") }
        row.tap()
        settle(4)
        shot(name)
        if let scrollShot {
            app.swipeUp()
            settle()
            shot(scrollShot)
        }
        if !stay { back() }
    }

    /// Opens a saved conversation with several questions through the
    /// last-conversation bookmark. Set `TEST_RUNNER_ASK_RAIL_CONVERSATION` to
    /// such a conversation of the dev user; without it the test is skipped.
    func testAskProgressRail() throws {
        guard let conversation = ProcessInfo.processInfo.environment["ASK_RAIL_CONVERSATION"] else {
            throw XCTSkip("Set TEST_RUNNER_ASK_RAIL_CONVERSATION to a dev-user conversation with several questions")
        }
        let bookmark = "-aidrobe.ask.last-conversation.http://localhost:8000|00000000-0000-4000-8000-000000000001"
        launch(onboarded: true, extra: ["-aidrobe.display.appearance", "light", bookmark, conversation])
        guard app.tabBars.buttons["问问"].waitForExistence(timeout: 60) else { return XCTFail("Ask tab unavailable") }
        app.tabBars.buttons["问问"].tap()
        let rail = app.descendants(matching: .any)["ask.progressRail"]
        guard rail.waitForExistence(timeout: 30) else { return XCTFail("Progress rail missing") }
        settle(2)
        shot("44-ask-rail")
        let newConversation = app.buttons["新对话"].firstMatch
        XCTAssert(newConversation.isHittable, "New conversation should stay pinned on screen")
        let atEnd = rail.value as? String

        // Near the end the page cannot scroll a question to the top; the picked one stays current.
        rail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)).withOffset(CGVector(dx: 0, dy: -20)).tap()
        settle(2)
        XCTAssert((rail.value as? String)?.hasPrefix("第6问") == true, "The picked question should stay current at the end")

        // Tapping the first tick jumps to the first question.
        rail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 10)).tap()
        settle(2)
        shot("44a-ask-rail-first")
        XCTAssert((rail.value as? String)?.hasPrefix("第1问") == true, "Tapping the first tick should show the first question")

        // Dragging to the last tick jumps to the last question.
        let last = rail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)).withOffset(CGVector(dx: 0, dy: -10))
        rail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 10))
            .press(forDuration: 0.05, thenDragTo: last)
        settle(2)
        XCTAssertEqual(rail.value as? String, atEnd, "Dragging to the last tick should show the last question")
        XCTAssert(newConversation.isHittable)
    }

    func testMainLine() {
        launch(onboarded: true)
        XCTAssert(app.buttons["today.markWorn"].waitForExistence(timeout: 60) || app.buttons["说说穿着感受"].exists)
        settle()
        shot("02-today")
        app.swipeUp()
        let reasons = app.buttons["today.reasons"]
        if reasons.isHittable { reasons.tap() }
        shot("03-today-reasons")
        app.swipeDown()

        app.buttons["今天的情况"].tap()
        settle()
        shot("04-today-context")
        app.swipeDown(velocity: .fast)

        let pieces = app.buttons["today.pieces"]
        for _ in 0..<3 {
            if pieces.isHittable { break }
            app.swipeUp()
        }
        XCTAssert(pieces.isHittable)
        pieces.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS '换一件'")).firstMatch.tap()
        settle(3)
        shot("05-today-swap")
        app.swipeDown(velocity: .fast)

        if app.buttons["这套不合适"].exists {
            app.buttons["这套不合适"].tap()
            settle()
            shot("06-today-feedback")
            app.swipeDown(velocity: .fast)
        }

        app.tabBars.buttons["衣橱"].tap()
        settle(3)
        shot("07-wardrobe")
        app.buttons.matching(NSPredicate(format: "label CONTAINS '打底'")).firstMatch.tap()
        settle(3)
        shot("08-item")
        app.buttons["更多"].tap()
        app.buttons["修改"].tap()
        settle()
        shot("08a-item-edit")
        app.buttons["取消"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["添加衣物"].tap()
        settle()
        shot("08b-import")
        app.buttons["完成"].tap()

        app.tabBars.buttons["我的"].tap()
        settle(3)
        shot("09-profile")
    }

    func testDarkAppearance() {
        launch(onboarded: true, extra: ["-aidrobe.display.appearance", "dark"])
        XCTAssert(app.tabBars.buttons["我的"].waitForExistence(timeout: 60))
        settle(4)
        shot("20-today-dark")
        app.tabBars.buttons["衣橱"].tap()
        settle(3)
        shot("21-wardrobe-dark")
        app.buttons.matching(NSPredicate(format: "label CONTAINS '打底'")).firstMatch.tap()
        settle(3)
        shot("22-item-dark")
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["我的"].tap()
        settle(3)
        shot("23-profile-dark")
    }

    /// The light on Today across the weather space, staged through the debug argument
    /// (condition, °C, hour, wind km/h, humidity %, wind direction). Pairs show the
    /// same weather under different numbers.
    func testWeatherSkies() {
        let light: [(String, String)] = [
            ("晴,24,10,6,40", "50-clear-morning"), ("晴,27,13,6,40", "51-clear-noon"), ("晴,22,17,10,45", "52-clear-evening"),
            ("多云,18,10,8,55", "53-cloudy-calm"), ("多云,18,15,38,55,西风", "54-cloudy-windy"),
            ("阴,14,10,10,70", "55-overcast"),
            ("小雨,13,10,8,90", "56-rain-light"), ("暴雨,12,10,40,95,东风", "57-rain-heavy-wind"), ("雷阵雨,20,15,25,90", "58-thunder"),
            ("小雪,-1,10,6,80", "59-snow-light"), ("大雪,-4,10,35,85,西风", "60-snow-heavy-wind"),
            ("雾,9,8,3,95", "61-fog"), ("霾,11,10,5,60", "62-haze"), ("沙尘暴,16,14,50,20,西北风", "63-sandstorm"),
            ("大风,15,11,60,35", "64-gale-clear"), ("晴,16,22,6,50", "65-night"),
        ]
        for (staged, name) in light { stage(staged, name, appearance: "light") }
        let dark: [(String, String)] = [
            ("晴,24,10,6,40", "70-dark-clear"), ("多云,18,15,38,55,西风", "71-dark-cloudy-windy"), ("阴,14,10,10,70", "72-dark-overcast"),
            ("暴雨,12,10,40,95,东风", "73-dark-rain-heavy"), ("大雪,-4,10,35,85,西风", "74-dark-snow"),
            ("沙尘暴,16,14,50,20,西北风", "75-dark-sandstorm"), ("晴,16,22,6,50", "76-dark-night"),
        ]
        for (staged, name) in dark { stage(staged, name, appearance: "dark") }
    }

    /// A quick look at direct sun only, for tuning window light and leaf shade.
    func testWeatherSun() {
        stage("晴,24,10,6,40", "50-clear-morning", appearance: "light")
        stage("晴,22,16,30,45", "52b-clear-afternoon-breezy", appearance: "light")
        stage("晴,24,10,6,40", "70-dark-clear", appearance: "dark")
    }

    private func stage(_ weather: String, _ name: String, appearance: String) {
        launch(onboarded: true, extra: ["-aidrobe.debug.weather", weather, "-aidrobe.display.appearance", appearance])
        XCTAssert(app.tabBars.buttons["我的"].waitForExistence(timeout: 60))
        settle(4)
        shot(name)
    }

    /// Stores a weather location (dev data). Set one first:
    /// `xcrun simctl location <device> set 31.23,121.47`.
    func testUseCurrentLocation() {
        launch(onboarded: true)
        app.tabBars.buttons["我的"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS '所在城市'")).firstMatch.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["使用App时允许"]
        if allow.waitForExistence(timeout: 5) { allow.tap() }
        settle(6)
        shot("30-profile-location")
        app.tabBars.buttons["今日"].tap()
        settle(5)
        shot("31-today-weather")
    }

    /// Records a wear, so it changes dev data; kept apart from the read-only walk.
    func testWearToday() {
        launch(onboarded: true)
        guard app.buttons["today.markWorn"].waitForExistence(timeout: 60) else { return }
        app.buttons["today.markWorn"].tap()
        XCTAssert(app.buttons["说说穿着感受"].waitForExistence(timeout: 15))
        settle()
        shot("13-today-worn")
        app.buttons["说说穿着感受"].tap()
        settle()
        shot("14-today-worn-feedback")
    }

    private func launch(onboarded: Bool, extra: [String] = []) {
        // The argument domain overrides stored defaults for this launch only.
        app.launchArguments = ["-aidrobe.onboarding.completed", onboarded ? "YES" : "NO"]
            + (extra.isEmpty ? ["-aidrobe.display.appearance", "light"] : extra)
        app.launch()
    }

    private func settle(_ seconds: TimeInterval = 1.5) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["WALKTHROUGH_DIR"] {
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: directory).appending(path: "\(name).png"))
        }
    }
}


/// Opt-in visual walkthrough against the app's configured development stack.
/// Each checkpoint contains both pixels and the native accessibility hierarchy.
@MainActor
final class RealDataSimulatorUITests: XCTestCase {
    private var app = XCUIApplication()
    private var input: XCUIElement { app.descendants(matching: .any)["ask.message"].firstMatch }
    private var send: XCUIElement { app.buttons["ask.send"] }

    private func launch() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AIDROBE_REAL_UI"] == "1")
        continueAfterFailure = false
        app.launchArguments = ["-aidrobe.display.appearance", "light"]
        app.launch()
        let entry = app.buttons["开发版本：以测试账号进入"]
        if entry.waitForExistence(timeout: 2) {
            try shot("A00-welcome")
            entry.tap()
            for (index, title) in ["跳过", "跳过", "直接进入"].enumerated() {
                let next = app.buttons[title]
                XCTAssertTrue(next.waitForExistence(timeout: 8))
                try shot("A00-onboarding-\(index + 1)")
                next.tap()
            }
        }
        XCTAssertTrue(app.tabBars.buttons["问问"].waitForExistence(timeout: 10))
    }

    private func shot(_ name: String) throws {
        Thread.sleep(forTimeInterval: 0.65) // Allow native navigation and keyboard transitions to finish.
        let screenshot = XCUIScreen.main.screenshot()
        let photo = XCTAttachment(screenshot: screenshot)
        photo.name = name
        photo.lifetime = .keepAlways
        add(photo)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + "-hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        if let path = ProcessInfo.processInfo.environment["WALKTHROUGH_DIR"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try screenshot.pngRepresentation.write(to: directory.appending(path: name + ".png"))
        }
    }

    private func tab(_ label: String) {
        let item = app.tabBars.buttons[label]
        XCTAssertTrue(item.waitForExistence(timeout: 10))
        item.tap()
    }

    private func findButton(_ fragment: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    private func show(_ item: XCUIElement) {
        for _ in 0..<7 {
            if item.exists && item.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(item.exists && item.isHittable)
    }

    private func privacyDialog() {
        tab("我的")
        let privacy = app.buttons["数据与隐私"]
        show(privacy)
        privacy.tap()
        let clear = findButton("清空衣橱和记录")
        show(clear)
        clear.tap()
        XCTAssertTrue(app.buttons["全部清空"].waitForExistence(timeout: 5))
    }

    func testANavigationAndHistory() throws {
        try launch()
        tab("今日")
        Thread.sleep(forTimeInterval: 2)
        try shot("A01-today")
        if app.staticTexts["1 / 3"].exists {
            for index in 2...3 {
                app.buttons["换一套"].tap()
                XCTAssertTrue(app.staticTexts["\(index) / 3"].waitForExistence(timeout: 6))
                try shot("A01-variant-\(index)")
            }
        }
        app.swipeUp()
        try shot("A02-today-scroll")
        tab("衣橱")
        Thread.sleep(forTimeInterval: 2)
        try shot("A03-wardrobe")
        // In the two-column catalogue only the garment links are image-sized tiles.
        if let tile = app.scrollViews.buttons.allElementsBoundByIndex.first(where: {
            $0.isHittable && $0.frame.height > 105 && $0.frame.width < app.frame.width * 0.7
        }) {
            tile.tap()
            try shot("A04-garment-detail")
            app.navigationBars.buttons.firstMatch.tap()
        }
        startConversation()
        try shot("A05-ask")
        input.tap()
        input.typeText("看看今天的穿搭")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        XCTAssertLessThanOrEqual(input.frame.maxY, app.keyboards.firstMatch.frame.minY + 2)
        try shot("A06-keyboard")
        app.buttons["ask.history"].tap()
        XCTAssertTrue(app.navigationBars["之前问过"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 1)
        try shot("A07-history")
        var historyRows = app.scrollViews.buttons
        if let match = ProcessInfo.processInfo.environment["AIDROBE_UI_HISTORY_MATCH"] {
            historyRows = historyRows.matching(NSPredicate(format: "label CONTAINS %@", match))
        }
        let row = historyRows.allElementsBoundByIndex.first {
            $0.isHittable && $0.frame.height >= 38 && $0.frame.width > app.frame.width * 0.6 && $0.label != "重新读取"
        }
        try XCTUnwrap(row).tap()
        XCTAssertTrue(app.buttons["新对话"].waitForExistence(timeout: 10))
        XCTAssertNotEqual(input.value as? String, "看看今天的穿搭")
        try shot("A08-history-reopened")
        let outfit = app.buttons["ask.showCurrentOutfit"]
        if outfit.exists && outfit.label.contains("当前这一套") {
            outfit.tap()
            try shot("A08b-recommended-outfit")
        }
        tab("我的")
        try shot("A09-profile")
        privacyDialog()
        try shot("A10-clear-preview")
        // iOS 27 presents this as a popover. Tapping the dimmed page dismisses it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.65)).tap()
        XCTAssertTrue(app.buttons["全部清空"].waitForNonExistence(timeout: 4))
    }

    private func startConversation() {
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        let fresh = app.buttons["新对话"].firstMatch
        if fresh.exists && fresh.isEnabled { fresh.tap() }
    }

    private func ask(_ message: String) {
        input.tap()
        input.typeText(message)
        XCTAssertTrue(send.isEnabled)
        send.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 6))
    }

    // Captures terminal, error and timeout surfaces equally. The acceptance report
    // classifies the outcome using the retained screenshots and stack observations.
    private func observeResponse(_ prefix: String) throws {
        try shot(prefix + "-sent")
        let idle = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true"),
            object: app.buttons["新对话"].firstMatch
        )
        let result = XCTWaiter.wait(for: [idle], timeout: 100)
        try shot(prefix + "-observed")
        XCTAssertEqual(result, .completed, "The submitted turn did not settle")
    }

    func testBAskAndFollowup() throws {
        try launch()
        startConversation()
        try shot("B01-new-conversation")
        ask("周末去公园散步，想穿得舒服一点。请从我的衣橱里选一套，告诉我为什么这样搭。")
        try observeResponse("B02-first")
        input.tap()
        input.typeText("如果傍晚起风，衣橱里有哪件外套可以加上？")
        try shot("B03-followup-input")
        if send.isEnabled {
            send.tap()
            try observeResponse("B04-followup")
        } else {
            try shot("B04-followup-disabled")
        }
        app.swipeUp()
        try shot("B05-conversation-scroll")
    }

    func testFLifecycle() throws {
        try launch()
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        Thread.sleep(forTimeInterval: 2)
        let body = app.scrollViews.staticTexts.allElementsBoundByIndex
            .filter { $0.isHittable }.map(\.label).filter { !$0.isEmpty }
        try shot("F01-before-background")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6))
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        try shot("F02-after-foreground")
        let visible = app.scrollViews.staticTexts.allElementsBoundByIndex.filter { $0.isHittable }.map(\.label)
        XCTAssertFalse(body.isEmpty)
        XCTAssertEqual(body, visible, "Visible Ask content changed on foreground")
    }

    func testEAccountClearAndSignOut() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_DISPOSABLE_UI"] == "1")
        let expected = try XCTUnwrap(env["AIDROBE_DISPOSABLE_USER_ID"].flatMap(UUID.init(uuidString:)))
        let defaultUser = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        guard expected != defaultUser else { return XCTFail("The default account may only preview the confirmation") }
        try launch() // XCTest installs the selected build on first launch.
        // This is the app actually installed on the same Simulator as the test runner.
        let runner = Bundle.main.bundleURL
        let bundleApps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let fm = FileManager.default
        let directories = try fm.contentsOfDirectory(at: bundleApps, includingPropertiesForKeys: nil)
        let installed = try XCTUnwrap(directories.lazy.compactMap {
            NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
        }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        guard installed["AIDROBE_APP_ENV"] as? String == "development",
              (installed["AIDROBE_DEV_USER_ID"] as? String).flatMap(UUID.init(uuidString:)) == expected else {
            return XCTFail("Installed development build does not match this disposable account")
        }
        startConversation()
        let oldMessage = "今天在家工作，帮我从现有衣橱挑件舒适的上衣。"
        ask(oldMessage)
        try observeResponse("E01-before-clear")
        XCTAssertTrue(app.staticTexts[oldMessage].exists)
        // Verify the live account owns the just-created record before using its destructive control.
        let base = try XCTUnwrap((installed["AIDROBE_API_BASE_URL"] as? String).flatMap(URL.init(string:)))
        guard ["localhost", "127.0.0.1"].contains(base.host) else {
            return XCTFail("Expected the local development stack")
        }
        var history = URLRequest(url: base.appending(path: "v1/ask/history"))
        history.setValue(expected.uuidString.lowercased(), forHTTPHeaderField: "X-User-Id")
        let (historyData, response) = try await URLSession.shared.data(for: history)
        let payload = try JSONSerialization.jsonObject(with: historyData)
        let rows = (payload as? [[String: Any]]) ?? ((payload as? [String: Any])?["data"] as? [[String: Any]])
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              rows?.contains(where: { $0["question"] as? String == oldMessage }) == true else {
            return XCTFail("No persisted pre-clear question on this disposable account")
        }
        privacyDialog()
        try shot("E02-clear-confirmation")
        app.buttons["全部清空"].tap()
        XCTAssertTrue(app.staticTexts["已清空"].waitForExistence(timeout: 10))
        try shot("E03-clear-result")
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        try shot("E04-ask-after-clear")
        XCTAssertFalse(app.staticTexts[oldMessage].exists)
        XCTAssertFalse(app.descendants(matching: .any)["ask.durable.recommendedGarments"].firstMatch.exists)
        tab("我的")
        if app.buttons["导出我的数据"].exists { app.navigationBars.buttons.firstMatch.tap() }
        let signOut = app.buttons["退出登录"]
        show(signOut)
        signOut.tap()
        XCTAssertTrue(app.buttons["开发版本：以测试账号进入"].waitForExistence(timeout: 8))
        try shot("E05-signed-out")
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        app.buttons["开发版本：以测试账号进入"].tap()
        for title in ["跳过", "跳过", "直接进入"] { app.buttons[title].tap() }
        tab("问问")
        XCTAssertTrue(app.buttons["周五面试穿什么"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts[oldMessage].exists)
        try shot("E06-after-reentry")
    }

    /// Opt-in live isolated Durable Agent OS v2.1 preflight UI run:
    /// verifies Info.plist isolation (port 18081 + disposable UUID), opens Ask,
    /// sends ONE real Qwen Ask Run through the product UI, captures live Activity /
    /// Domain Commit / projected response, and exercises Home -> foreground reconnect.
    func testGDurableLiveSingleAskAndReconnect() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_DURABLE_LIVE_UI"] == "1")
        continueAfterFailure = true

        app.launchArguments = ["-aidrobe.display.appearance", "light"]
        app.launch()

        // Verify the installed app bundle on this Simulator points strictly to 127.0.0.1:18081
        // and the disposable test user (never 18080 or the default 29-item account).
        let runner = Bundle.main.bundleURL
        let bundleApps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let directories = try FileManager.default.contentsOfDirectory(at: bundleApps, includingPropertiesForKeys: nil)
        let installed = try XCTUnwrap(directories.lazy.compactMap {
            NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
        }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        XCTAssertEqual(installed["AIDROBE_APP_ENV"] as? String, "development")
        let apiURL = try XCTUnwrap(installed["AIDROBE_API_BASE_URL"] as? String)
        XCTAssertTrue(apiURL == "http://127.0.0.1:18081" || apiURL == "http://localhost:18081", "Unexpected API URL: \(apiURL)")
        XCTAssertFalse(apiURL.contains("18080"), "Must not target legacy port 18080")
        let devUser = try XCTUnwrap(installed["AIDROBE_DEV_USER_ID"] as? String)
        XCTAssertEqual(devUser.lowercased(), "d3a7b8c1-4e92-4f6b-8d31-7a2c9e5f1048")
        XCTAssertNotEqual(devUser.lowercased(), "00000000-0000-4000-8000-000000000001")

        let entry = app.buttons["开发版本：以测试账号进入"]
        if entry.waitForExistence(timeout: 3) {
            try shot("01-welcome")
            entry.tap()
            for (index, title) in ["跳过", "跳过", "直接进入"].enumerated() {
                let next = app.buttons[title]
                if next.waitForExistence(timeout: 8) {
                    try shot("01b-onboarding-\(index + 1)")
                    next.tap()
                }
            }
        }
        XCTAssertTrue(app.tabBars.buttons["问问"].waitForExistence(timeout: 15))
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 2.5) // Allow capabilities probe + initial load to settle.
        let freshConversation = app.buttons["新对话"].firstMatch
        if freshConversation.exists && freshConversation.isEnabled {
            freshConversation.tap()
            Thread.sleep(forTimeInterval: 0.8)
        }
        try shot("02-ask-opening")

        // Send exactly ONE concise question to respect the isolated backend daily token cap.
        let question = "你好，请简单介绍一下你能怎样帮助我管理衣橱，不需要推荐具体穿搭。（iOS Durable 复验）"
        input.tap()
        input.typeText(question)
        XCTAssertTrue(send.isEnabled)
        send.tap()
        try shot("03-ask-sent")

        // Capture mid-flight activity/progress shortly after submit.
        Thread.sleep(forTimeInterval: 2.0)
        try shot("04-ask-in-progress")

        // Wait for both the Durable Run terminal state AND the canonical saved answer.
        // A generic commit acknowledgement is metadata, never a completed user-facing answer.
        let deadline = Date().addingTimeInterval(90)
        var settled = false
        let latestAnswer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        while Date() < deadline {
            let hasDomainConfirmed = app.descendants(matching: .any)["ask.durable.domainCommit.confirmed"].firstMatch.exists
            let answerText = latestAnswer.exists ? latestAnswer.label.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let hasCanonicalAnswer = !answerText.isEmpty && answerText != "已保存这条回答。"
            if hasDomainConfirmed && hasCanonicalAnswer
                && app.staticTexts["已保存"].exists {
                settled = true
                break
            }
            Thread.sleep(forTimeInterval: 1.0)
        }
        XCTAssertTrue(settled, "Durable Run must render the canonical saved answer, not only the generic commit acknowledgement")
        XCTAssertTrue(latestAnswer.exists)
        XCTAssertNotEqual(latestAnswer.label, "已保存这条回答。")
        Thread.sleep(forTimeInterval: 1.5)
        try shot("05-ask-settled")
        app.swipeUp()
        try shot("06-ask-settled-scroll")

        // Exercise real iOS background -> foreground reconnect on the live Durable Thread.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
        Thread.sleep(forTimeInterval: 3.0)
        app.activate()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 3.0)
        try shot("07-after-foreground-reconnect")
        XCTAssertTrue(latestAnswer.exists)
        XCTAssertNotEqual(latestAnswer.label, "已保存这条回答。")

        // Detach into a new conversation, then reopen the just-completed Ask from history.
        // This forces the client to restore the persisted business-conversation -> Durable
        // Thread binding created by THIS run, rather than reusing the active Thread by accident.
        let savedAnswerText = latestAnswer.label
        let newConversation = app.buttons["新对话"].firstMatch
        XCTAssertTrue(newConversation.waitForExistence(timeout: 10))
        newConversation.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        app.buttons["ask.history"].tap()
        XCTAssertTrue(app.navigationBars["之前问过"].waitForExistence(timeout: 10))
        let historicalRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", question)).firstMatch
        XCTAssertTrue(historicalRow.waitForExistence(timeout: 20), "Expected this Durable-backed Ask record in history")
        try shot("08-history")
        historicalRow.tap()
        let reopenedAnswer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        XCTAssertTrue(reopenedAnswer.waitForExistence(timeout: 20), "History reopen must restore the canonical answer")
        XCTAssertEqual(reopenedAnswer.label, savedAnswerText, "History must reopen the same saved answer")
        XCTAssertTrue(app.descendants(matching: .any)["ask.durable.domainCommit.confirmed"].firstMatch.exists)
        try shot("09-history-reopened")
    }

    /// One paid continuation against a verified synthetic wardrobe and saved trip.
    /// The original trip must remain attached to its original design revision.
    func testOReleaseCandidateRestoresTripAndContinuesDesign() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_NATIVE_ACCEPTANCE_UI"] == "1")
        continueAfterFailure = false
        let owner = try XCTUnwrap(env["AIDROBE_NATIVE_ACCEPTANCE_USER_ID"])
        let conversationID = try XCTUnwrap(env["AIDROBE_NATIVE_ACCEPTANCE_CONVERSATION_ID"])
        let packingID = try XCTUnwrap(env["AIDROBE_NATIVE_ACCEPTANCE_PACKING_ID"])
        let marker = try XCTUnwrap(env["AIDROBE_NATIVE_ACCEPTANCE_HISTORY_MARKER"])
        let oldTop = try XCTUnwrap(env["AIDROBE_NATIVE_ACCEPTANCE_OLD_TOP_ID"]).lowercased()
        let newTop = try XCTUnwrap(env["AIDROBE_NATIVE_ACCEPTANCE_NEW_TOP_ID"]).lowercased()
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:18084"))
        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
            .lazy.compactMap {
                NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
            }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        guard installed["AIDROBE_APP_ENV"] as? String == "development",
              installed["AIDROBE_API_BASE_URL"] as? String == base.absoluteString,
              (installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased() == owner.lowercased()
        else { return XCTFail("Refusing to run outside the isolated fixture") }

        func read(_ path: String) async throws -> [String: Any] {
            var request = URLRequest(url: base.appending(path: path), timeoutInterval: 15)
            request.setValue(owner, forHTTPHeaderField: "X-User-Id")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return root["data"] as? [String: Any] ?? root
        }
        func styling(_ conversation: [String: Any]) throws -> (Int, Set<String>) {
            let value = try XCTUnwrap(conversation["styling"] as? [String: Any])
            let outfit = try XCTUnwrap(value["outfit"] as? [String: Any])
            let pieces = try XCTUnwrap(outfit["items"] as? [[String: Any]])
            return (try XCTUnwrap(value["revision"] as? Int),
                    Set(pieces.compactMap { ($0["item_id"] as? String)?.lowercased() }))
        }
        func selection(_ packing: [String: Any]) throws -> [String] {
            let rows = try XCTUnwrap(packing["items"] as? [[String: Any]])
            return rows.compactMap { row in
                guard let id = row["item_id"] as? String, let day = row["day"] as? Int,
                      let scene = row["scene"] as? String else { return nil }
                return "\(day)|\(scene)|\(id.lowercased())"
            }.sorted()
        }
        let wardrobe = try await read("v1/wardrobe-items")
        let pieces = try XCTUnwrap(wardrobe["items"] as? [[String: Any]])
        // This test may only send one new design turn against synthetic clothes.
        XCTAssertEqual(pieces.count, 10)
        XCTAssertTrue(pieces.allSatisfy { ($0["title"] as? String)?.hasPrefix("fixture ") == true })
        let before = try await read("v1/ask/conversations/\(conversationID)")
        let (priorRevision, priorPieces) = try styling(before)
        XCTAssertEqual(priorRevision, 3)
        XCTAssertTrue(priorPieces.contains(oldTop) && !priorPieces.contains(newTop))
        let originalPacking = try await read("v1/packing-lists/\(packingID)")
        XCTAssertEqual(originalPacking["conversation_id"] as? String, conversationID)
        let packingSelection = try selection(originalPacking)
        XCTAssertEqual(packingSelection.count, 12)

        try launch()
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        let newConversation = app.buttons["新对话"].firstMatch
        if newConversation.exists && newConversation.isEnabled { newConversation.tap() }
        let history = app.buttons["ask.history"]
        XCTAssertTrue(history.waitForExistence(timeout: 12))
        history.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
        if !row.waitForExistence(timeout: 5) {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            search.tap()
            search.typeText(marker)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()

        let packingLink = app.buttons["ask.packingList"].firstMatch
        XCTAssertTrue(packingLink.waitForExistence(timeout: 25))
        show(packingLink)
        try shot("O01-restored-design-and-trip")
        packingLink.tap()
        let title = app.staticTexts["去北京"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "非已核实预报")).firstMatch.exists)
        let day2 = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "第 2 天 · 12月15日")).firstMatch
        show(day2)
        let reasons = app.staticTexts["packing.day.2.reasons"].firstMatch
        XCTAssertTrue(reasons.exists)
        XCTAssertTrue(reasons.label.contains("沿用设计对话里保存的搭配"))
        try shot("O02-saved-calendar-day-and-evidence")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        if !input.isHittable { show(input) }
        let question = "只把上衣换成蓝色羊毛上衣，其他衣物全部保持不变。仍是2026-12-15正式商务活动，不需要查询天气。"
        input.tap()
        input.typeText(question)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: send)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed)
        send.tap()
        let questionRow = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "ask.question.", question
        )).firstMatch
        XCTAssertTrue(questionRow.waitForExistence(timeout: 20))
        let runID = String(questionRow.identifier.dropFirst("ask.question.".count))
        XCTAssertNotNil(UUID(uuidString: runID))
        print("NATIVE_ACCEPTANCE_RUN=\(runID)")
        try shot("O03-native-followup-submitted")
        let liveMessage = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "ask.durable.liveMessage.")
        ).firstMatch
        let deadline = Date().addingTimeInterval(100)
        var terminal: [String: Any] = [:]
        var sawLive = false
        while Date() < deadline {
            if !sawLive && liveMessage.exists {
                sawLive = true
                try shot("O04-native-live-text")
            }
            terminal = try await read("platform/v1/runs/\(runID)")
            if ["completed", "failed", "interrupted", "cancelled"].contains(terminal["status"] as? String ?? "") {
                break
            }
            try await Task.sleep(for: .milliseconds(700))
        }
        XCTAssertEqual(terminal["status"] as? String, "completed")
        XCTAssertEqual(terminal["outcome_code"] as? String, "committed")
        let after = try await read("v1/ask/conversations/\(conversationID)")
        let (revision, currentPieces) = try styling(after)
        XCTAssertEqual(revision, priorRevision + 1)
        XCTAssertEqual(currentPieces, priorPieces.subtracting([oldTop]).union([newTop]))
        let revised = app.descendants(matching: .any)["ask.stylingRevision.\(revision)"].firstMatch
        XCTAssertTrue(revised.waitForExistence(timeout: 25))
        let samePacking = try await read("v1/packing-lists/\(packingID)")
        XCTAssertEqual(try selection(samePacking), packingSelection)
        XCTAssertEqual(samePacking["styling_revision_id"] as? String, originalPacking["styling_revision_id"] as? String)
        try shot("O05-new-design-original-packing-retained")
        app.terminate()
        try launch()
        tab("问问")
        XCTAssertTrue(app.staticTexts.matching(identifier: questionRow.identifier).firstMatch.waitForExistence(timeout: 25)
                      || app.descendants(matching: .any)["ask.stylingRevision.\(revision)"].firstMatch
                          .waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["ask.packingList"].firstMatch.waitForExistence(timeout: 20))
        let reopened = try await read("v1/ask/conversations/\(conversationID)")
        let messages = try XCTUnwrap(reopened["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.filter { $0["role"] as? String == "user" && $0["content"] as? String == question }.count, 1)
        XCTAssertEqual(try styling(reopened).0, revision)
        print("NATIVE_ACCEPTANCE_REVISION=\(revision) LIVE_TEXT_OBSERVED=\(sawLive)")
        try shot("O06-relaunch-continuity")
    }

    func testExecutionDetailsRestoredDisclosure() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_EXECUTION_DETAILS_UI"] == "1")
        continueAfterFailure = false
        let question = try XCTUnwrap(env["AIDROBE_EXECUTION_DETAILS_QUESTION"])
        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
            .lazy.compactMap {
                NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
            }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        XCTAssertEqual(installed["AIDROBE_APP_ENV"] as? String, "development")
        let expectedBase = env["AIDROBE_EXECUTION_DETAILS_API_URL"] ?? "http://127.0.0.1:18081"
        XCTAssertTrue(["http://127.0.0.1:18081", "http://127.0.0.1:18084"].contains(expectedBase))
        XCTAssertEqual(installed["AIDROBE_API_BASE_URL"] as? String, expectedBase)
        XCTAssertEqual((installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased(),
                       "d3a7b8c1-4e92-4f6b-8d31-7a2c9e5f1048")

        try launch()
        tab("问问")
        let history = app.buttons["ask.history"]
        XCTAssertTrue(history.waitForExistence(timeout: 12))
        history.tap()
        XCTAssertTrue(app.navigationBars["之前问过"].waitForExistence(timeout: 10))
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", question)).firstMatch
        if !row.waitForExistence(timeout: 3) {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            search.tap()
            search.typeText(question)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        let answer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 20))
        let details = app.buttons["ask.executionDetails"]
        XCTAssertTrue(details.waitForExistence(timeout: 20), "A uniquely attributable restored Ask should expose details")
        show(details)
        let content = app.descendants(matching: .any)["ask.executionDetails.content"].firstMatch
        XCTAssertEqual(details.value as? String, "已折叠")
        XCTAssertFalse(content.exists, "Restored details must be collapsed by default")
        details.tap()
        XCTAssertTrue(content.waitForExistence(timeout: 8), "Tapping should reveal the public execution status")
        XCTAssertEqual(details.value as? String, "已展开")
        if env["AIDROBE_EXECUTION_DETAILS_EXPECT_EVIDENCE"] == "1" {
            let fact = app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "理解你的情况")
            ).firstMatch
            XCTAssertTrue(fact.waitForExistence(timeout: 8), "Real saved context evidence must be visible")
        }
        if env["AIDROBE_EXECUTION_DETAILS_EXPECT_COMPARISON"] == "1" {
            let comparison = app.staticTexts["ask.executionDetails.comparison"]
            XCTAssertTrue(comparison.waitForExistence(timeout: 8), "Actual candidate comparison must be visible")
            XCTAssertTrue(app.staticTexts["已选方案"].waitForExistence(timeout: 20), "A committed comparison must identify the selected candidate")
            XCTAssertTrue(app.staticTexts["备选方案"].waitForExistence(timeout: 8), "A committed comparison must show the alternative")
            show(comparison)
        }
        try shot("execution-details-expanded")
        show(details)
        details.tap()
        XCTAssertEqual(details.value as? String, "已折叠")
        XCTAssertFalse(content.exists, "Tapping again should hide the details")
        XCTAssertTrue(answer.exists, "Expanding details must not remove the canonical answer")
        try shot("execution-details-collapsed")
    }

    /// Reuses a previously completed real-Qwen multi-garment answer so horizontal
    /// scrolling can be verified without another provider call or Run admission.
    func testJDurableRestoredMultiGarmentConversationCanScrollBothDirections() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AIDROBE_DURABLE_HISTORY_UI"] == "1")
        continueAfterFailure = false
        app.launchArguments = ["-aidrobe.display.appearance", "light"]
        app.launch()

        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil).lazy.compactMap {
            NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
        }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        guard installed["AIDROBE_APP_ENV"] as? String == "development",
              installed["AIDROBE_API_BASE_URL"] as? String == "http://127.0.0.1:18081",
              (installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased() == "d3a7b8c1-4e92-4f6b-8d31-7a2c9e5f1048"
        else { return XCTFail("Refusing to run outside the isolated disposable account") }

        let entry = app.buttons["开发版本：以测试账号进入"]
        if entry.waitForExistence(timeout: 3) {
            entry.tap()
            for title in ["跳过", "跳过", "直接进入"] {
                let next = app.buttons[title]
                if next.waitForExistence(timeout: 8) { next.tap() }
            }
        }
        tab("问问")
        // The completed C41F5A conversation is the current bookmarked Ask thread.
        // Ask history intentionally omits the currently open conversation, so
        // validate the restored canonical turn directly rather than selecting a
        // duplicate history row for the same active conversation.
        let marker = "简洁助手复验 multi light C41F5A"
        let question = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 20), "The previously completed real-Qwen turn should restore from its current conversation bookmark")
        let answer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 20))
        XCTAssertTrue(answer.label.contains("四件上装各有分工"))
        XCTAssertTrue(app.descendants(matching: .any)["ask.durable.domainCommit.confirmed"].firstMatch.waitForExistence(timeout: 15))
        try shot("J01-restored-multi-conversation")

        let expectedItems: [String: String] = [
            "14dd85ca-3304-4b61-b111-de83b1ad95df": "多卡复验黑色长袖衫",
            "d716fa99-a04a-4b2a-9da2-a7e572d2c07e": "聚焦验收白色圆领T恤",
            "03cc4314-a47a-4107-adb7-1af87c0cddd0": "多卡复验浅蓝衬衫",
            "91f99fb7-f03d-4976-a86a-c0544527d63e": "多卡复验藏青条纹衫"
        ]
        let prefix = "ask.durable.garment."
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        let expectedIDs = Set(expectedItems.keys.map { prefix + $0 })
        func assertCards() {
            XCTAssertEqual(cards.count, 4)
            XCTAssertEqual(Set(cards.allElementsBoundByIndex.map(\.identifier)), expectedIDs)
            for name in expectedItems.values {
                XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", name)).count, 1)
            }
        }
        assertCards()
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).count, 1)
        XCTAssertFalse(cards.matching(NSPredicate(format: "value == %@", "已聚焦")).firstMatch.exists,
                       "Opening completed history must not replay the previous transient focus")
        XCTAssertFalse(app.staticTexts["处理进度"].exists)
        XCTAssertFalse(app.staticTexts["处理完成"].exists)
        try shot("J02-four-cards-in-history")

        let spatialOrder = cards.allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
        let first = try XCTUnwrap(spatialOrder.first)
        let last = try XCTUnwrap(spatialOrder.last)
        XCTAssertGreaterThan(last.frame.maxX, app.frame.maxX + 2, "Four native cards should form a horizontally scrollable row")
        let y = first.frame.midY / app.frame.height
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: y))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: y))

        // A right-to-left finger swipe moves the content toward its right edge.
        right.press(forDuration: 0.05, thenDragTo: left)
        let rightDeadline = Date().addingTimeInterval(5)
        while Date() < rightDeadline && (!last.isHittable || last.frame.maxX > app.frame.maxX + 2) {
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertTrue(last.isHittable && last.frame.maxX <= app.frame.maxX + 2,
                      "Rightmost garment should scroll fully into reach")
        assertCards()
        try shot("J03-rightmost-card-visible")

        // A left-to-right finger swipe restores the leading cards.
        left.press(forDuration: 0.05, thenDragTo: right)
        let leftDeadline = Date().addingTimeInterval(5)
        while Date() < leftDeadline && (!first.isHittable || first.frame.minX < app.frame.minX - 2) {
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertTrue(first.isHittable && first.frame.minX >= app.frame.minX - 2,
                      "Leftmost garment should scroll back into reach")
        assertCards()
        XCTAssertEqual(answer.label, "四件上装各有分工：黑色上衣正式度居中（50），最百搭，适合通勤与稍正式的场合；蓝色上衣同为50，比黑色柔和，适合日常办公与半正式搭配；白色上衣偏休闲（30），适合周末或叠穿提亮；藏青上衣同样偏休闲（30），更适合日常与轻松场合。把镜头聚焦在黑色长袖衫上：它是这四件里适用场景最广的一件，四季可穿、极简经典版型，配深色下装显利落，配浅色下装则更醒目，是衣橱里的安全牌。")
        try shot("J04-leftmost-card-restored")
    }

    /// Reopens a completed canonical Ask created by the live API smoke test.
    /// No new Ask/Provider request is issued: the test validates iOS capability
    /// discovery, event replay, conversation hydration, weather composition,
    /// and the native garment card against the already-saved Run.
    func testKDurableRestoredCanonicalAnswerAndWeather() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_DURABLE_RESTORE_UI"] == "1")
        continueAfterFailure = false

        let expectedUser = try XCTUnwrap(env["AIDROBE_DURABLE_RESTORE_USER_ID"])
        let question = try XCTUnwrap(env["AIDROBE_DURABLE_RESTORE_QUESTION"])
        let itemID = try XCTUnwrap(env["AIDROBE_DURABLE_RESTORE_ITEM_ID"])
        let itemName = try XCTUnwrap(env["AIDROBE_DURABLE_RESTORE_ITEM_NAME"])

        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
            .lazy.compactMap {
                NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
            }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        XCTAssertEqual(installed["AIDROBE_APP_ENV"] as? String, "development")
        XCTAssertEqual(installed["AIDROBE_API_BASE_URL"] as? String, "http://127.0.0.1:18081")
        XCTAssertEqual((installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased(), expectedUser.lowercased())

        try launch()
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        let history = app.buttons["ask.history"]
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        history.tap()
        XCTAssertTrue(app.navigationBars["之前问过"].waitForExistence(timeout: 10))

        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", question)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "The completed live Ask should be present in conversation history")
        try shot("K01-live-canonical-history")
        row.tap()

        let answer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 20), "The saved canonical answer must render in the native Ask timeline")
        XCTAssertNotEqual(answer.label, "已保存这条回答。")
        XCTAssertTrue(app.descendants(matching: .any)["ask.durable.domainCommit.confirmed"].firstMatch
            .waitForExistence(timeout: 20), "The Durable Thread replay must restore its confirmed domain commit")

        let weather = app.descendants(matching: .any)["ask.component.weather"].firstMatch
        XCTAssertTrue(weather.waitForExistence(timeout: 20), "The structured weather context must become a native weather component")
        XCTAssertTrue(weather.label.contains("深圳"))
        XCTAssertTrue(weather.label.contains("小雨"))
        XCTAssertTrue(weather.label.contains("28°"))
        XCTAssertTrue(weather.label.contains("80%"))

        let garmentID = "ask.durable.garment.\(itemID.lowercased())"
        let garment = app.buttons[garmentID].firstMatch
        XCTAssertTrue(garment.waitForExistence(timeout: 20), "The exact referenced wardrobe item must render as a native garment card")
        XCTAssertTrue(garment.label.contains(itemName))
        XCTAssertEqual(
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "ask.durable.garment.")).count,
            1,
            "The single referenced garment must not be duplicated"
        )
        try shot("K02-canonical-answer-weather-and-garment")
    }

    /// Opt-in real-provider acceptance for the canonical-answer live path.
    /// Unlike testK (history restore), this sends one new Ask through iOS and
    /// verifies the same timeline question identity after post-terminal
    /// hydration supplies native weather and garment components. The live
    /// phase is captured if observable; the reducer integration test verifies
    /// ordering deterministically without requiring an artificial UI dwell.
    func testLDurableCanonicalLiveStreamAndStructuredHydration() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_DURABLE_CANONICAL_LIVE_UI"] == "1")
        continueAfterFailure = false

        let expectedUser = try XCTUnwrap(env["AIDROBE_DURABLE_CANONICAL_LIVE_USER_ID"])
        let question = try XCTUnwrap(env["AIDROBE_DURABLE_CANONICAL_LIVE_QUESTION"])
        let itemID = try XCTUnwrap(env["AIDROBE_DURABLE_CANONICAL_LIVE_ITEM_ID"])
        let itemName = try XCTUnwrap(env["AIDROBE_DURABLE_CANONICAL_LIVE_ITEM_NAME"])

        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
            .lazy.compactMap {
                NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
            }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        XCTAssertEqual(installed["AIDROBE_APP_ENV"] as? String, "development")
        XCTAssertEqual(installed["AIDROBE_API_BASE_URL"] as? String, "http://127.0.0.1:18081")
        XCTAssertEqual((installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased(), expectedUser.lowercased())

        try launch()
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        try await Task.sleep(for: .seconds(2)) // Capabilities discovery must complete before choosing the Durable path.
        let freshConversation = app.buttons["新对话"].firstMatch
        if freshConversation.exists && freshConversation.isEnabled {
            freshConversation.tap()
            try await Task.sleep(for: .milliseconds(600))
        }

        input.tap()
        input.typeText(question)
        XCTAssertTrue(send.isEnabled)
        send.tap()
        let questionRow = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "ask.question.", question
        )).firstMatch
        XCTAssertTrue(questionRow.waitForExistence(timeout: 15))
        let stableQuestionID = questionRow.identifier
        let shouldRelaunch = env["AIDROBE_DURABLE_CANONICAL_RELAUNCH_UI"] == "1"
        print("DURABLE_ACCEPTANCE_RUN_ROW_ID=\(stableQuestionID)")
        if shouldRelaunch {
            let commit = app.descendants(matching: .any)["ask.durable.domainCommit.confirmed"].firstMatch
            XCTAssertFalse(commit.exists, "Must terminate before the first domain commit is displayed")
            print("DURABLE_ACCEPTANCE_TERMINATING_BEFORE_COMMIT")
            app.terminate()
            try launch()
            tab("问问")
            XCTAssertTrue(app.staticTexts.matching(identifier: stableQuestionID).firstMatch.waitForExistence(timeout: 25),
                          "Relaunch must recover the original first-Ask Run row, even without a saved conversation")
            try shot("L01R-recovered-original-question")
        } else {
            try shot("L01-canonical-live-question-submitted")
        }

        let liveMessage = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "ask.durable.liveMessage.")
        ).firstMatch
        let finalAnswer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        let weather = app.descendants(matching: .any)["ask.component.weather"].firstMatch
        let garment = app.buttons["ask.durable.garment.\(itemID.lowercased())"].firstMatch
        let confirmed = app.descendants(matching: .any)["ask.durable.domainCommit.confirmed"].firstMatch

        // The canonical live message is rendered from Thread events. It must
        // precede the conversation GET that hydrates structured Ask data.
        let liveDeadline = Date().addingTimeInterval(90)
        var sawLiveBeforeHydration = false
        while Date() < liveDeadline {
            if liveMessage.exists && !finalAnswer.exists && !weather.exists {
                sawLiveBeforeHydration = true
                try shot("L02-live-message-before-structured-hydration")
                break
            }
            if finalAnswer.exists && weather.exists { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        // An actual provider may deliver RUN_FINISHED immediately after the
        // last delta. Do not force a product delay to satisfy UI polling.
        if !sawLiveBeforeHydration {
            print("Live interval coalesced by UI polling; deterministic integration test covers stream-before-hydration.")
        }

        let settleDeadline = Date().addingTimeInterval(90)
        var settled = false
        while Date() < settleDeadline {
            if confirmed.exists && finalAnswer.exists && weather.exists {
                settled = true
                break
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertTrue(settled, "The completed Run must hydrate its canonical answer and structured components")
        XCTAssertTrue(garment.waitForExistence(timeout: 5), "The verified wardrobe item must be rendered")
        XCTAssertTrue(app.staticTexts.matching(identifier: stableQuestionID).firstMatch.exists)
        XCTAssertEqual(app.staticTexts.matching(identifier: stableQuestionID).count, 1)
        XCTAssertFalse(liveMessage.exists, "The final answer must not duplicate live prose")
        XCTAssertNotEqual(finalAnswer.label.trimmingCharacters(in: .whitespacesAndNewlines), "已保存这条回答。")
        // Real providers may select current conditions or the daily forecast.
        // Resolve the exact answer through the original Run, never through
        // "latest history" or a hard-coded forecast. Only the isolated dev
        // API is permitted (asserted before launch).
        let runPrefix = "ask.question."
        XCTAssertTrue(stableQuestionID.hasPrefix(runPrefix))
        let runID = String(stableQuestionID.dropFirst(runPrefix.count))
        XCTAssertNotNil(UUID(uuidString: runID))
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:18081"))

        func readObject(_ path: String) async throws -> [String: Any] {
            var request = URLRequest(url: base.appending(path: path), timeoutInterval: 10)
            request.setValue(expectedUser, forHTTPHeaderField: "X-User-Id")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        let run = try await readObject("platform/v1/runs/\(runID)")
        XCTAssertEqual((run["run_id"] as? String)?.lowercased(), runID.lowercased())
        XCTAssertEqual(run["status"] as? String, "completed")
        XCTAssertEqual(run["outcome_code"] as? String, "committed")
        let threadID = try XCTUnwrap(run["thread_id"] as? String)
        let snapshot = try await readObject("platform/v1/threads/\(threadID)/snapshot")
        let state = try XCTUnwrap(snapshot["state_projection"] as? [String: Any])
        let aidrobe = try XCTUnwrap(state["aidrobe"] as? [String: Any])
        let answerID = try XCTUnwrap(aidrobe["answer_id"] as? String)
        XCTAssertEqual((aidrobe["item_ids"] as? [String])?.map { $0.lowercased() }, [itemID.lowercased()])
        let durable = try XCTUnwrap(state["com.example.durable"] as? [String: Any])
        let commit = try XCTUnwrap(durable["domain_commit"] as? [String: Any])
        XCTAssertEqual(commit["status"] as? String, "confirmed")
        let revisions = try XCTUnwrap(commit["domain_revisions"] as? [[String: Any]])
        let conversationID = try XCTUnwrap(revisions.first {
            $0["aggregate_type"] as? String == "ask_conversation"
        }?["aggregate_id"] as? String)
        let conversation = try await readObject("v1/ask/conversations/\(conversationID)")
        let messages = try XCTUnwrap(conversation["messages"] as? [[String: Any]])
        let answer = try XCTUnwrap(messages.first {
            $0["role"] as? String == "assistant" && $0["ask_session_id"] as? String == answerID
        })
        XCTAssertEqual((answer["item_refs"] as? [String])?.map { $0.lowercased() }, [itemID.lowercased()])
        let weatherContexts = try XCTUnwrap(answer["weather_contexts"] as? [[String: Any]])
        let expectedWeather = try XCTUnwrap(weatherContexts.first)
        let city = try XCTUnwrap(expectedWeather["location_name"] as? String)
        let condition = try XCTUnwrap(expectedWeather["condition"] as? String)
        let temperature = try XCTUnwrap(expectedWeather["temperature_c"] as? Double)
        let rain = try XCTUnwrap(expectedWeather["rain_probability"] as? Double)
        let kind = try XCTUnwrap(expectedWeather["kind"] as? String)
        XCTAssertTrue(["current", "daily_forecast"].contains(kind))
        XCTAssertTrue(city.contains("深圳"))
        XCTAssertTrue(weather.label.contains(city))
        XCTAssertTrue(weather.label.contains(condition))
        XCTAssertTrue(weather.label.contains("\(Int(temperature.rounded()))°"))
        XCTAssertTrue(weather.label.contains("降雨概率 \(Int((rain * 100).rounded()))%"))
        print("DURABLE_ACCEPTANCE_CANONICAL_WEATHER=\(kind),\(condition),\(temperature),\(rain)")
        XCTAssertTrue(garment.label.contains(itemName))
        XCTAssertEqual(
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "ask.durable.garment.")).count,
            1,
            "The canonical reference and the live projection must resolve to one native garment card"
        )
        try shot("L03-canonical-answer-weather-and-garment")
    }

    /// Exercises preference memory and conversation continuity through two
    /// real Durable Runs, not just the legacy /v1/ask route.
    func testMDurableMultiTurnPreferenceMemoryContinuity() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_DURABLE_CANONICAL_LIVE_UI"] == "1")
        continueAfterFailure = false

        let expectedUser = try XCTUnwrap(env["AIDROBE_DURABLE_CANONICAL_LIVE_USER_ID"])
        let itemID = try XCTUnwrap(env["AIDROBE_DURABLE_CANONICAL_LIVE_ITEM_ID"])
        let itemName = try XCTUnwrap(env["AIDROBE_DURABLE_CANONICAL_LIVE_ITEM_NAME"])

        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
            .lazy.compactMap {
                NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
            }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        XCTAssertEqual(installed["AIDROBE_APP_ENV"] as? String, "development")
        XCTAssertEqual(installed["AIDROBE_API_BASE_URL"] as? String, "http://127.0.0.1:18081")
        XCTAssertEqual((installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased(), expectedUser.lowercased())
        let baseString = try XCTUnwrap(installed["AIDROBE_API_BASE_URL"] as? String)
        let base = try XCTUnwrap(URL(string: baseString))

        func getJSON(_ path: String) async throws -> [String: Any] {
            var request = URLRequest(url: base.appending(path: path), timeoutInterval: 10)
            request.setValue(expectedUser, forHTTPHeaderField: "X-User-Id")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func committedConversationID(for runID: String) async throws -> (String, String) {
            let run = try await getJSON("platform/v1/runs/\(runID)")
            XCTAssertEqual((run["run_id"] as? String)?.lowercased(), runID.lowercased())
            XCTAssertEqual(run["status"] as? String, "completed")
            XCTAssertEqual(run["outcome_code"] as? String, "committed")
            let threadID = try XCTUnwrap(run["thread_id"] as? String)
            let snapshot = try await getJSON("platform/v1/threads/\(threadID)/snapshot")
            let state = try XCTUnwrap(snapshot["state_projection"] as? [String: Any])
            let durable = try XCTUnwrap(state["com.example.durable"] as? [String: Any])
            let commit = try XCTUnwrap(durable["domain_commit"] as? [String: Any])
            XCTAssertEqual(commit["status"] as? String, "confirmed")
            let revisions = try XCTUnwrap(commit["domain_revisions"] as? [[String: Any]])
            let conversationID = try XCTUnwrap(revisions.first {
                $0["aggregate_type"] as? String == "ask_conversation"
            }?["aggregate_id"] as? String)
            return (threadID, conversationID)
        }

        func livePreferences() async throws -> [[String: Any]] {
            let response = try await getJSON("v1/profile/memory")
            let data = try XCTUnwrap(response["data"] as? [String: Any])
            return try XCTUnwrap(data["preferences"] as? [[String: Any]])
        }

        try launch()
        tab("问问")
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        try await Task.sleep(for: .seconds(2))
        let freshConversation = app.buttons["新对话"].firstMatch
        if freshConversation.exists && freshConversation.isEnabled {
            freshConversation.tap()
            try await Task.sleep(for: .milliseconds(600))
        }

        let before = try await livePreferences()
        XCTAssertFalse(before.contains { ($0["display_text"] as? String)?.contains("红色") == true })

        let firstQuestion = "我不喜欢红色，只推荐一件上衣。"
        input.tap()
        input.typeText(firstQuestion)
        XCTAssertTrue(send.isEnabled)
        send.tap()
        let firstQuestionRow = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "ask.question.", firstQuestion
        )).firstMatch
        XCTAssertTrue(firstQuestionRow.waitForExistence(timeout: 15))
        let firstRunID = String(firstQuestionRow.identifier.dropFirst("ask.question.".count))
        XCTAssertNotNil(UUID(uuidString: firstRunID))
        let firstAnswer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        XCTAssertTrue(firstAnswer.waitForExistence(timeout: 90))
        let firstGarment = app.buttons["ask.durable.garment.\(itemID.lowercased())"].firstMatch
        XCTAssertTrue(firstGarment.waitForExistence(timeout: 10), "The first turn should reference the verified white top")
        XCTAssertTrue(firstGarment.label.contains(itemName))
        try shot("M01-preference-remembered-first-turn")

        let firstCommit = try await committedConversationID(for: firstRunID)
        let afterRemember = try await livePreferences()
        XCTAssertTrue(afterRemember.contains {
            ($0["display_text"] as? String)?.contains("红色") == true
        }, "The first Durable Run must persist the explicit negative colour preference")

        let secondQuestion = "请忘记我不喜欢红色，再只推荐一件休闲上衣。"
        input.tap()
        input.typeText(secondQuestion)
        XCTAssertTrue(send.isEnabled)
        send.tap()
        let secondQuestionRow = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "ask.question.", secondQuestion
        )).firstMatch
        XCTAssertTrue(secondQuestionRow.waitForExistence(timeout: 15))
        let secondRunID = String(secondQuestionRow.identifier.dropFirst("ask.question.".count))
        XCTAssertNotEqual(firstRunID, secondRunID)
        let secondAnswer = app.staticTexts.matching(identifier: "ask.answer").element(boundBy: 1)
        XCTAssertTrue(secondAnswer.waitForExistence(timeout: 90))
        XCTAssertTrue(app.buttons.matching(
            identifier: "ask.durable.garment.\(itemID.lowercased())"
        ).firstMatch.waitForExistence(timeout: 10))
        try shot("M02-preference-forgotten-second-turn")

        let secondCommit = try await committedConversationID(for: secondRunID)
        XCTAssertEqual(firstCommit.0, secondCommit.0, "Both business Runs must remain in one Durable Thread")
        XCTAssertEqual(firstCommit.1, secondCommit.1, "Both turns must retain the same Ask conversation")
        let conversation = try await getJSON("v1/ask/conversations/\(firstCommit.1)")
        XCTAssertTrue(
            conversation["design_brief"] == nil || conversation["design_brief"] is NSNull,
            "An ordinary preference follow-up must not implicitly create a Designer Session"
        )
        let messages = try XCTUnwrap(conversation["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages.filter { $0["role"] as? String == "user" }.count, 2)
        let assistantMessages = messages.filter { $0["role"] as? String == "assistant" }
        XCTAssertEqual(assistantMessages.count, 2)
        for message in assistantMessages {
            let refs = try XCTUnwrap(message["item_refs"] as? [String])
            XCTAssertEqual(refs.map { $0.lowercased() }, [itemID.lowercased()])
        }

        let afterForget = try await livePreferences()
        XCTAssertFalse(afterForget.contains {
            ($0["display_text"] as? String)?.contains("红色") == true
        }, "The second Durable Run must soft-delete the preference the user asked to forget")
        XCTAssertTrue(app.staticTexts.matching(identifier: firstQuestionRow.identifier).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(identifier: secondQuestionRow.identifier).firstMatch.exists)
    }

    /// Real UI continuity for a persisted Designer Session adopted by Durable AG-UI.
    /// The first design turn starts from Today (legacy Ask with a base outfit); the
    /// next two user turns must be distinct Durable Runs on one Thread/conversation.
    func testNDurableDesignerSessionContinuityAcrossRuns() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIDROBE_DURABLE_DESIGNER_LIVE_UI"] == "1")
        continueAfterFailure = false

        let expectedUser = try XCTUnwrap(env["AIDROBE_DURABLE_DESIGNER_LIVE_USER_ID"])
        let itemID = try XCTUnwrap(env["AIDROBE_DURABLE_DESIGNER_LIVE_ITEM_ID"])
        let itemName = try XCTUnwrap(env["AIDROBE_DURABLE_DESIGNER_LIVE_ITEM_NAME"])
        let casualBottomID = try XCTUnwrap(env["AIDROBE_DURABLE_DESIGNER_LIVE_CASUAL_BOTTOM_ID"])
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:18081"))

        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
            .lazy.compactMap {
                NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
            }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        XCTAssertEqual(installed["AIDROBE_APP_ENV"] as? String, "development")
        XCTAssertEqual(installed["AIDROBE_API_BASE_URL"] as? String, base.absoluteString)
        XCTAssertEqual((installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased(), expectedUser.lowercased())

        func readObject(_ path: String) async throws -> [String: Any] {
            var request = URLRequest(url: base.appending(path: path), timeoutInterval: 15)
            request.setValue(expectedUser, forHTTPHeaderField: "X-User-Id")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return root["data"] as? [String: Any] ?? root
        }

        func readArray(_ path: String) async throws -> [[String: Any]] {
            var request = URLRequest(url: base.appending(path: path), timeoutInterval: 15)
            request.setValue(expectedUser, forHTTPHeaderField: "X-User-Id")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
            let raw = try JSONSerialization.jsonObject(with: data)
            if let rows = raw as? [[String: Any]] { return rows }
            let root = try XCTUnwrap(raw as? [String: Any])
            if let rows = root["items"] as? [[String: Any]] { return rows }
            if let rows = root["data"] as? [[String: Any]] { return rows }
            if let data = root["data"] as? [String: Any], let rows = data["items"] as? [[String: Any]] {
                return rows
            }
            XCTFail("Ask history did not return an item list")
            return []
        }

        func extractConversationID(from row: [String: Any]) -> String? {
            row["conversation_id"] as? String ?? row["conversationId"] as? String
        }

        func historyConversation(for marker: String) async throws -> String {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                let rows = try await readArray("v1/ask/history")
                if let row = rows.first(where: {
                    let question = $0["question"] as? String
                        ?? $0["last_question"] as? String
                        ?? $0["title"] as? String
                        ?? ""
                    return question.contains(marker)
                }), let id = extractConversationID(from: row) {
                    return id
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw NSError(domain: "DesignerSessionAcceptance", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The initial legacy Ask conversation was not found in history"])
        }

        func waitForRun(_ runID: String) async throws -> [String: Any] {
            let deadline = Date().addingTimeInterval(120)
            var latest: [String: Any] = [:]
            while Date() < deadline {
                latest = try await readObject("platform/v1/runs/\(runID)")
                let status = latest["status"] as? String ?? ""
                if status == "completed" || status == "failed" || status == "interrupted" {
                    return latest
                }
                try await Task.sleep(for: .seconds(1))
            }
            return latest
        }

        func committedRun(_ runID: String, expectedConversationID: String) async throws -> (String, Int) {
            let run = try await waitForRun(runID)
            XCTAssertEqual((run["run_id"] as? String)?.lowercased(), runID.lowercased())
            XCTAssertEqual(run["status"] as? String, "completed")
            XCTAssertEqual(run["outcome_code"] as? String, "committed")
            let threadID = try XCTUnwrap(run["thread_id"] as? String)
            let snapshot = try await readObject("platform/v1/threads/\(threadID)/snapshot")
            let state = try XCTUnwrap(snapshot["state_projection"] as? [String: Any])
            let durable = try XCTUnwrap(state["com.example.durable"] as? [String: Any])
            let commit = try XCTUnwrap(durable["domain_commit"] as? [String: Any])
            XCTAssertEqual(commit["status"] as? String, "confirmed")
            let revisions = try XCTUnwrap(commit["domain_revisions"] as? [[String: Any]])
            let conversationRevision = try XCTUnwrap(revisions.first {
                $0["aggregate_type"] as? String == "ask_conversation"
            })
            XCTAssertEqual(conversationRevision["aggregate_id"] as? String, expectedConversationID)
            return (threadID, try XCTUnwrap(conversationRevision["revision"] as? Int))
        }

        func assertDesignerBrief(_ conversationID: String) async throws -> (Int, Set<String>) {
            let conversation = try await readObject("v1/ask/conversations/\(conversationID)")
            let brief = try XCTUnwrap(conversation["design_brief"] as? [String: Any],
                                      "The conversation must remain a Designer Session")
            let revision = try XCTUnwrap(brief["revision"] as? Int)
            let constraints = try XCTUnwrap(brief["constraints"] as? [String: Any])
            let locked = Set((constraints["locked_item_ids"] as? [String] ?? []).map { $0.lowercased() })
            XCTAssertTrue(locked.contains(itemID.lowercased()),
                          "The explicitly locked white shirt must survive every Designer Session revision")
            return (revision, locked)
        }

        // Live acceptance requires prepared synthetic fixtures. Do not mutate
        // garment metadata to make a test pass; fail before sending if the
        // supplied wardrobe cannot support the intended design.
        let wardrobe = try await readObject("v1/wardrobe-items")
        let wardrobeItems = try XCTUnwrap(wardrobe["items"] as? [[String: Any]])
        let lockedTop = try XCTUnwrap(wardrobeItems.first {
            ($0["item_id"] as? String)?.lowercased() == itemID.lowercased()
        }, "The isolated test account must contain the seeded locked top")
        XCTAssertEqual(lockedTop["category"] as? String, "top")
        XCTAssertEqual(lockedTop["status"] as? String, "wearable")
        XCTAssertTrue((lockedTop["season_tags"] as? [String] ?? []).contains("all_season"))
        let casualBottom = try XCTUnwrap(wardrobeItems.first {
            ($0["item_id"] as? String)?.lowercased() == casualBottomID.lowercased()
        }, "The isolated test account must contain the seeded casual bottom")
        XCTAssertEqual(casualBottom["category"] as? String, "bottom")
        XCTAssertEqual(casualBottom["status"] as? String, "wearable")
        XCTAssertEqual(casualBottom["formality_score"] as? Int, 30)
        XCTAssertTrue((casualBottom["season_tags"] as? [String] ?? []).contains("all_season"))
        let priorConversations = Set(try await readArray("v1/ask/history").compactMap { extractConversationID(from: $0) })
        let recommendation = try await readObject("v1/recommendations/first-outfit")
        let outfit = try XCTUnwrap(recommendation["first_outfit"] as? [String: Any],
                                   "The isolated test wardrobe must contain a feasible top/bottom/shoes outfit")
        let outfitItems = try XCTUnwrap(outfit["items"] as? [[String: Any]])
        let outfitCategories = Set(outfitItems.compactMap { $0["category"] as? String })
        XCTAssertEqual(outfitCategories, Set(["top", "bottom", "shoes"]))
        XCTAssertTrue(outfitItems.contains {
            let id = $0["item_id"] as? String ?? $0["itemId"] as? String ?? $0["id"] as? String ?? ""
            return id.lowercased() == itemID.lowercased()
        }, "The first outfit must contain the exact synthetic shirt under test")

        let marker = "DESIGNER_CONTINUITY_\(UUID().uuidString.prefix(8))"
        let firstQuestion = "以今天这套为基础，设计一版简洁通勤搭配。请锁定\(itemName)，后续所有调整都必须保留这件衣物。（\(marker)）"
        let secondQuestion = "请把下装调整为原色直筒牛仔裤，白色运动鞋保持不变；保留已经锁定的\(itemName)，不要增加其他上衣或下装。"
        let thirdQuestion = "继续保留\(itemName)、原色直筒牛仔裤和白色运动鞋，不再替换衣物；只优化这套穿着时的舒适度。"

        func waitUntilEnabled(_ element: XCUIElement) -> Bool {
            let ready = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "enabled == true"), object: element
            )
            return XCTWaiter.wait(for: [ready], timeout: 15) == .completed
        }

        try launch()
        tab("今日")
        let discuss = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "聊聊这套")).firstMatch
        XCTAssertTrue(discuss.waitForExistence(timeout: 30), "Today must expose the seeded outfit's design entry")
        show(discuss)
        discuss.tap()

        let input = app.descendants(matching: .any)["ask.message"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 20))
        input.tap()
        input.typeText(firstQuestion)
        let send = app.buttons["ask.send"].firstMatch
        XCTAssertTrue(waitUntilEnabled(send))
        send.tap()

        let firstQuestionRow = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "ask.question.", firstQuestion
        )).firstMatch
        XCTAssertTrue(firstQuestionRow.waitForExistence(timeout: 20))
        let firstAnswer = app.staticTexts.matching(identifier: "ask.answer").firstMatch
        XCTAssertTrue(firstAnswer.waitForExistence(timeout: 120),
                      "The first design turn must persist a canonical answer before Durable continuation")
        let conversationID = try await historyConversation(for: marker)
        let (initialRevision, initialLocks) = try await assertDesignerBrief(conversationID)
        XCTAssertTrue(initialLocks.contains(itemID.lowercased()))

        // The initial turn intentionally starts from a base outfit. Once it is
        // saved, the next two submissions must switch to the Durable controller.
        try await Task.sleep(for: .seconds(2))
        func sendDurableTurn(_ question: String, screenshot: String, priorAnswers: Int) async throws
            -> (String, String, Int) {
            input.tap()
            input.typeText(question)
            XCTAssertTrue(waitUntilEnabled(send))
            send.tap()
            let row = app.staticTexts.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label == %@", "ask.question.", question
            )).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 20))
            let runID = String(row.identifier.dropFirst("ask.question.".count))
            XCTAssertNotNil(UUID(uuidString: runID), "A Durable question row must be keyed by its Run UUID")
            let runResult = try await committedRun(runID, expectedConversationID: conversationID)
            let briefResult = try await assertDesignerBrief(conversationID)
            XCTAssertEqual(briefResult.0, runResult.1,
                           "The committed Thread revision and Designer Session revision must agree")
            XCTAssertGreaterThan(briefResult.0, initialRevision)
            XCTAssertTrue(briefResult.1.contains(itemID.lowercased()))
            let answers = app.staticTexts.matching(identifier: "ask.answer")
            let presented = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "count >= %d", priorAnswers + 1), object: answers
            )
            XCTAssertEqual(XCTWaiter.wait(for: [presented], timeout: 30), .completed)
            try shot(screenshot)
            return (runID, runResult.0, briefResult.0)
        }

        let second = try await sendDurableTurn(secondQuestion, screenshot: "N01-designer-second-durable-run", priorAnswers: 1)
        let third = try await sendDurableTurn(thirdQuestion, screenshot: "N02-designer-third-durable-run", priorAnswers: 2)
        print("DESIGNER_CONTINUITY_CONVERSATION=\(conversationID)")
        print("DESIGNER_CONTINUITY_THREAD=\(second.1)")
        print("DESIGNER_CONTINUITY_RUNS=\(second.0),\(third.0)")
        print("DESIGNER_CONTINUITY_REVISIONS=\(initialRevision),\(second.2),\(third.2)")
        XCTAssertNotEqual(second.0, third.0, "Each user turn must receive its own Durable Run ID")
        XCTAssertEqual(second.1, third.1, "Both Durable Runs must reuse one Thread")
        XCTAssertGreaterThan(third.2, second.2, "The Designer Session revision must advance monotonically")

        let finalConversation = try await readObject("v1/ask/conversations/\(conversationID)")
        let conversationsAfter = Set(try await readArray("v1/ask/history").compactMap { extractConversationID(from: $0) })
        XCTAssertEqual(conversationsAfter.subtracting(priorConversations), Set([conversationID]),
                       "The three turns must create exactly one new Ask Conversation / Designer Session")
        let messages = try XCTUnwrap(finalConversation["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 6, "One initial design turn plus two Durable turns must remain in one conversation")
        XCTAssertEqual(messages.filter { $0["role"] as? String == "user" }.count, 3)
        let assistants = messages.filter { $0["role"] as? String == "assistant" }
        XCTAssertEqual(assistants.count, 3)
        let durableAssistants = Array(assistants.dropFirst())
        XCTAssertEqual(durableAssistants.count, 2)
        for message in durableAssistants {
            let refs = try XCTUnwrap(message["item_refs"] as? [String])
            XCTAssertEqual(refs.count, 3, "Each Durable design turn must persist a verified complete outfit")
            XCTAssertTrue(refs.map { $0.lowercased() }.contains(itemID.lowercased()),
                          "Every Durable design turn must retain the explicitly locked wardrobe item")
            XCTAssertTrue(refs.map { $0.lowercased() }.contains(casualBottomID.lowercased()),
                          "The explicitly requested casual bottom must persist across both Durable turns")
            let snapshots = try XCTUnwrap(message["item_ref_snapshots"] as? [[String: Any]])
            XCTAssertEqual(snapshots.count, 3, "Every cited item must have an authoritative garment snapshot")
            let snapshotIDs = Set(snapshots.compactMap { $0["item_id"] as? String }.map { $0.lowercased() })
            XCTAssertEqual(snapshotIDs, Set(refs.map { $0.lowercased() }))
            let categories = Set(snapshots.compactMap { $0["category"] as? String })
            XCTAssertEqual(categories, Set(["top", "bottom", "shoes"]))
            let brief = try XCTUnwrap(message["design_brief"] as? [String: Any])
            XCTAssertEqual(brief["needs_outfit_update"] as? Bool, false,
                           "A completed Durable design turn must finish the requested outfit update")
        }
        let finalBrief = try XCTUnwrap(finalConversation["design_brief"] as? [String: Any])
        XCTAssertEqual(finalBrief["needs_outfit_update"] as? Bool, false)
        let finalConstraints = try XCTUnwrap(finalBrief["constraints"] as? [String: Any])
        let finalLocks = (finalConstraints["locked_item_ids"] as? [String] ?? []).map { $0.lowercased() }
        XCTAssertTrue(finalLocks.contains(itemID.lowercased()))
        XCTAssertTrue(app.staticTexts.matching(identifier: firstQuestionRow.identifier).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label == %@", secondQuestion
        )).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label == %@", thirdQuestion
        )).firstMatch.exists)
        try shot("N03-designer-session-final-continuity")
    }

    /// Opt-in acceptance against the isolated provider-enabled stack. Fixtures
    /// are synthetic garments created via the real public import API.
    func testHDurableLiveGarmentFocusAndReceipt() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AIDROBE_DURABLE_FOCUS_UI"] == "1")
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let appearance = env["AIDROBE_DURABLE_FOCUS_APPEARANCE"] == "dark" ? "dark" : "light"
        let multi = env["AIDROBE_DURABLE_FOCUS_MULTI"] == "1"
        app.launchArguments = ["-aidrobe.display.appearance", appearance]
        app.launch()
        let runner = Bundle.main.bundleURL
        let apps = runner.deletingLastPathComponent().deletingLastPathComponent()
        let installed = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil).lazy.compactMap {
            NSDictionary(contentsOf: $0.appending(path: "Aidrobe.app/Info.plist")) as? [String: Any]
        }.first { $0["CFBundleIdentifier"] as? String == "app.aidrobe.ios" })
        guard installed["AIDROBE_APP_ENV"] as? String == "development",
              installed["AIDROBE_API_BASE_URL"] as? String == "http://127.0.0.1:18081",
              (installed["AIDROBE_DEV_USER_ID"] as? String)?.lowercased() == "d3a7b8c1-4e92-4f6b-8d31-7a2c9e5f1048"
        else { return XCTFail("Refusing to run outside the isolated disposable account") }

        let entry = app.buttons["开发版本：以测试账号进入"]
        if entry.waitForExistence(timeout: 3) {
            entry.tap()
            for title in ["跳过", "跳过", "直接进入"] {
                let next = app.buttons[title]
                if next.waitForExistence(timeout: 8) { next.tap() }
            }
        }
        tab("衣橱")
        let title = "聚焦验收白色圆领T恤"
        let wardrobeItem = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(wardrobeItem.waitForExistence(timeout: 15), "Imported wardrobe item is missing")
        try shot("H01-wardrobe-item")
        startConversation()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(app.staticTexts.matching(identifier: "ask.answer").firstMatch.exists, "Expected a fresh conversation")

        let expectedItems = multi ? [
            "d716fa99-a04a-4b2a-9da2-a7e572d2c07e": title,
            "91f99fb7-f03d-4976-a86a-c0544527d63e": "多卡复验藏青条纹衫",
            "03cc4314-a47a-4107-adb7-1af87c0cddd0": "多卡复验浅蓝衬衫",
            "14dd85ca-3304-4b61-b111-de83b1ad95df": "多卡复验黑色长袖衫"
        ] : ["d716fa99-a04a-4b2a-9da2-a7e572d2c07e": title]
        let prefix = "ask.durable.garment."
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        let highlighted = cards.matching(NSPredicate(format: "value == %@", "已聚焦")).firstMatch
        let expectedIDs = Set(expectedItems.keys.map { prefix + $0 })
        let focusedItemID = multi
            ? "14dd85ca-3304-4b61-b111-de83b1ad95df"
            : "d716fa99-a04a-4b2a-9da2-a7e572d2c07e"
        func assertUniqueCards() {
            XCTAssertEqual(cards.count, expectedItems.count, "The current answer must own a single card per verified garment")
            XCTAssertEqual(Set(cards.allElementsBoundByIndex.map(\.identifier)), expectedIDs)
            for name in expectedItems.values {
                XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", name)).count, 1)
            }
        }
        let marker = "简洁助手复验 \(multi ? "multi" : "single") \(appearance) \(UUID().uuidString.prefix(6))"
        let question = multi
            ? "比较我的衣橱中现有的四件上装，简短说明各自的用途，引用全部四件已有上装。最后请把黑色长袖衫聚焦展示；只比较单品，不需要整套搭配或天气。（\(marker)）"
            : "请从我的衣橱中找出聚焦验收白色圆领T恤，展示并介绍这件已有衣物，只推荐这一件，不需要搭配其他单品。（\(marker)）"
        ask(question)
        XCTAssertTrue(app.staticTexts[question].waitForExistence(timeout: 5), "Submitted question should immediately be visible")
        XCTAssertFalse(app.staticTexts["处理进度"].exists)
        XCTAssertFalse(app.staticTexts["处理完成"].exists)
        try shot("H01b-question-submitted")

        let deadline = Date().addingTimeInterval(75)
        var sawTile = false
        var sawFocus = false
        while Date() < deadline {
            sawTile = sawTile || cards.count > 0
            if highlighted.exists {
                sawFocus = true
                assertUniqueCards()
                XCTAssertTrue(highlighted.isHittable, "Focus must reveal the real native card")
                XCTAssertTrue(expectedIDs.contains(highlighted.identifier))
                XCTAssertEqual(highlighted.identifier, prefix + focusedItemID, "The requested garment must be focused")
                let top = app.buttons["ask.history"].firstMatch.frame.maxY
                XCTAssertGreaterThanOrEqual(highlighted.frame.minY, top - 2, "Focused card must not sit behind pinned conversation controls")
                XCTAssertLessThanOrEqual(highlighted.frame.maxY, input.frame.minY + 2, "Focused card must be above the composer")
                try shot("H02-focused")
                break
            }
            if app.descendants(matching: .any)["ask.durable.domainCommit.failed"].firstMatch.exists { break }
            if app.staticTexts["已保存"].exists && app.staticTexts.matching(identifier: "ask.answer").firstMatch.exists {
                // A provider fallback is not a successful multi-garment answer.
                // Still allow the brief canonical hydration/focus transition.
                if !sawTile {
                    Thread.sleep(forTimeInterval: 2)
                    if cards.count == 0 {
                        try shot("H02-provider-no-garments")
                        XCTFail("Saved provider answer contained no verified garment references")
                        return
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertTrue(sawTile, "The verified garment projection must render the existing native garment tile")
        XCTAssertTrue(sawFocus, "The native tile must enter its transient focus state")
        XCTAssertTrue(app.descendants(matching: .any)["ask.durable.domainCommit.confirmed"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(identifier: "ask.answer").firstMatch.waitForExistence(timeout: 15))
        assertUniqueCards()
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", question)).count, 1)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "已保存")).count, 1)
        XCTAssertFalse(app.staticTexts["处理进度"].exists)
        XCTAssertFalse(app.staticTexts["处理完成"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "任务步骤")).firstMatch.exists)
        try shot("H03-answer-and-garment")
        let idle = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: highlighted)
        XCTAssertEqual(XCTWaiter.wait(for: [idle], timeout: 10), .completed, "Highlight should clear")
        try shot("H04-focus-cleared")
        if multi {
            let spatialOrder = cards.allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
            let first = try XCTUnwrap(spatialOrder.first)
            let last = try XCTUnwrap(spatialOrder.last)
            let focusedCard = cards.matching(NSPredicate(format: "identifier == %@", prefix + focusedItemID)).firstMatch
            XCTAssertTrue(focusedCard.isHittable, "Tool focus should reveal the requested garment regardless of model ordering")
            XCTAssertEqual(highlighted.identifier, prefix + focusedItemID)
            XCTAssertGreaterThan(last.frame.maxX, app.frame.maxX + 2, "The native row should expose horizontal overflow for four cards")
            let y = first.frame.midY / app.frame.height
            let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: y))
            let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: y))

            // Swipe toward the final spatial card, then return to the first.
            // Never infer visual order from a dictionary or server item order.
            right.press(forDuration: 0.05, thenDragTo: left)
            let lastDeadline = Date().addingTimeInterval(5)
            while Date() < lastDeadline && (!last.isHittable || last.frame.maxX > app.frame.maxX + 2) {
                Thread.sleep(forTimeInterval: 0.2)
            }
            XCTAssertTrue(last.isHittable && last.frame.maxX <= app.frame.maxX + 2, "Rightmost garment must scroll fully into reach")
            assertUniqueCards()
            try shot("H04b-last-garment-visible")

            left.press(forDuration: 0.05, thenDragTo: right)
            let firstDeadline = Date().addingTimeInterval(5)
            while Date() < firstDeadline && (!first.isHittable || first.frame.minX < app.frame.minX - 2) {
                Thread.sleep(forTimeInterval: 0.2)
            }
            XCTAssertTrue(first.isHittable && first.frame.minX >= app.frame.minX - 2, "Leftmost garment must scroll back into reach")
            assertUniqueCards()
            try shot("H04c-first-garment-visible")
        }
        // Background/foreground is also checked against the authoritative receipt
        // and request logs outside this test: no repeated execution or submission.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
        app.activate()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(highlighted.exists, "A handled focus must not execute again on reconnect")
        assertUniqueCards()
        try shot("H05-reconnected")

        let canonical = app.staticTexts.matching(identifier: "ask.answer").firstMatch.label
        app.buttons["新对话"].firstMatch.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        app.buttons["ask.history"].tap()
        XCTAssertTrue(app.navigationBars["之前问过"].waitForExistence(timeout: 10))
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", question)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 10))
        assertUniqueCards()
        XCTAssertEqual(app.staticTexts.matching(identifier: "ask.answer").firstMatch.label, canonical)
        XCTAssertFalse(highlighted.exists, "History reopen must not replay completed native tool effects")
        try shot("H06-history-reopened")
    }
}
