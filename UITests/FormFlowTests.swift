import XCTest

// Drives the real forms with taps and typing, against UITests/fake_server.py (made-up
// people, in memory), to catch entries being lost on the way or not saving.
//   python3 UITests/fake_server.py &
//   xcodebuild test -project JusticeLeague.xcodeproj -scheme FormUITests -destination ...
@MainActor
final class FormFlowTests: XCTestCase {
    private var app: XCUIApplication!
    private let port = ProcessInfo.processInfo.environment["FAKE_SERVER_PORT"] ?? "54999"
    private let event = "11111111-2222-4333-8444-555555555555"

    override func setUp() async throws {
        continueAfterFailure = false
        _ = try await server("_reset")
        // APP_BUNDLE runs the same tests on an already installed Justice League debug build.
        app = ProcessInfo.processInfo.environment["APP_BUNDLE"].map { XCUIApplication(bundleIdentifier: $0) } ?? XCUIApplication()
        app.launchEnvironment = ["FAKE_SERVER_PORT": port, "AUTOLOGIN_PHONE": "5555551234",
                                 "NO_PUSH_PROMPT": "1", "START_TAB": "5"]
    }

    // MARK: helpers

    @discardableResult
    private func server(_ path: String) async throws -> [String: Any] {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/\(path)")!)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private func rows(_ table: String) async throws -> [[String: Any]] {
        (try await server("_dump")["db"] as? [String: Any])?[table] as? [[String: Any]] ?? []
    }

    private func field(_ placeholder: String) -> XCUIElement {
        app.textFields.matching(NSPredicate(format: "placeholderValue == %@", placeholder)).firstMatch
    }

    private func tapButton(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let b = app.buttons.matching(NSPredicate(format: "label ==[c] %@ OR label BEGINSWITH[c] %@", label, label + ",")).firstMatch
        XCTAssertTrue(b.waitForExistence(timeout: 10), "no \(label) button", file: file, line: line)
        b.tap()
    }

    private func check(_ expected: [String: String], _ when: String, file: StaticString = #filePath, line: UInt = #line) {
        for (p, v) in expected {
            XCTAssertEqual(field(p).value as? String, v, "\(p) \(when)", file: file, line: line)
        }
    }

