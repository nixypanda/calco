import XCTest

/// The iOS half of `just screenshots`, which starts the server and passes the demo ids.
@MainActor
final class CalCoReadmeUITests: XCTestCase {
    private var app: XCUIApplication!

    func testReadmeTour() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard let baseURL = environment["CALCO_README_BASE_URL"] else {
            throw XCTSkip("Runs only through `just screenshots`.")
        }
        let session = try XCTUnwrap(environment["CALCO_README_SESSION"])
        let foodID = try XCTUnwrap(environment["CALCO_README_FOOD_ID"])
        let mealID = try XCTUnwrap(environment["CALCO_README_MEAL_ID"])
        let customFoodID = try XCTUnwrap(environment["CALCO_README_CUSTOM_FOOD_ID"])
        let prompt = try XCTUnwrap(environment["CALCO_README_CHAT_PROMPT"])

        app = XCUIApplication(bundleIdentifier: "dev.calco.CalCo.Test")
        app.launchEnvironment["CALCO_API_BASE_URL"] = baseURL
        app.launchEnvironment["CALCO_E2E_SESSION_COOKIE"] = session
        app.launch()

        XCTAssertTrue(CalCoE2E.waitForLoadedDiary(in: app, timeout: 40))
        snap("ios-diary")

        try tap("diary.addFood.lunch")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        search.tap()
        search.typeText("chicken\n")
        XCTAssertTrue(element("search.result.\(foodID)").waitForExistence(timeout: 20))
        snap("ios-food-search")
        try tap("search.result.\(foodID)")
        XCTAssertTrue(element("foodDetail.amount.field").waitForExistence(timeout: 20))
        let hideKeyboard = app.buttons["logForm.keyboard.done"].firstMatch
        XCTAssertTrue(hideKeyboard.waitForExistence(timeout: 20))
        hideKeyboard.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 20))
        snap("ios-food-nutrition")

        relaunch()
        app.tabBars.buttons["Library"].firstMatch.tap()
        try tap("library.row.\(customFoodID)")
        try tap("library.detail.edit")
        XCTAssertTrue(element("library.editor.name").waitForExistence(timeout: 20))
        snap("ios-custom-food")

        relaunch()
        app.tabBars.buttons["Library"].firstMatch.tap()
        let meals = app.segmentedControls["library.segment"].buttons["Meals"]
        XCTAssertTrue(meals.waitForExistence(timeout: 20))
        meals.tap()
        try tap("meals.list.row.\(mealID)")
        try tap("meals.detail.edit")
        XCTAssertTrue(element("meals.editor.name").waitForExistence(timeout: 20))
        snap("ios-meal-builder")

        relaunch()
        app.tabBars.buttons["AI"].firstMatch.tap()
        let composer = element("chat.composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 20))
        composer.tap()
        composer.typeText(prompt)
        try tap("chat.send")
        XCTAssertTrue(app.buttons["chat.card.save"].waitForExistence(timeout: 120))
        snap("ios-ai-chat")
    }

    private func relaunch() {
        app.terminate()
        app.launch()
        XCTAssertTrue(CalCoE2E.waitForLoadedDiary(in: app, timeout: 40))
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// Scrolls while it looks: lists build rows only as they come near the screen.
    private func tap(_ id: String) throws {
        let matches = app.descendants(matching: .any).matching(identifier: id)
        for attempt in 0 ..< 8 {
            if CalCoE2E.waitUntil(timeout: attempt == 0 ? 10 : 1, condition: {
                matches.allElementsBoundByIndex.contains(where: self.isClear)
            }), let target = matches.allElementsBoundByIndex.first(where: isClear) {
                target.tap()
                return
            }
            app.swipeUp(velocity: .slow)
        }
        XCTFail("Not hittable: \(id)")
    }

    /// Hittable, and not under the floating tab bar.
    private func isClear(_ element: XCUIElement) -> Bool {
        guard element.exists, element.isHittable else { return false }
        let bar = app.tabBars.firstMatch
        return !bar.exists || element.frame.midY < bar.frame.minY
    }

    /// Waits for a still screen: launches, pushes and pictures take longer on a busy Mac.
    private func snap(_ name: String) {
        Thread.sleep(forTimeInterval: 2)
        var screenshot = XCUIScreen.main.screenshot()
        for _ in 0 ..< 10 {
            Thread.sleep(forTimeInterval: 1)
            let next = XCUIScreen.main.screenshot()
            let isStill = pixels(next) == pixels(screenshot)
            screenshot = next
            if isStill {
                break
            }
        }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pixels(_ screenshot: XCUIScreenshot) -> Data? {
        screenshot.image.cgImage?.dataProvider?.data as Data?
    }
}
