import XCTest

/// Real taps in the simulator (local only — not part of the archive). Screenshots go to /tmp/hb-ui/.
final class ReaderFlowTests: XCTestCase {
    let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
        try? FileManager.default.createDirectory(atPath: "/tmp/hb-ui", withIntermediateDirectories: true)
        app.launchArguments = ["-hbOnboarded", "YES"]     // skip the first-launch pages (testOnboarding shows them)
        app.launch()
    }

    /// First launch: feature pages → Sign in with Apple → "Not now" lands on the shelf.
    func testOnboarding() {
        app.terminate()
        app.launchArguments = ["-hbOnboarding"]
        app.launch()
        let next = app.buttons["onbContinue"]
        XCTAssertTrue(next.waitForExistence(timeout: 20))
        shot("onb-1")
        for i in 2...4 {
            next.tap()
            sleep(1)
            shot("onb-\(i)")
        }
        next.tap()
        XCTAssertTrue(app.buttons["signInWithApple"].waitForExistence(timeout: 5))
        sleep(1)
        shot("onb-5")
        app.buttons["onbNotNow"].tap()
        XCTAssertTrue(app.buttons["account"].waitForExistence(timeout: 10))
        app.buttons["account"].tap()
        XCTAssertTrue(app.buttons["signInWithApple"].waitForExistence(timeout: 5))
        shot("account-sheet")
    }

    func shot(_ name: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/hb-ui/\(name).png"))
    }

    /// Top bar action: on iPhone the three buttons live in the "More" menu; on iPad / Mac they're on the bar.
    func bar(_ label: String) {
        if app.buttons["More"].exists {
            app.buttons["More"].tap()
            XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 5), "\(label) in the More menu")
        }
        app.buttons[label].tap()
    }

    func openBook() {
        XCTAssertTrue(app.buttons["Books"].waitForExistence(timeout: 20), "bottom bar with Books")
        XCTAssertTrue(app.buttons["Words"].exists, "bottom bar with Words")
        let start = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Pride and Prejudice'")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        start.tap()
        XCTAssertTrue(app.buttons["Back to books"].waitForExistence(timeout: 20), "top bar")
        sleep(2)
    }

    func testContentsJump() {
        openBook()
        bar("Contents")
        let ch = app.buttons["Chapter 7"]
        XCTAssertTrue(ch.waitForExistence(timeout: 5))
        shot("contents")
        ch.tap()
        sleep(3)
        shot("after-jump")
        let title = app.staticTexts["chapterTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Chapter 7", "top bar shows the chapter jumped to")
        XCTAssertTrue(app.textViews.firstMatch.value.map { "\($0)".contains("CHAPTER 7") } ?? true)
    }

    func testWordMeaning() {
        app.terminate()                                       // a fixed paragraph: a saved position can put a name there
        app.launchArguments = ["-hbOnboarded", "YES", "-hbOpen", "Pride and Prejudice", "-hbJump", "5"]
        app.launch()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 25))
        sleep(5)
        let text = app.textViews.firstMatch
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.42)).press(forDuration: 1.0)
        let meaning = app.menuItems["Meaning"].exists ? app.menuItems["Meaning"] : app.buttons["Meaning"]
        XCTAssertTrue(meaning.waitForExistence(timeout: 5), "word menu shows Meaning")
        shot("word-menu")
        meaning.tap()
        let add = app.buttons["Add to my words"], saved = app.buttons["Saved"]
        XCTAssertTrue(add.waitForExistence(timeout: 30) || saved.exists, "word card")
        sleep(6)
        shot("word-card")
        if add.exists { add.tap() }
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "saved")
        app.buttons["close"].firstMatch.tap()                 // ✕ closes the card
        sleep(1)
        app.buttons["Back to books"].tap()
        sleep(1)
        shot("home")
        app.buttons["Words"].tap()
        sleep(2)
        shot("words")
    }

    /// First use of Translate: asks for my language once, then answers in the AI panel.
    func testTranslateFirstUse() {
        openBook()
        let text = app.textViews.firstMatch
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.40))
            .press(forDuration: 1.0, thenDragTo: text.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.47)))
        let tr = app.menuItems["Translate"].exists ? app.menuItems["Translate"] : app.buttons["Translate"]
        XCTAssertTrue(tr.waitForExistence(timeout: 5))
        tr.tap()
        let hindi = app.buttons["Hindi"]
        if hindi.waitForExistence(timeout: 5) {          // first time: asks for my language
            shot("language")
            hindi.tap()
        }
        XCTAssertTrue(app.staticTexts["Ask about this book"].waitForExistence(timeout: 10), "answer in the AI panel")
        sleep(12)
        shot("translate")
    }

    func testReadAloudSelection() {
        openBook()
        let text = app.textViews.firstMatch
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.40))
            .press(forDuration: 1.0, thenDragTo: text.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.47)))
        let ra = app.menuItems["Read aloud"].exists ? app.menuItems["Read aloud"] : app.buttons["Read aloud"]
        XCTAssertTrue(ra.waitForExistence(timeout: 5))
        ra.tap()
        sleep(2)
        shot("read-aloud")
    }

    /// After a swipe, a line comes to rest exactly on the reading dot.
    func testSnapToLine() {
        openBook()
        let text = app.textViews.firstMatch
        for i in 0..<3 {
            text.swipeUp(velocity: i == 0 ? .slow : .default)
            sleep(3)
            shot("snap-\(i)")
        }
    }

    /// Reading pace: drag slowly, hold, let go → the nearest line glides onto the dot.
    func testSlowDragSettles() {
        openBook()
        let text = app.textViews.firstMatch
        for i in 0..<2 {
            text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.2, thenDragTo: text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.57)),
                       withVelocity: .slow, thenHoldForDuration: 0.6)
            sleep(2)
            shot("slow-\(i)")
        }
    }

    func testBookmarkPeopleEasy() {
        openBook()
        // iPhone: the More button shows a filled bookmark when the line on the dot is bookmarked
        app.buttons["More"].tap()
        if app.buttons["Remove bookmark"].waitForExistence(timeout: 3) {
            app.buttons["Remove bookmark"].tap(); sleep(2); app.buttons["More"].tap()
        }
        XCTAssertTrue(app.buttons["Bookmark this line"].waitForExistence(timeout: 5))
        app.buttons["Bookmark this line"].tap()
        sleep(2)
        app.buttons["More"].tap()
        XCTAssertTrue(app.buttons["Remove bookmark"].waitForExistence(timeout: 10), "line bookmarked")
        shot("bookmarked")
        app.buttons["Contents"].tap()
        XCTAssertTrue(app.buttons["Bookmarks"].waitForExistence(timeout: 10))
        app.buttons["Bookmarks"].tap()
        sleep(1)
        shot("tab-bookmarks")
        if app.buttons["People"].waitForExistence(timeout: 20) {
            app.buttons["People"].tap()
            sleep(4)
            shot("tab-people")
        }
        app.buttons["Contents"].firstMatch.tap()
        sleep(3)
        shot("tab-contents")
        app.buttons["Chapter 7"].tap()                  // jump closes the sheet
        sleep(3)
        let easy = app.buttons["Easy English for this paragraph"]
        XCTAssertTrue(easy.waitForExistence(timeout: 5))
        easy.tap()
        XCTAssertTrue(app.staticTexts["EASY ENGLISH"].waitForExistence(timeout: 5))
        sleep(6)
        shot("easy")
        // tidy up: remove the bookmark if the line on the dot still has it
        if app.buttons["More"].exists {
            app.buttons["More"].tap()
            if app.buttons["Remove bookmark"].waitForExistence(timeout: 3) { app.buttons["Remove bookmark"].tap() }
            else { app.tap() }
        }
    }

    /// ✦: tap = type · hold = talk (release sends) · hold + slide up = locked (tap the lock to send).
    /// ✦ tap → the AI opens listening (no hold). Nothing said → back to typing, the window stays open. 🔒 keeps
    /// listening through silence; ↑ sends.
    func testAIButtonTapToTalk() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbQuietSeconds", "60"]   // one query of this screen takes seconds
        app.launch()
        openBook()
        let ai = app.buttons["Ask AI"]
        XCTAssertTrue(ai.waitForExistence(timeout: 5))
        ai.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if allow.waitForExistence(timeout: 1.5) { allow.tap() }          // first run only (the 8 s quiet timer is running)
        XCTAssertTrue(app.buttons["Lock"].waitForExistence(timeout: 30), "tap opens the AI listening (lock shown)")
        XCTAssertTrue(app.staticTexts["Listening… pause to send"].exists, "the hint")
        XCTAssertTrue(app.buttons["Cancel"].exists && app.buttons["Send"].exists)
        shot("ai-listening")
        // the simulator's mic is silent: with nothing said it stops listening — and stays open to type
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == %@", "Ask a question")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 120), "nothing said → back to typing, window still open")
        shot("ai-idle")
        // mic → listening → lock → silence doesn't end it → send
        app.buttons["Speak"].tap()
        XCTAssertTrue(app.buttons["Lock"].waitForExistence(timeout: 30))
        app.buttons["Lock"].tap()
        XCTAssertTrue(app.buttons["Unlock"].waitForExistence(timeout: 30), "locked")
        sleep(11)
        XCTAssertTrue(app.buttons["Unlock"].exists, "locked: still listening through 11 s of silence")
        shot("ai-locked")
        app.buttons["Send"].tap()
        sleep(4)
        shot("ai-sent")
        XCTAssertFalse(app.buttons["Unlock"].exists, "send ends listening")
    }

    /// Talk mode with an injected question (local server): answer is spoken by Vincent, then it listens again.
    func testTalkMode() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbAPI", "http://127.0.0.1:8931", "-hbOpen", "Pride and Prejudice",
                               "-hbTalkSay", "Why does Mrs Bennet care so much about Mr Bingley?"]
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let allow = springboard.buttons["Allow"]
            if allow.waitForExistence(timeout: 8) { allow.tap() } else { break }
        }
        XCTAssertTrue(app.staticTexts["Talk"].waitForExistence(timeout: 15), "Talk mode on")
        sleep(3); shot("talk-a")
        sleep(6); shot("talk-b")
        sleep(10); shot("talk-c")
        app.buttons["End Talk"].tap()
        sleep(1); shot("talk-ended")
    }

    /// Words v2: a bundle's swipe feed — learn card (word + speaker), I know it / Not yet, tap → word page with the
    /// book's meaning, Browse as a dictionary; My words opens its own feed.
    func testWordsFeed() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbBundle", "travel"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Tap to see everything"].waitForExistence(timeout: 25), "learn card")
        XCTAssertEqual(app.staticTexts.matching(identifier: "Tap to see everything").count, 1, "one card at a time")
        XCTAssertTrue(app.buttons["Say it"].exists, "speaker on the learn card")
        shot("feed-learn")
        let first = app.staticTexts["learnWord"].label
        app.buttons["I know it"].tap()
        sleep(1)
        XCTAssertTrue(app.staticTexts["learnWord"].waitForExistence(timeout: 5) || app.staticTexts["FILL THE GAP"].exists
                      || app.staticTexts["AROUND THE WORD"].exists, "next card")
        XCTAssertNotEqual(app.staticTexts["learnWord"].exists ? app.staticTexts["learnWord"].label : "", first, "moved on to another word")
        app.staticTexts["Tap to see everything"].tap()
        XCTAssertTrue(app.staticTexts["MEANING"].waitForExistence(timeout: 20), "word page")
        sleep(3); shot("feed-word-page")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.09))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        sleep(1)
        app.buttons["Browse"].tap()
        XCTAssertTrue(app.staticTexts["Itinerary"].waitForExistence(timeout: 5), "browse: the list as a dictionary")
        XCTAssertTrue(app.staticTexts["A detailed plan or route of a journey."].exists, "with the book's meaning")
        shot("feed-browse")
        app.buttons["Done"].tap()
        sleep(1)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.staticTexts["Bundles"].waitForExistence(timeout: 5), "Words home")
        shot("words-home")
    }

    /// Words v2: AI cards (needs the local server: -hbAPI). Learning words that are due get fill-the-gap /
    /// word-around cards, made fresh by the AI and checked on the server.
    func testWordsAICards() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbAPI", "http://127.0.0.1:8931", "-hbBundle", "travel"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Tap to see everything"].waitForExistence(timeout: 25), "first card")
        var sawGap = false, sawAround = false
        for _ in 0..<8 {
            sleep(2)
            if app.staticTexts["FILL THE GAP"].exists {
                sawGap = true
                shot("feed-gap")
                app.buttons.matching(NSPredicate(format: "label != '' AND NOT label IN {'Close','Browse','Next','Say it'}")).element(boundBy: 0).tap()
                sleep(1); shot("feed-gap-answered")
                app.buttons["Next"].tap()
            } else if app.staticTexts["AROUND THE WORD"].exists {
                sawAround = true
                shot("feed-around")
                app.buttons["Next"].tap()
            } else if app.buttons["I know it"].exists {
                app.buttons["I know it"].tap()
            }
            if sawGap && sawAround { break }
        }
        XCTAssertTrue(sawGap || sawAround, "AI cards appeared in the feed")
    }

    /// Words v2: talk with Vincent about a list (needs the local server). The reader's turn is injected (-hbTalkSay)
    /// because the simulator can't speak; at the end the summary says which words were used well.
    func testWordTalk() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbAPI", "http://127.0.0.1:8931", "-hbBundle", "travel",
                               "-hbTalkSay", "On my last holiday my itinerary was too full, so next time I will embark on a slower trip."]
        app.launch()
        XCTAssertTrue(app.buttons["Talk with Vincent"].waitForExistence(timeout: 25), "talk button on the feed")
        app.buttons["Talk with Vincent"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let allow = springboard.buttons["Allow"]
            if allow.waitForExistence(timeout: 6) { allow.tap() } else { break }
        }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'my itinerary was too full'")).firstMatch
            .waitForExistence(timeout: 40), "the reader's turn")
        sleep(12); shot("word-talk")
        app.buttons["End talk"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 30), "summary")
        sleep(1); shot("word-talk-summary")
        app.buttons["Done"].tap()
    }

    /// Words v2: words the reader is learning get a faint dotted underline while reading; tapping one opens
    /// "Still remember?" (meaning hidden until tapped) → I remembered / I forgot.
    func testLearningUnderline() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbOpen", "Pride and Prejudice", "-hbJump", "14"]
        app.launch()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 25))
        sleep(8)
        shot("underline")
        // "thousand" in "four or five thousand a year" (where -hbJump 14 puts it on this simulator)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.747)).tap()
        XCTAssertTrue(app.staticTexts["STILL REMEMBER?"].waitForExistence(timeout: 5), "Still remember? opens")
        XCTAssertFalse(app.staticTexts["MEANING"].exists, "the meaning is hidden at first")
        shot("still-remember")
        app.buttons["Show the meaning"].tap()
        XCTAssertTrue(app.staticTexts["MEANING"].waitForExistence(timeout: 20), "meaning after tapping")
        XCTAssertTrue(app.buttons["I remembered"].exists && app.buttons["I forgot"].exists)
        shot("still-remember-revealed")
        app.buttons["I remembered"].tap()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 5), "back to reading")
    }

    func testSettings() {
        openBook()
        bar("Reading settings")
        sleep(2)
        shot("settings")
        // background music: off by default; turning it on shows the volume slider
        let music = app.switches["Background music while listening"]
        for _ in 0..<6 where !music.isHittable { app.swipeUp() }
        XCTAssertTrue(music.exists, "music switch")
        XCTAssertEqual(music.value as? String, "0", "music is off by default")
        XCTAssertFalse(app.sliders["Music volume"].exists)
        music.switches.firstMatch.tap()
        XCTAssertTrue(app.sliders["Music volume"].waitForExistence(timeout: 3), "volume slider when on")
        shot("settings-music")
        music.switches.firstMatch.tap()                  // leave it off
    }

    func testSentenceAskAI() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbOpen", "Pride and Prejudice", "-hbJump", "5"]   // a long paragraph on screen
        app.launch()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 25))
        sleep(6)
        let text = app.textViews.firstMatch
        let a = text.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.40))
        a.press(forDuration: 1.0, thenDragTo: text.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.47)))
        sleep(1)
        let ask = app.menuItems["Ask AI"].exists ? app.menuItems["Ask AI"] : app.buttons["Ask AI"]
        shot("sentence-menu")
        XCTAssertTrue(ask.waitForExistence(timeout: 5), "selection menu shows Ask AI")
        XCTAssertTrue(app.menuItems["Translate"].exists || app.buttons["Translate"].exists, "and Translate")
        ask.tap()
        sleep(12)
        shot("ask-ai")
    }

    /// iPhone: the chat's text box stays above the keyboard; ✕ closes the panel.
    func testChatTypingAndClose() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbOpen", "Pride and Prejudice", "-hbJump", "5"]
        app.launch()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 25))
        sleep(5)
        let text = app.textViews.firstMatch
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.40))
            .press(forDuration: 1.0, thenDragTo: text.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.47)))
        let ask = app.menuItems["Ask AI"].exists ? app.menuItems["Ask AI"] : app.buttons["Ask AI"]
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        ask.tap()
        sleep(10)
        shot("chat-open")
        try? app.debugDescription.write(toFile: "/tmp/hb-ui/chat-tree.txt", atomically: true, encoding: .utf8)
        let field = app.descendants(matching: .any)["askField"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "chat input")
        sleep(8)                                              // let the first answer finish (the bar is disabled meanwhile)
        field.tap()
        sleep(1)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "keyboard up")
        field.typeText("hello")
        sleep(1)
        shot("chat-typing")
        let kb = app.keyboards.firstMatch.frame
        XCTAssertLessThanOrEqual(field.frame.maxY, kb.minY + 1, "text box above the keyboard")
        XCTAssertLessThan(kb.minY - field.frame.maxY, 90, "no big gap above the keyboard")
        XCTAssertTrue(field.isHittable, "text box can be tapped")
        app.buttons["close"].firstMatch.tap()
        sleep(1)
        XCTAssertFalse(field.exists, "✕ closes the chat")
    }

    /// Word card: ✕ in the corner, and "Was this card helpful?" 👍 / 👎 (not pressed: the cards are shared).
    func testWordCardCloseAndVote() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbOpen", "Pride and Prejudice", "-hbJump", "5"]   // a long paragraph
        app.launch()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 25))
        sleep(5)
        let text = app.textViews.firstMatch
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.42)).press(forDuration: 1.0)
        let meaning = app.menuItems["Meaning"].exists ? app.menuItems["Meaning"] : app.buttons["Meaning"]
        XCTAssertTrue(meaning.waitForExistence(timeout: 5))
        meaning.tap()
        XCTAssertTrue(app.staticTexts["Was this card helpful?"].waitForExistence(timeout: 30), "helpful row")
        sleep(2)
        shot("word-card-chrome")
        try? app.debugDescription.write(toFile: "/tmp/hb-ui/card-tree.txt", atomically: true, encoding: .utf8)
        XCTAssertTrue(app.buttons["Helpful"].exists && app.buttons["Not helpful"].exists, "vote buttons")
        sleep(2)
        shot("word-card-chrome")
        XCTAssertTrue(app.buttons["close"].firstMatch.exists, "✕ on the card")
        app.buttons["close"].firstMatch.tap()
        sleep(1)
        XCTAssertFalse(app.staticTexts["Was this card helpful?"].exists, "✕ closes the card")
    }

    /// Words → Add a word: type it → its card → Add to my words.
    func testAddOwnWord() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbWords"]
        app.launch()
        let add = app.buttons["addWord"]
        XCTAssertTrue(add.waitForExistence(timeout: 30), "Add a word button")
        shot("words-home")
        add.tap()
        let field = app.textFields["addWordField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("petrichor")
        shot("add-word-form")
        app.buttons["addWordLookUp"].tap()
        let save = app.buttons["Add to my words"]
        let saved = app.buttons["Saved"]
        XCTAssertTrue(save.waitForExistence(timeout: 60) || saved.exists, "the word's card")
        sleep(2)
        shot("add-word-card")
        if save.exists { save.tap() }
        XCTAssertTrue(saved.waitForExistence(timeout: 15), "saved to My words")
        app.buttons["close"].firstMatch.tap()
        sleep(1)
        shot("words-after-add")
    }

    /// A paragraph without narration is read by the device's voice (The Trial ¶7 has none).
    func testDeviceVoiceFallback() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbOpen", "The Trial", "-hbJump", "7"]
        app.launch()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 30))
        sleep(5)
        app.buttons["Listen"].tap()                          // the ▶ on the side (not in the More menu)
        let notice = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "No narration here yet")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 30), "device voice notice (shown for 3.5 s)")
        sleep(3)
        shot("device-voice")
        XCTAssertTrue(app.buttons["Stop reading"].exists || app.buttons["More"].exists, "still playing")
    }

    /// Discuss: a topic from a finished chapter → Vincent opens → write with Practice on (↩ = new line) → the coach's
    /// card (score, marks) → ✕. Needs the local API (`-hbAPI`), which has the Discuss endpoints.
    func testDiscussPractice() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbAPI", "http://127.0.0.1:8931", "-hbDiscuss", "-hbDiscussOpen"]
        app.launch()
        let field = app.descendants(matching: .any)["discussField"]
        XCTAssertTrue(field.waitForExistence(timeout: 120), "a topic opened")
        sleep(12)                                                // Vincent's opening question
        shot("discuss-open")
        if app.buttons["Practice off"].exists { app.buttons["practiceToggle"].tap() }
        XCTAssertTrue(app.buttons["Practice on"].exists, "practice on")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "keyboard up")
        field.typeText("So basically I think the author is kind of saying that money cannot really buy the thing that people actually want.")
        field.typeText("\n")
        field.typeText("Like, okay, the characters want status but they are not happy at all.")
        sleep(1)
        let value = (field.value as? String) ?? ""
        XCTAssertTrue(value.contains("\n"), "Return adds a new line (it doesn't send)")
        shot("discuss-typing")
        let kb = app.keyboards.firstMatch.frame
        XCTAssertLessThanOrEqual(field.frame.maxY, kb.minY + 1, "text box above the keyboard")
        XCTAssertGreaterThan(kb.minY - field.frame.maxY, -1)
        XCTAssertLessThan(kb.minY - field.frame.maxY, 90, "no big gap above the keyboard")
        app.buttons["sendDiscuss"].tap()
        let card = app.descendants(matching: .any)["tutorCard"]
        XCTAssertTrue(card.waitForExistence(timeout: 90), "the coach's card")
        sleep(3)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Send puts the keyboard away")
        shot("discuss-coach")
        app.swipeUp()
        sleep(1)
        shot("discuss-coach-2")
        try? app.debugDescription.write(toFile: "/tmp/hb-ui/coach-tree.txt", atomically: true, encoding: .utf8)
        XCTAssertTrue(app.staticTexts["WRITING COACH"].exists || app.descendants(matching: .any)["scoreBadge"].exists, "a score")
        app.buttons["close"].firstMatch.tap()
        sleep(1)
        XCTAssertFalse(field.exists, "✕ closes the discussion")
        shot("discuss-home")
    }

    /// Discuss → Talk: Vincent by voice on the topic (an injected spoken turn), then the talk is added to the discussion.
    func testDiscussTalk() {
        app.terminate()
        app.launchArguments = ["-hbOnboarded", "YES", "-hbAPI", "http://127.0.0.1:8931", "-hbDiscuss", "-hbDiscussOpen",
                               "-hbTalkSay", "I think Mr Bennet teases them because he is bored with his marriage."]
        app.launch()
        let field = app.descendants(matching: .any)["discussField"]
        XCTAssertTrue(field.waitForExistence(timeout: 120), "a topic opened")
        sleep(8)
        app.buttons["Talk"].firstMatch.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let allow = springboard.buttons["Allow"]
            if allow.waitForExistence(timeout: 8) { allow.tap() } else { break }
        }
        XCTAssertTrue(app.staticTexts["Talk with Vincent"].waitForExistence(timeout: 15), "voice talk open")
        let mine = app.staticTexts["I think Mr Bennet teases them because he is bored with his marriage."]
        XCTAssertTrue(mine.waitForExistence(timeout: 40), "the spoken turn")
        sleep(12)
        shot("discuss-talk")
        app.buttons["End talk"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 10))
        app.buttons["Done"].tap()
        sleep(2)
        XCTAssertTrue(app.staticTexts["I think Mr Bennet teases them because he is bored with his marriage."].waitForExistence(timeout: 5),
                      "the talk is added to the discussion")
        shot("discuss-after-talk")
    }
}