    private func addFlightByTyping() {
        tapButton("Add Plans")
        tapButton("Flight")
        XCTAssertTrue(field("Southwest 1234").waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("Delta 88\n")
        check(["Southwest 1234": "Delta 88"], "after Next")
        app.typeText("OKC\n")
        check(["Southwest 1234": "Delta 88", "DFW": "OKC"], "after From")
        app.typeText("ATL\n")
        check(["Southwest 1234": "Delta 88", "DFW": "OKC", "LAS": "ATL"], "after To")
        app.typeText("QX7Z2P")
        sleep(2)
        check(["Southwest 1234": "Delta 88", "DFW": "OKC", "LAS": "ATL", "ABC123": "QX7Z2P"], "at the end")
    }

    // Closing the keyboard, opening pickers and leaving the app must never lose an entry.
    private func disturb(_ dateButton: String?, _ expected: [String: String]) {
        if app.buttons["Done"].firstMatch.exists { app.buttons["Done"].firstMatch.tap(); sleep(1) }
        check(expected, "after closing the keyboard")
        if let dateButton {
            app.buttons[dateButton].firstMatch.tap(); sleep(1)
            check(expected, "after opening \(dateButton)")
            app.buttons[dateButton].firstMatch.tap(); sleep(1)
        }
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(2)
        check(expected, "after switching apps")
    }

    private func typeNotes(_ text: String) {
        app.textViews.firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText(text)
        app.buttons["Done"].firstMatch.tap(); sleep(1)
        XCTAssertEqual(app.textViews.firstMatch.value as? String, text, "notes")
    }

    private func fill(_ placeholder: String, _ text: String) {
        field(placeholder).tap()
        app.typeText(text)
    }

    private func waitForRow(_ table: String, _ matches: ([String: Any]) -> Bool = { _ in true },
                            file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
        for _ in 0..<20 {
            if let r = try await rows(table).first(where: matches) { return r }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTFail("nothing saved in \(table)", file: file, line: line); return [:]
    }

    private func expect(_ row: [String: Any], _ want: [String: String], file: StaticString = #filePath, line: UInt = #line) {
        for (k, v) in want { XCTAssertEqual(row[k] as? String, v, "saved \(k)", file: file, line: line) }
    }

    private func openEvent() {
        app.launchEnvironment["OPEN_EVENT"] = event
        app.launch()
    }

    // MARK: tests

    func testFlightSavesAndEdits() async throws {
        openEvent()
        addFlightByTyping()
        let typed = ["Southwest 1234": "Delta 88", "DFW": "OKC", "LAS": "ATL", "ABC123": "QX7Z2P"]
        disturb("Departs date", typed)
        app.buttons["Departs time"].firstMatch.tap()
        let wheel = app.pickerWheels.firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 3)); wheel.adjust(toPickerWheelValue: "6")
        app.buttons["Departs time"].firstMatch.tap(); sleep(1)
        typeNotes("Gate B4, Tara drives")
        fill("0.00", "240")
        app.buttons["Done"].firstMatch.tap(); sleep(1)
        app.buttons["Everyone"].firstMatch.tap()
        check(typed, "before saving")
        tapButton("Add Plan")

        let row = try await waitForRow("event_trip_items")
        expect(row, ["title": "Delta 88", "from_place": "OKC", "to_place": "ATL", "confirmation": "QX7Z2P",
                     "notes": "Gate B4, Tara drives", "kind": "flight"])
        XCTAssertTrue((row["starts_local"] as? String ?? "").contains("T06:00"), "saved time \(row["starts_local"] ?? "none")")
        let cost = try await waitForRow("event_trip_expenses")
        XCTAssertEqual(cost["amount_cents"] as? Int, 24000)
        let going = try await rows("event_trip_travelers"), items = try await rows("event_trip_items")
        XCTAssertEqual(going.count, 3); XCTAssertEqual(items.count, 1)

        // Reopen it to edit: everything is still there, and one change saves without losing the rest.
        let options = app.buttons["Options for Delta 88"].firstMatch
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Delta 88'")).firstMatch.waitForExistence(timeout: 5))
        sleep(1)
        if !options.exists {   // an itinerary row: open it first
            app.buttons.matching(NSPredicate(format: "label CONTAINS 'Delta 88'")).firstMatch.tap()
            XCTAssertTrue(options.waitForExistence(timeout: 5)); sleep(1)
        }
        options.tap(); tapButton("Edit")
        XCTAssertTrue(field("ABC123").waitForExistence(timeout: 5)); sleep(1)
        check(typed, "when reopened")
        fill("ABC123", "9"); disturb("Arrives date", ["Southwest 1234": "Delta 88", "DFW": "OKC", "LAS": "ATL"])
        tapButton("Save Changes")
        let edited = try await waitForRow("event_trip_items") { ($0["confirmation"] as? String ?? "").contains("9") }
        expect(edited, ["title": "Delta 88", "from_place": "OKC", "to_place": "ATL", "notes": "Gate B4, Tara drives",
                        "starts_local": row["starts_local"] as? String ?? ""])
    }

    func testLodgingSaves() async throws {
        openEvent()
        tapButton("Add Plans"); tapButton("Lodging")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("Lake house\n"); app.typeText("12 Shoreline Dr\n"); app.typeText("5125550188")
        let typed = ["Lake house on Airbnb": "Lake house", "Street, city": "12 Shoreline Dr", "Host or front desk": "5125550188"]
        disturb("Check in date", typed)
        fill("ABC123", "HM42\n"); app.typeText("airbnb.com/rooms/1")
        app.buttons["Done"].firstMatch.tap(); sleep(1)
        typeNotes("Door code 4410")
        check(typed, "before saving")
        tapButton("Add Plan")
        expect(try await waitForRow("event_trip_items"),
               ["title": "Lake house", "address": "12 Shoreline Dr", "phone": "5125550188", "confirmation": "HM42",
                "link": "airbnb.com/rooms/1", "notes": "Door code 4410", "kind": "lodging"])
    }

