import XCTest

/// Types the simulated typist's taps (UITests/Bench/taps-*.json, made by the
/// scratchpad gen.py) on whatever keyboard is active: Gboard or TsumuKey.
/// Same taps, same phone, so the two keyboards' corrections compare directly.
///
/// Geometry comes from the runner's environment (xcodebuild passes
/// TEST_RUNNER_<NAME> through as <NAME>):
///   BENCH_GEOM  "left,unit,row0Y,rowPitch,spaceX,spaceY" in points
///   BENCH_LEVEL careful | fast       BENCH_LIMIT  sentences to run (default all)
/// Output lines start with "BENCHOUT|" and are read back from the xcodebuild log.
final class TypingBench: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments = ["-autofocus"]
        // BENCH_MODEL gemma|dense|moe picks the correction model; BENCH_LAYOUT the letter layout.
        let env = ProcessInfo.processInfo.environment
        if let m = env["BENCH_MODEL"] { app.launchArguments += ["-model", m] }
        // QWERTY unless told otherwise: the tap files are QWERTY, and a ⚙︎ tap
        // with no other alphabet steps TsumuKey to the next layout (Colemak).
        app.launchArguments += ["-layout", env["BENCH_LAYOUT"] ?? "qwerty"]
        // BENCH_NUMBERROW 1|0 turns the number row on or off (it stays that way).
        if let n = env["BENCH_NUMBERROW"] { app.launchArguments += ["-numberRow", n] }
        // BENCH_LANGUAGES de,es picks the prediction languages (tap files taps-dees-*).
        if let l = env["BENCH_LANGUAGES"] { app.launchArguments += ["-languages", l] }
        // BENCH_ALPHABET korean|japanese|none picks the other alphabet.
        if let a = env["BENCH_ALPHABET"] { app.launchArguments += ["-alphabet", a] }
        // BENCH_JAPANESE kana|romaji picks the Japanese keyboard.
        if let j = env["BENCH_JAPANESE"] { app.launchArguments += ["-japaneseInput", j] }
        // BENCH_MODE letters|romaji|kana|hangul: the keyboard's starting mode
        // (it remembers the last one; BENCH_LANGKEY's ⚙︎ tap only toggles).
        if let m = env["BENCH_MODE"] { app.launchArguments += ["-textMode", m] }
        // BENCH_AUTO 1|0: language detection on or off (it stays that way).
        if let a = env["BENCH_AUTO"] { app.launchArguments += ["-autoLanguages", a] }
        app.launch()
        sleep(2)
    }

    // A multi-line field is a text view on some iOS versions, a text field on others.
    private var field: XCUIElement { app.descendants(matching: .any)["testField"].firstMatch }
    private var text: String {
        let value = (field.value as? String) ?? ""
        return value == field.placeholderValue ? "" : value
    }

    private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
    }

    /// Locks the phone after a bench run (the side button; XCUIDevice has no
    /// public call for it).
    func testLockPhone() {
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
    }

    /// Screenshot of the keyboard for measuring key positions.
    func testCalibrate() {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "keyboard"
        shot.lifetime = .keepAlways
        add(shot)
        print("BENCHINFO|window \(app.windows.firstMatch.frame) keyboards \(app.keyboards.count)")
        for key in app.keyboards.keys.allElementsBoundByIndex.prefix(40) {
            print("BENCHINFO|key \(key.label) \(key.frame)")
        }
    }

    func testType() throws {
        let env = ProcessInfo.processInfo.environment
        let g = (env["BENCH_GEOM"] ?? "").split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
        guard g.count == 6 else { XCTFail("BENCH_GEOM missing"); return }
        let (left, unit, row0Y, pitch, spaceX, spaceY) = (g[0], g[1], g[2], g[3], g[4], g[5])
        let level = env["BENCH_LEVEL"] ?? "careful"
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "taps-\(level)", withExtension: "json"))
        let sentences = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let limit = Int(env["BENCH_LIMIT"] ?? "") ?? sentences.count
        let start = Int(env["BENCH_START"] ?? "") ?? 0
        let gap = Double(env["BENCH_GAP"] ?? "") ?? 0.15
        // BENCH_LANGKEY "x,y": tapped once before typing (⚙︎: to the Hangul
        // keyboard) and once after (back to ABC).
        let langKey = (env["BENCH_LANGKEY"] ?? "").split(separator: ",").compactMap { Double($0) }
        // BENCH_RETURN "x,y": Japanese. After each phrase: space converts it
        // (phrases marked "convert"), then return confirms it.
        let returnKey = (env["BENCH_RETURN"] ?? "").split(separator: ",").compactMap { Double($0) }
        // BENCH_ROWSHIFT "a,b,c": key units added to x on each letter row, for
        // layouts whose rows sit differently (iOS Japanese romaji: a-l start at
        // the left edge, ー at the end, so "0,-0.5,0").
        let rowShift = (env["BENCH_ROWSHIFT"] ?? "0,0,0").split(separator: ",").compactMap { Double($0) }
        var langKeyTapped = false
        defer {
            if langKeyTapped { at(CGFloat(langKey[0]), CGFloat(langKey[1])).tap(); sleep(1) }
        }

        for (i, s) in sentences.enumerated() where i >= start && i < start + limit {
            app.buttons["clearField"].tap()
            field.tap()
            usleep(400_000)
            if langKey.count == 2 && !langKeyTapped {
                at(CGFloat(langKey[0]), CGFloat(langKey[1])).tap()
                langKeyTapped = true
                sleep(2)  // the Korean word list loads
            }
            // One synthesized tap at a time on a fixed beat (BENCH_GAP, default
            // 0.15 s, ~70 wpm). A whole sentence in one event record played
            // back at the wrong pace and lost touches.
            // BENCH_BATCH=1 plays each word as one event record (no round
            // trip per tap); otherwise one tap per call.
            let batch = env["BENCH_BATCH"] == "1"
            var points: [NSValue] = [], times: [NSNumber] = []
            func tap(_ x: CGFloat, _ y: CGFloat) throws {
                if batch {
                    points.append(NSValue(cgPoint: CGPoint(x: x, y: y)))
                    times.append(NSNumber(value: Double(times.count) * gap))
                    return
                }
                let started = Date()
                try FastTaps.tapPoints([NSValue(cgPoint: CGPoint(x: x, y: y))], atTimes: [0], hold: 0.05)
                let rest = gap - Date().timeIntervalSince(started)
                if rest > 0 { usleep(UInt32(rest * 1_000_000)) }
            }
            for w in s["words"] as! [[String: Any]] {
                for t in w["taps"] as! [[Any]] {
                    // Key units -> points: x from the left edge of the key grid,
                    // y from the top of the first letter row. Kept inside the
                    // letter rows: above them Gboard has its search button and
                    // TsumuKey its number row, so a stray tap there isn't a
                    // like-for-like slip.
                    let y = min(max(t[2] as! Double, 0.05), 2.95)
                    let x = (t[1] as! Double) + (rowShift.count == 3 ? rowShift[Int(y)] : 0)
                    try tap(left + CGFloat(x) * unit, row0Y + CGFloat(y) * pitch)
                }
                if returnKey.count == 2 {
                    if batch {
                        try FastTaps.tapPoints(points, atTimes: times, hold: 0.05)
                        points = []; times = []
                    }
                    usleep(400_000)  // candidates arrive
                    // Same coordinates as the letter taps (BENCH_GEOM space).
                    if w["convert"] as? Bool ?? true {
                        try FastTaps.tapPoints([NSValue(cgPoint: CGPoint(x: spaceX, y: spaceY))], atTimes: [0], hold: 0.05)
                        usleep(300_000)
                    }
                    try FastTaps.tapPoints([NSValue(cgPoint: CGPoint(x: returnKey[0], y: returnKey[1]))], atTimes: [0], hold: 0.05)
                    usleep(300_000)
                    continue
                }
                try tap(spaceX, spaceY)
                if batch {
                    try FastTaps.tapPoints(points, atTimes: times, hold: 0.05)
                    points = []; times = []
                }
            }
            usleep(600_000) // corrections land on space, sometimes a beat later
            // BENCH_SHOT=1: a screenshot after each sentence (debugging the run).
            if env["BENCH_SHOT"] == "1" {
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "sentence-\(i)"
                shot.lifetime = .keepAlways
                add(shot)
            }
            print("BENCHOUT|\(i)|\(text)")
        }
    }

    /// Memory profiling: opens the emoji panel from the comma's long-press,
    /// picks one emoji and goes back to ABC, several times.
    /// EMOJI_KEY, EMOJI_PICK and EMOJI_ABC are "x,y" in points (EMOJI_PICK and
    /// EMOJI_ABC may be left out to just look at the panel); EMOJI_TIMES the repeats.
    func testEmojiSession() throws {
        let env = ProcessInfo.processInfo.environment
        func point(_ name: String) -> CGPoint? {
            let v = (env[name] ?? "").split(separator: ",").compactMap { Double($0) }
            return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
        }
        let key = try XCTUnwrap(point("EMOJI_KEY"))
        let times = Int(env["EMOJI_TIMES"] ?? "") ?? 1
        app.buttons["clearField"].tap()
        field.tap()
        usleep(400_000)
        for n in 0..<times {
            at(key.x, key.y).press(forDuration: 0.7)
            sleep(1)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "emoji-\(n)"
            shot.lifetime = .keepAlways
            add(shot)
            if let pick = point("EMOJI_PICK") { at(pick.x, pick.y).tap(); usleep(500_000) }
            if let abc = point("EMOJI_ABC") { at(abc.x, abc.y).tap(); sleep(1) }
        }
        print("BENCHOUT|emoji|\(text)")
    }

    /// Screenshots of the 123 layouts: hold 123 (symbols by default), then
    /// the "#+=" page. SHOT_123 and SHOT_PAGE are "x,y" in points.
    func testSymbolsShots() throws {
        let env = ProcessInfo.processInfo.environment
        func point(_ key: String) -> (CGFloat, CGFloat)? {
            let v = (env[key] ?? "").split(separator: ",").compactMap { Double($0) }
            return v.count == 2 ? (CGFloat(v[0]), CGFloat(v[1])) : nil
        }
        field.tap()
        sleep(1)
        if let (x, y) = point("SHOT_123") { at(x, y).press(forDuration: 0.8) }
        sleep(1)
        shot("symbols")
        if let (x, y) = point("SHOT_PAGE") { at(x, y).tap() }
        sleep(1)
        shot("symbols2")
    }

    /// For each ROMAJI word (comma separated): relaunches the app with the
    /// word pre-filled, opens the keyboard and screenshots the bar. With CHIP
    /// "x,y" it then taps there (the Japanese chip) and prints
    /// "ROMAJIOUT|word|field text".
    func testRomaji() throws {
        let env = ProcessInfo.processInfo.environment
        let chip = (env["CHIP"] ?? "").split(separator: ",").compactMap { Double($0) }
        for word in (env["ROMAJI"] ?? "watashi").split(separator: ",") {
            app.terminate()
            app.launchArguments = ["-autofocus", "-prefill", String(word)]
            app.launch()
            sleep(3)
            shot(String(word))
            if chip.count == 2 {
                at(chip[0], chip[1]).tap()
                sleep(1)
                print("ROMAJIOUT|\(word)|\(text)")
            }
        }
    }

    /// Screenshot of each layout in LAYOUTS (comma separated raw names);
    /// the last one is left active.
    func testLayouts() throws {
        for name in (ProcessInfo.processInfo.environment["LAYOUTS"] ?? "qwerty").split(separator: ",") {
            app.terminate()
            app.launchArguments = ["-autofocus", "-layout", String(name)]
            app.launch()
            sleep(3)
            shot(String(name))
        }
    }

    /// Feature demo for a screen recording (16 Pro Max, QWERTY, number row on):
    /// typing with autocorrect and key popups, punctuation sticking to the word,
    /// the Japanese chip, the 123 key, then the other layouts.
    func testDemo() throws {
        // iPhone 16 Pro Max, QWERTY with the number row (the default). The
        // bar's three slots and the grid's ⌄ can be moved with DEMO_* "x,y".
        let env = ProcessInfo.processInfo.environment
        func point(_ k: String, _ d: (CGFloat, CGFloat)) -> (CGFloat, CGFloat) {
            let v = (env[k] ?? "").split(separator: ",").compactMap { Double($0) }
            return v.count == 2 ? (CGFloat(v[0]), CGFloat(v[1])) : d
        }
        let left = point("DEMO_LEFT", (200, 660)), middle = point("DEMO_MIDDLE", (220, 660))
        let right = point("DEMO_RIGHT", (297, 660)), close = point("DEMO_CLOSE", (369, 660))
        let shots = env["DEMO_SHOTS"] != nil
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        let offset: [CGFloat] = [0, 0.5, 1.5]
        func key(_ c: Character) -> (CGFloat, CGFloat)? {
            if c == " " { return (230, 856) }
            if c == "." { return (343, 856) }
            for (r, row) in rows.enumerated() {
                if let i = row.firstIndex(of: c) {
                    let col = CGFloat(row.distance(from: row.startIndex, to: i))
                    return (3 + (offset[r] + col + 0.5) * 43.4, 706 + CGFloat(r) * 50)
                }
            }
            return nil
        }
        func type(_ s: String, pause: UInt32 = 0) {
            for c in s {
                if let (x, y) = key(c) { at(x, y).tap() }
                if c == " " && pause > 0 { usleep(pause) }
            }
        }
        func step(_ name: String, _ seconds: UInt32) { sleep(seconds); if shots { shot(name) } }
        app.terminate()
        app.launchArguments = ["-autofocus", "-layout", "qwerty", "-prefill", "", "-alphabet", "japanese",
                               "-textMode", "letters", "-languages", "en,it,fr,pt", "-autoLanguages", "1"]
        app.launch()
        sleep(2)
        // A fresh simulator often opens Apple's keyboard even with TsumuKey
        // listed first: its globe switches over, and iOS remembers the choice.
        let globe = app.keyboards.buttons["Next keyboard"]
        if globe.exists { globe.tap(); sleep(1) }
        // 1. Autocorrect, then punctuation that waits for the space.
        type("hello wrold")
        step("1-wrold", 1)
        type(" ")
        step("2-world", 1)
        type(".")
        step("3-dot", 1)
        type(" ")
        step("4-dot-space", 1)
        // 2. Emoji in the bar: "sushi" offers 🍣 in the last slot.
        type("i love sushi")
        step("5-sushi", 1)
        at(right.0, right.1).tap()
        step("6-emoji", 1)
        // 3. Detect Language: Italian words switch the bar to Italian.
        type("domani vado al ", pause: 300_000)
        step("7-italian", 2)
        // 4. Long press a suggestion: the grid of alternatives.
        at(middle.0, middle.1).press(forDuration: 0.8)
        step("8-grid", 2)
        at(close.0, close.1).tap()
        step("9-closed", 1)
        // 5. Japanese from romaji: the chip, first in the bar.
        type("watashihanihongowohanasu")
        step("10-romaji", 1)
        at(left.0, left.1).tap()
        step("11-japanese", 2)
        // 6. Korean (Dubeolsik): the same keys spell 안녕하세요.
        app.terminate()
        app.launchArguments = ["-autofocus", "-layout", "qwerty", "-prefill", "", "-alphabet", "korean",
                               "-textMode", "hangul"]
        app.launch()
        sleep(3)
        type("dkssudgktpdy ")
        step("12-korean", 2)
        // Back to the everyday setup for the phone's owner.
        app.terminate()
        app.launchArguments = ["-alphabet", "japanese", "-textMode", "letters", "-languages", "en,fr", "-autoLanguages", "1"]
        app.launch()
        sleep(1)
        // Xcode only keeps the screen recording of failed tests.
        if env["KEEPVIDEO"] != nil { XCTFail("keep the recording") }
    }

    /// Holds the settings key (menu shows in the screen recording), then for
    /// each LANGCASES entry "langs|text" relaunches with those prediction
    /// languages and that text, and screenshots the bar. Ends on en,fr.
    func testMenuAndLanguages() throws {
        at(79, 856).press(forDuration: 2.5)
        sleep(1)
        // Long-press a left-edge letter and one near the right edge with many options (QWERTY a, o; number row on).
        at(24.7, 756).press(forDuration: 2.0)
        sleep(1)
        at(371.6, 706).press(forDuration: 2.0)   // O: 9 options, opens leftward
        sleep(1)
        shot("longpress")
        let cases = (ProcessInfo.processInfo.environment["LANGCASES"] ?? "").split(separator: ";")
        for (i, c) in cases.enumerated() {
            let parts = c.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            app.terminate()
            app.launchArguments = ["-autofocus", "-languages", parts[0], "-prefill", parts[1]]
            app.launch()
            sleep(4)
            shot("lang\(i)")
        }
        app.terminate()
        app.launchArguments = ["-languages", "en,fr"]
        app.launch()
        sleep(2)
        if ProcessInfo.processInfo.environment["KEEPVIDEO"] != nil { XCTFail("keep the recording") }
    }

    /// README screenshots: the keyboard with and without the number row,
    /// with and without corner symbols. Ends with both on (the defaults).
    func testRowAndHintShots() throws {
        for (row, hints) in [(1, 1), (0, 1), (1, 0), (0, 0)] {
            app.terminate()
            app.launchArguments = ["-autofocus", "-numberRow", "\(row)", "-symbolHints", "\(hints)"]
            app.launch()
            sleep(3)
            shot("row\(row)-hints\(hints)")
        }
        app.terminate()
        app.launchArguments = ["-numberRow", "1", "-symbolHints", "1"]
        app.launch()
        sleep(2)
    }

    /// Store screenshots in the simulator's Messages (iPhone 16 Pro Max, TsumuKey
    /// picked as the keyboard, QWERTY with the number row; contacts Giulia, Yuki
    /// and Minji added with simctl addmedia). Each chat gets a couple of sent
    /// messages for context (typeText, bypassing the keyboard), then the shown
    /// text is typed on TsumuKey.
    func testStoreScenes() throws {
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        let offset: [CGFloat] = [0, 0.5, 1.5]
        let m = XCUIApplication(bundleIdentifier: "com.apple.MobileSMS")
        func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            // SpringBoard's coordinates: the screen, whichever app is in front.
            XCUIApplication(bundleIdentifier: "com.apple.springboard").coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
        }
        func keys(_ text: String) {
            for c in text {
                var p: (CGFloat, CGFloat) = c == "," ? (121, 856) : c == "." ? (343, 856) : (230, 856)
                if let d = "1234567890".firstIndex(of: c) {
                    p = (3 + (CGFloat("1234567890".distance(from: "1234567890".startIndex, to: d)) + 0.5) * 43.4, 655)
                }
                for (i, row) in rows.enumerated() {
                    if let j = row.firstIndex(of: c) {
                        p = (3 + (offset[i] + CGFloat(row.distance(from: row.startIndex, to: j)) + 0.5) * 43.4, 706 + CGFloat(i) * 50)
                    }
                }
                at(p.0, p.1).tap()
                if c == " " { usleep(120_000) }
            }
        }
        func settings(_ args: [String]) {
            app.terminate()
            app.launchArguments = ["-layout", "qwerty", "-numberRow", "1"] + args
            app.launch(); sleep(2); app.terminate()
        }
        // The message box is the lowest text input (a new chat also has "To:").
        var body: XCUIElement {
            let inputs = m.textViews.allElementsBoundByIndex + m.textFields.allElementsBoundByIndex
            return inputs.filter { $0.exists && $0.frame.height > 0 }.max { $0.frame.minY < $1.frame.minY } ?? m.textViews.firstMatch
        }
        func sendTap() {
            let button = m.buttons["sendButton"]
            if button.exists { button.tap() } else { let f = body.frame; at(f.maxX - 18, f.midY).tap() }
            sleep(2)
        }
        // Drafts left by earlier runs.
        func clear() {
            guard let v = body.value as? String, !v.isEmpty, v != body.placeholderValue else { return }
            body.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: v.count + 4))
            sleep(1)
        }
        // Opens a chat from the list (an sms: link opens a New Message sheet
        // whose recipient never resolves in the simulator).
        func chat(_ name: String, _ number: String) {
            m.activate(); sleep(2)
            if m.buttons["OK"].exists { m.buttons["OK"].tap(); sleep(1) }
            if m.buttons["Cancel"].exists { m.buttons["Cancel"].tap(); sleep(1) }
            if m.sheets.buttons["Delete Draft"].exists { m.sheets.buttons["Delete Draft"].tap(); sleep(1) }
            if !m.collectionViews["ConversationList"].exists { m.navigationBars.buttons.element(boundBy: 0).tap(); sleep(1) }
            m.cells.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", name, number)).firstMatch.tap()
            sleep(2)
            body.tap(); sleep(1)
            clear()
            // After a simulator restart iOS may bring back Apple's keyboard (its
            // keys are visible to the test, TsumuKey's aren't): its globe,
            // bottom left below the keys, switches to TsumuKey.
            // Messages also remembers a keyboard per chat: tap until it's TsumuKey.
            for _ in 0..<5 where m.keyboards.keys.count > 10 { at(42, 913).tap(); sleep(1) }
        }
        // Context messages go out once; reruns find them already in the chat.
        func send(_ text: String) {
            guard !m.staticTexts[text].exists else { return }
            body.typeText(text); sleep(1)
            sendTap()
        }
        let barY: CGFloat = 610
        let scene = ProcessInfo.processInfo.environment["SCENE"] ?? "latin"

        let es = ["-alphabet", "japanese", "-textMode", "letters", "-languages", "en,es", "-autoLanguages", "1"]
        // Numpad page keys (points): columns and rows.
        let padX: [CGFloat] = [44, 131, 220, 308, 396], padY: [CGFloat] = [662, 725, 787, 849]
        func pad(_ text: String) {
            let grid = ["+123", "-456", "*789", "A,0."]
            for c in text {
                for (r, row) in grid.enumerated() {
                    if let j = row.firstIndex(of: c) { at(padX[row.distance(from: row.startIndex, to: j)], padY[r]).tap() }
                }
            }
        }

        if scene == "latin" {
            // Lucía (incoming, drawn: "¿Cenamos el sábado? 🍝"): Spanish, then a
            // Japanese place whose chip isn't the kanji: 目白 is in the dropdown.
            settings(es)
            chat("Lucía", "555-1212")
            keys("vale, nos vemos en mejiro")
            sleep(2)
            at(412, barY).tap(); sleep(1)     // ⌄ opens the other conversions
            shot("scene-languages")
            at(412, barY).tap(); sleep(1)

            // Numpad (incoming, drawn: "How much do I owe you?").
            body.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 40)); sleep(1)
            keys("your share is ")
            at(40, 856).tap(); sleep(1)       // 123: the numpad
            pad("16.20")
            sleep(1)
            shot("scene-numpad")
            m.terminate()

            // Yuki (incoming, drawn: "何時ごろ着く？"): mixed English and Japanese,
            // then an emoji for the food.
            chat("Yuki", "564-8583")
            keys("im on my way, 7")
            at(3 + 5 * 43.4, 806).press(forDuration: 0.7)   // v: its long-press gives ":"
            keys("30gurai")
            sleep(2)
            shot("scene-japanese-abc")
            at(107, barY).tap(); sleep(1)     // the Japanese chip, first in the bar
            sendTap()
            keys("im craving curry ")
            sleep(2)
            shot("scene-emoji")
            m.terminate()
        } else if scene == "theme" {
            // Dark mode (set from the shell), letters coloured by thumb.
            settings(es + ["-letterScheme", "thumbs", "-theme", "night"])
            chat("Lucía", "555-1212")
            keys("yes, running a bit late ")
            sleep(2)
            shot("scene-theme")
            m.terminate()
            settings(["-letterScheme", "none", "-theme", "system"])
        } else if scene == "web" {
            // Safari's address bar: "www." in the comma's place, and the
            // long-press on "." (screenshotted from the shell while held).
            settings(es)
            let sf = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
            sf.activate(); sleep(3)
            let bar = sf.textFields["Address"].exists ? sf.textFields["Address"] : sf.buttons["Address"]
            if bar.exists { bar.tap() } else { sf.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.91)).tap() }
            sleep(2)
            for _ in 0..<5 where sf.keyboards.keys.count > 10 { at(42, 913).tap(); sleep(1) }
            keys("tsumukey.github")
            sleep(1)
            shot("scene-web-typing")
            print("HOLD-START")
            at(343, 856).press(forDuration: 6)
            print("HOLD-END")
            sleep(1)
            shot("scene-web-after")
            sf.terminate()
        } else if scene == "places" {
            settings(["-alphabet", "japanese", "-textMode", "letters", "-languages", "en,es", "-autoLanguages", "1"])
            chat("Giulia", "555-1212")
            for place in (ProcessInfo.processInfo.environment["PLACES"] ?? "mejiro").split(separator: ",").map(String.init) {
                body.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 60)); sleep(1)
                keys("vale, nos vemos en " + place); sleep(2)
                shot("place-" + place)
                at(412, barY).tap(); sleep(1)
                shot("placemore-" + place)
                at(412, barY).tap(); sleep(1)
            }
            m.terminate()
        } else {
            // Minji (the Yuki chat with the contact renamed; incoming, drawn:
            // "내일 시간 있어?"): Dubeolsik, 응 좋아.
            settings(["-alphabet", "korean", "-textMode", "hangul", "-languages", "en,fr,it", "-autoLanguages", "1"])
            chat("Minji", "564-8583")
            keys("dmd whgdk")
            sleep(2)
            shot("scene-korean")
            m.terminate()
        }

        settings(["-alphabet", "japanese", "-textMode", "letters", "-languages", "en,fr", "-autoLanguages", "1"])
    }

    /// Advanced → Back Up: Export opens the save dialog; saving and importing
    /// the file back are checked by hand (the Files picker isn't scriptable).
    func testExportSettings() throws {
        app.swipeUp(); app.swipeUp(); app.swipeUp()
        sleep(1)
        shot("backup-section")
        let export = app.buttons["Export settings"].firstMatch
        export.tap()
        sleep(6)
        shot("backup-share")
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