    func testReservationSaves() async throws {
        openEvent()
        tapButton("Add Plans"); tapButton("Reservation")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("Uchi\n"); app.typeText("801 S Lamar")
        disturb("Starts time", ["Perry's Steakhouse": "Uchi", "Street, city": "801 S Lamar"])
        tapButton("Add Plan")
        expect(try await waitForRow("event_trip_items"), ["title": "Uchi", "address": "801 S Lamar", "kind": "reservation"])
    }

    func testSharedCostSaves() async throws {
        openEvent()
        tapButton("Add Plans"); tapButton("Cost to Split")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("Groceries\n"); app.typeText("45.01")
        disturb(nil, ["Vrbo, groceries, gas": "Groceries", "0.00": "45.01"])
        tapButton("Add Cost")
        let row = try await waitForRow("event_trip_expenses")
        expect(row, ["description": "Groceries"]); XCTAssertEqual(row["amount_cents"] as? Int, 4501)
    }

    func testSignupFromEventSaves() async throws {
        openEvent()
        tapButton("Add a Sign-Up")
        let item = field("Desserts, set-up crew, paper plates")
        XCTAssertTrue(item.waitForExistence(timeout: 8)); sleep(1)
        if app.buttons["Done"].firstMatch.exists { app.buttons["Done"].firstMatch.tap(); sleep(1) }
        fill("Desserts, set-up crew, paper plates", "Snacks")
        disturb(nil, ["Desserts, set-up crew, paper plates": "Snacks"])
        tapButton("Post Sign-Up")
        let row = try await waitForRow("_signups")
        XCTAssertEqual(row["p_event_id"] as? String, event)
        XCTAssertTrue("\(row["p_slots"] ?? "")".contains("Snacks"), "saved slots")
    }

    func testNewEventSavesWithNotes() async throws {
        app.launchEnvironment["NEW_EVENT"] = "1"
        app.launch()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 15))
        app.typeText("Birthday Dinner\n"); app.typeText("Uchi, Austin")
        app.buttons["Done"].firstMatch.tap(); sleep(1)
        app.buttons["Starts date"].firstMatch.tap(); sleep(1); app.buttons["Starts date"].firstMatch.tap(); sleep(1)
        typeNotes("Bring a card")
        XCTAssertEqual(app.textFields.element(boundBy: 0).value as? String, "Birthday Dinner")
        XCTAssertEqual(app.textFields.element(boundBy: 1).value as? String, "Uchi, Austin")
        tapButton("Create Event")
        let row = try await waitForRow("events") { $0["title"] as? String == "Birthday Dinner" }
        expect(row, ["location": "Uchi, Austin", "description": "Bring a card"])
        let rsvp = try await waitForRow("event_rsvps"); expect(rsvp, ["status": "yes"])
    }

    func testEditProfileKeepsEntries() async throws {
        app.launchEnvironment["OPEN_PROFILE"] = "1"; app.launchEnvironment["EDIT_PROFILE"] = "1"
        app.launch()
        let name = app.textFields.element(boundBy: 0), venmo = app.textFields.element(boundBy: 2)
        XCTAssertTrue(venmo.waitForExistence(timeout: 15)); sleep(1)
        venmo.tap(); app.typeText("Lauren-Price")
        app.buttons["Done"].firstMatch.tap(); sleep(1)
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(2)
        XCTAssertEqual(venmo.value as? String, "Lauren-Price"); XCTAssertEqual(name.value as? String, "Lauren Price")
    }

    // MARK: photos and attachments

    private func keepShot() {
        let a = XCTAttachment(screenshot: app.screenshot()); a.lifetime = .keepAlways; add(a)
    }

    // Taps the newest thing in the system photo library that matches (Photo or Video).
    private func pickFromLibrary(_ kind: String = "Photo", confirm: Bool = false) {
        let p = app.images.matching(NSPredicate(format: "label BEGINSWITH %@", kind)).firstMatch
        XCTAssertTrue(p.waitForExistence(timeout: 15), "no \(kind) in the library")
        sleep(1); p.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        if confirm {
            // The picker's own check mark, at the top right.
            sleep(2); app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.frame.width - 36, dy: 149)).tap()
        }
    }

    private func photoSaved() async throws {
        _ = try await waitForRow("members") { ($0["avatar"] as? String ?? "").hasPrefix("photo:") }
    }

    private func openProfile() {
        app.launch()
        let me = app.buttons["Your profile"].firstMatch
        XCTAssertTrue(me.waitForExistence(timeout: 15)); sleep(1); me.tap()
    }

    func testAddPhotoByTappingPictureOnProfile() async throws {
        openProfile()
        tapButton("Add a Photo"); pickFromLibrary()
        try await photoSaved()
        XCTAssertTrue(app.buttons["Change Photo"].firstMatch.waitForExistence(timeout: 5))
        keepShot()
    }

    func testAddPhotoInEditProfileAfterTyping() async throws {
        openProfile(); tapButton("Edit profile"); sleep(1)
        app.textFields.element(boundBy: 2).tap(); app.typeText("Lauren-Price")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Choose a photo'")).firstMatch
        row.tap(); pickFromLibrary()
        try await photoSaved()
        XCTAssertEqual(app.textFields.element(boundBy: 2).value as? String, "Lauren-Price")
        tapButton("Save"); sleep(2)
        let log = "\(try await server("_dump")["log"] ?? "")"
        XCTAssertTrue(log.contains("set_my_venmo") && log.contains("Lauren-Price"), "Venmo saved")
    }

    func testPhotoPromptAddsPhotoAndGoesAway() async throws {
        app.launch()
        let prompt = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Add your photo'")).firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 15)); sleep(1)
        keepShot()
        prompt.tap(); pickFromLibrary()
        try await photoSaved(); sleep(1)
        XCTAssertFalse(prompt.exists)
    }

    func testPhotoPromptStaysClosed() async throws {
        app.launch()
        let close = app.buttons["Close photo reminder"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 15)); sleep(1); close.tap(); sleep(1)
        XCTAssertFalse(close.exists)
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["Your profile"].firstMatch.waitForExistence(timeout: 15)); sleep(3)
        XCTAssertFalse(close.exists, "came back after being closed")
    }

    func testPlanAttachmentThenEditFromItinerary() async throws {
        openEvent()
        for (n, name) in ["Uchi", "Franklin BBQ"].enumerated() {
            tapButton(n == 0 ? "Add Plans" : "Add"); tapButton("Reservation")
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
            app.typeText(name)
            app.buttons["Done"].firstMatch.tap(); sleep(1)
            if n == 0 {
                app.buttons["Photo"].firstMatch.tap(); pickFromLibrary(confirm: true)
                XCTAssertTrue(app.staticTexts["Photo 1.jpg"].waitForExistence(timeout: 8), "attachment listed")
                check(["Perry's Steakhouse": name], "after attaching")
            }
            tapButton("Add Plan")
            _ = try await waitForRow("event_trip_items") { $0["title"] as? String == name }
            sleep(2)
        }
        let files = try await rows("event_trip_files"); XCTAssertEqual(files.count, 1)
        // Two plans show as itinerary rows; open one and edit it.
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Franklin BBQ'")).firstMatch.tap()
        let options = app.buttons["Options for Franklin BBQ"].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5)); sleep(1); options.tap(); tapButton("Edit")
        XCTAssertTrue(field("ABC123").waitForExistence(timeout: 5)); sleep(1)
        check(["Perry's Steakhouse": "Franklin BBQ"], "when reopened")
        fill("ABC123", "T8"); disturb(nil, ["Perry's Steakhouse": "Franklin BBQ", "ABC123": "T8"])
        tapButton("Save Changes")
        _ = try await waitForRow("event_trip_items") { $0["confirmation"] as? String == "T8" && $0["title"] as? String == "Franklin BBQ" }
    }

    func testEditEventNotes() async throws {
        openEvent()
        tapButton("Add Notes")
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8)); sleep(1)
        typeNotes("Meet at noon")
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(2)
        XCTAssertEqual(app.textViews.firstMatch.value as? String, "Meet at noon")
        tapButton("Save Changes")
        let e = try await waitForRow("events") { $0["description"] as? String == "Meet at noon" }
        expect(e, ["title": "Form Test Trip", "location": "Austin, TX"])
        sleep(3)   // Saved notes come back when the event is edited again.
        app.staticTexts["Form Test Trip"].firstMatch.tap(); tapButton("Edit Notes")
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8), "no notes box"); sleep(1)
        XCTAssertEqual(app.textViews.firstMatch.value as? String, "Meet at noon")
    }

    func testAddMemberOffersInvite() async throws {
        openProfile()
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'The Circle' OR label CONTAINS 'Special Forces'")).firstMatch.tap(); sleep(2)
        let add = app.navigationBars.buttons.allElementsBoundByIndex.last { $0.isHittable }
        try XCTUnwrap(add).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        app.typeText("Dana Reed\n")
        for digit in "4055550147" { app.typeText(String(digit)) }   // key by key, as a person would
        app.buttons["Done"].firstMatch.tap(); sleep(1)
        tapButton("Add to Roster")
        let m = try await waitForRow("members") { $0["display_name"] as? String == "Dana Reed" }
        expect(m, ["phone": "+14055550147"])
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ==[c] 'Text the Invite'")).firstMatch.waitForExistence(timeout: 5))
    }

    func testChatVideoIsShrunkAndSent() async throws {
        app.launchEnvironment["START_TAB"] = "4"; app.launch()
        XCTAssertTrue(app.buttons["Your profile"].firstMatch.waitForExistence(timeout: 15)); sleep(2)
        app.buttons.matching(NSPredicate(format: "label IN {'Add', 'plus.circle.fill'}")).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Photo'")).firstMatch.tap()
        pickFromLibrary("Video", confirm: true)
        let msg = try await waitForRow("messages") { $0["attachment_kind"] as? String == "video" }
        XCTAssertEqual(msg["attachment_mime"] as? String, "video/mp4")
        XCTAssertTrue((msg["attachment_path"] as? String ?? "").hasSuffix(".mp4"))
    }

    // The room left for the tab bar must go away while the keyboard is up, and come back.
    func testChatBoxSitsOnKeyboardAndAboveTabBar() async throws {
        app.launchEnvironment["START_TAB"] = "4"; app.launch()
        let tab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Calendar' OR label BEGINSWITH 'Ops'")).firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15)); sleep(2)
        let texts = app.textViews.allElementsBoundByIndex + app.textFields.allElementsBoundByIndex
        let box = try XCTUnwrap(texts.last { $0.isHittable }, "no chat box")
        let tabTop = tab.frame.minY, before = box.frame.maxY
        XCTAssertLessThanOrEqual(before, tabTop, "box is above the tab bar")
        keepShot()
        box.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5)); sleep(2)
        // A simulator using the Mac's keyboard keeps the on-screen one hidden below the edge.
        try XCTSkipIf(app.keyboards.firstMatch.frame.minY >= app.frame.maxY - 100, "software keyboard not shown")
        let gap = app.keyboards.firstMatch.frame.minY - box.frame.maxY
        keepShot()
        XCTAssertTrue((0...60).contains(gap), "gap above keyboard is \(gap)")
    }

    // A long message wraps inside the box: the page must never get wider than the screen.
    private func chatWraps(_ long: String) async throws {
        app.launchEnvironment["START_TAB"] = "4"; app.launch()
        XCTAssertTrue(app.buttons["Your profile"].firstMatch.waitForExistence(timeout: 15)); sleep(2)
        let box = try XCTUnwrap(app.textViews.allElementsBoundByIndex.last { $0.isHittable }, "no chat box")
        let empty = box.frame, screen = app.frame
        box.tap(); app.typeText("Hi"); sleep(1)
        let short = box.frame
        app.typeText(long); sleep(1); keepShot()
        let full = box.frame
        XCTAssertEqual(full.minX, empty.minX, accuracy: 1, "box moved sideways")
        XCTAssertEqual(full.width, short.width, accuracy: 1, "box got wider")
        XCTAssertLessThan(full.maxX, screen.maxX - 30, "no room left for the send button")
        XCTAssertGreaterThan(full.height, short.height + 15, "box did not grow to a second line")
        XCTAssertLessThan(full.height, 150, "box stops growing at five lines")
        let send = app.buttons.matching(NSPredicate(format: "label IN {'Arrow Up Circle', 'arrow.up.circle.fill', 'Send'}")).firstMatch
        XCTAssertTrue(send.exists && send.isHittable, "send button reachable"); send.tap()
        let msg = try await waitForRow("messages") { ($0["body"] as? String ?? "").hasPrefix("Hi") }
        XCTAssertEqual(msg["body"] as? String, "Hi" + long)
        sleep(2); keepShot()
        XCTAssertEqual(box.frame.width, empty.width, accuracy: 1); XCTAssertEqual(box.frame.height, empty.height, accuracy: 1)
    }

    func testChatLongMessageWraps() async throws {
        try await chatWraps(" everyone, just checking who can make it on Saturday morning, and whether anybody has a truck we could borrow to move the tables over. We also need two more people to help set up early and one to bring coffee for the whole group.")
    }

    func testChatLongLinkWraps() async throws {
        try await chatWraps(" https://example.com/" + String(repeating: "averylongpathwithnospaces", count: 4))
    }

    // Justice League only: run with APP_BUNDLE=com.justiceleagueok.app.
    private func needsJusticeLeague() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APP_BUNDLE"] == "com.justiceleagueok.app")
    }

    func testPickemFormSaves() async throws {
        try needsJusticeLeague()
        app.launchEnvironment["START_TAB"] = "6"; app.launch()
        tapButton("New Pick 'Em")
        let away = app.textFields.element(boundBy: 0), home = app.textFields.element(boundBy: 1)
        XCTAssertTrue(home.waitForExistence(timeout: 8)); sleep(1)
        away.tap(); app.typeText("Texas"); home.tap(); app.typeText("Oklahoma")
        app.buttons["Done"].firstMatch.tap(); sleep(1)
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(2)
        XCTAssertEqual(away.value as? String, "Texas"); XCTAssertEqual(home.value as? String, "Oklahoma")
        let points = app.textFields.element(boundBy: 2)
        if points.exists { points.tap(); app.typeText("3.5"); app.buttons["Done"].firstMatch.tap(); sleep(1) }
        tapButton("Post Pick 'Em")
        expect(try await waitForRow("pickem_matchups"), ["side_a": "Texas", "side_b": "Oklahoma"])
    }

    func testMemoBeforeTriviaKeepsText() async throws {
        try needsJusticeLeague()
        app.launchEnvironment["START_TAB"] = "0"; app.launch()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 15)); sleep(2)
        app.textViews.firstMatch.tap(); app.typeText("Who wrote Romans?")
        app.textFields.firstMatch.tap(); app.typeText("Paul\n"); sleep(1)
        tapButton("Post Question"); sleep(2)
        let memo = app.textViews.allElementsBoundByIndex.last { $0.isHittable }!
        memo.tap(); app.typeText("Working late today")
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(2)
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value == 'Working late today'")).firstMatch.exists, "memo text after switching apps")
    }

    func testFlightOnSlowConnection() async throws {
        try await server("_delay?ms=1200")
        app.launchEnvironment["OPEN_EVENT"] = event
        app.launchEnvironment["TRIP_ADD"] = "flight"   // opens the form while things still load
        app.launch()
        XCTAssertTrue(field("Southwest 1234").waitForExistence(timeout: 20))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        for (text, p) in [("Delta 88\n", "Southwest 1234"), ("OKC\n", "DFW"), ("ATL\n", "LAS")] {
            app.typeText(text)
            check([p: text.trimmingCharacters(in: .newlines)], "after typing it")
        }
        sleep(5)
        check(["Southwest 1234": "Delta 88", "DFW": "OKC", "LAS": "ATL"], "after loading finished")
    }

    func testFlightAfterPickingDates() async throws {
        app.launchEnvironment["OPEN_EVENT"] = event
        app.launch()
        addFlightByTyping()
        for b in ["Departs date", "Departs time", "Arrives date", "Arrives time"] {
            app.buttons[b].firstMatch.tap(); sleep(1)
            check(["Southwest 1234": "Delta 88", "DFW": "OKC", "LAS": "ATL", "ABC123": "QX7Z2P"], "after \(b)")
        }
    }

    func testFlightRightAfterCreatingEvent() async throws {
        app.launchEnvironment["NEW_EVENT"] = "1"
        app.launchEnvironment["NEW_EVENT_SAVE"] = "Girls Trip"
        app.launch()
        addFlightByTyping()
    }
}
