import XCTest
@testable import eucaly

final class LyricsParserTests: XCTestCase {
    func testSectionHeadersAreCaseInsensitiveAndColonTolerant() {
        let raw = """
        Title

        Verse 1:
        line a

        VERSE:
        line b
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.metadata["title"], "Title")
        XCTAssertEqual(doc.slides.count, 2)
        XCTAssertEqual(doc.slides[0].label, "Verse 1")
        XCTAssertEqual(doc.slides[0].lines.first?.text, "line a")
        XCTAssertEqual(doc.slides[1].label, "Verse")
        XCTAssertEqual(doc.slides[1].lines.first?.text, "line b")
    }

    func testMeaningAndTransliterationInlineSections() {
        let raw = """
        Verse 1
        line 1

        Meaning:
        meaning line

        Transliteration:
        translit line
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        let lines = doc.slides[0].lines
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].languageTag, "")
        XCTAssertEqual(lines[0].text, "line 1")
        XCTAssertEqual(lines[1].languageTag, "Meaning")
        XCTAssertEqual(lines[1].text, "meaning line")
        XCTAssertEqual(lines[2].languageTag, "Transliteration")
        XCTAssertEqual(lines[2].text, "translit line")
    }

    func testTranslationInlineSectionAlias() {
        let raw = """
        Verse
        line 1

        Translation:
        translated line
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].lines.count, 2)
        XCTAssertEqual(doc.slides[0].lines[1].languageTag, "Translation")
        XCTAssertEqual(doc.slides[0].lines[1].text, "translated line")
    }

    func testTransalationTypoInlineSectionAlias() {
        let raw = """
        Verse
        line 1

        Transalation:
        translated line
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].lines.count, 2)
        XCTAssertEqual(doc.slides[0].lines[1].languageTag, "Translation")
    }

    func testMeaningIsPlacedBeforeTranslationRegardlessOfInputOrder() {
        let raw = """
        Verse 1
        line 1

        Translation:
        translated line

        Meaning:
        meaning line
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        let lines = doc.slides[0].lines
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].languageTag, "")
        XCTAssertEqual(lines[1].languageTag, "Meaning")
        XCTAssertEqual(lines[2].languageTag, "Translation")
        XCTAssertEqual(lines[1].text, "meaning line")
        XCTAssertEqual(lines[2].text, "translated line")
    }

    func testMeaningIsPlacedBeforeTranslationAliasRegardlessOfInputOrder() {
        let raw = """
        Chorus
        line 1

        Transalation:
        translated line

        Meaning:
        meaning line
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        let lines = doc.slides[0].lines
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[1].languageTag, "Meaning")
        XCTAssertEqual(lines[2].languageTag, "Translation")
    }

    func testDashSeparatorCreatesSlides() {
        let raw = """
        Verse
        one
        ---
        Verse
        two
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 2)
    }

    func testBlankLineSeparationWhenNoHeaders() {
        let raw = """
        line 1
        line 2

        line 3
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 2)
        XCTAssertEqual(doc.slides[0].lines.first?.text, "line 1\nline 2")
        XCTAssertEqual(doc.slides[1].lines.first?.text, "line 3")
    }

    func testSectionedWithoutSeparatorsSplitsOnPrimaryHeaders() {
        let raw = """
        Verse 1
        line a

        Chorus
        line b
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 2)
        XCTAssertEqual(doc.slides[0].label, "Verse 1")
        XCTAssertEqual(doc.slides[1].label, "Chorus")
    }

    func testInvisibleCharactersDoNotPreventSectionHeaderRecognition() {
        let raw = """
        \u{FEFF}Ver\u{034F}se\u{200B} 1\u{2060}
        line a

        \u{0007}Cho\u{FE0F}r\u{200D}us\u{0008}
        line b
        """

        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")

        XCTAssertEqual(doc.slides.count, 2)
        XCTAssertEqual(doc.slides[0].label, "Verse 1")
        XCTAssertEqual(doc.slides[0].lines.first?.text, "line a")
        XCTAssertEqual(doc.slides[1].label, "Chorus")
        XCTAssertEqual(doc.slides[1].lines.first?.text, "line b")
    }

    func testInvisibleCharactersDoNotPreventCompanionMarkerRecognition() {
        let raw = """
        Verse
        original line

        \u{FEFF}Trans\u{200B}lation:\u{2060}
        translated line
        """

        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")

        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].lines.count, 2)
        XCTAssertEqual(doc.slides[0].lines[1].languageTag, "Translation")
        XCTAssertEqual(doc.slides[0].lines[1].text, "translated line")
    }

    func testUnicodeWhitespaceIsAcceptedInsideMultiwordHeader() {
        let raw = """
        Pre\u{00A0}Chorus 2
        line
        """

        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")

        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].label, "Pre-Chorus 2")
        XCTAssertEqual(doc.slides[0].lines.first?.text, "line")
    }

    func testInvisibleCharactersInLyricsArePreserved() {
        let lyric = "keep\u{200D}together"
        let doc = LyricsParser.parseDocument("Verse\n\(lyric)", fileName: "test.txt")

        XCTAssertEqual(doc.slides.first?.lines.first?.text, lyric)
    }

    func testBracketedCompanionMarkerUsesSharedRecognition() {
        let raw = """
        Verse
        original line

        [Trans\u{FE0F}lation:]
        translated line
        """

        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")

        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].lines.count, 2)
        XCTAssertEqual(doc.slides[0].lines[1].languageTag, "Translation")
        XCTAssertEqual(
            LyricsSectionCatalog.canonicalCompanionHeaderLine("[Trans\u{FE0F}lation:]"),
            "Translation"
        )
    }

    func testCommonSectionHeadings() {
        let headings = [
            ("Intro", "Intro"),
            ("Outro", "Outro"),
            ("Ending", "Ending"),
            ("Instrumental", "Instrumental"),
            ("Vamp", "Vamp"),
            ("Coda", "Coda"),
            ("Pre Chorus", "Pre-Chorus"),
            ("Post-Chorus", "Post-Chorus"),
            ("Hook", "Chorus")
        ]

        for (heading, expectedLabel) in headings {
            let doc = LyricsParser.parseDocument(
                """
                \(heading)
                line
                """,
                fileName: "test.txt"
            )
            XCTAssertEqual(doc.slides.count, 1, heading)
            XCTAssertEqual(doc.slides[0].label, expectedLabel, heading)
            XCTAssertEqual(doc.slides[0].lines.first?.text, "line", heading)
        }
    }

    func testBracketedSectionHeadings() {
        let headings = [
            ("[Verse 1]", "Verse 1"),
            ("[Chorus:]", "Chorus"),
            ("[Pre Chorus 2]", "Pre-Chorus 2"),
            ("[Post-Chorus]", "Post-Chorus"),
            ("[Hook]", "Chorus"),
            ("[Instrumental]", "Instrumental")
        ]

        for (heading, expectedLabel) in headings {
            let doc = LyricsParser.parseDocument(
                """
                \(heading)
                line
                """,
                fileName: "test.txt"
            )
            XCTAssertEqual(doc.slides.count, 1, heading)
            XCTAssertEqual(doc.slides[0].label, expectedLabel, heading)
            XCTAssertEqual(LyricsSectionCatalog.canonicalHeaderLine(heading), expectedLabel, heading)
        }
    }

    func testHeadingDetectionIncludesHeadersAndCompanions() {
        XCTAssertTrue(LyricsSectionCatalog.isHeading("Verse 1"))
        XCTAssertTrue(LyricsSectionCatalog.isHeading("Meaning"))
        XCTAssertTrue(LyricsSectionCatalog.isHeading("Translation"))
        XCTAssertFalse(LyricsSectionCatalog.isHeading("Amazing grace"))
    }

    func testSeparatedCopyrightParagraphIncludesAllUnlabelledCreditText() {
        let raw = """
        Verse
        line a

        Reuben Morgan
        CCLI Song #2397964
        © 1998 Hillsong Music Publishing Australia
        For use solely with the SongSelect® Terms of Use.  All rights reserved. www.ccli.com
        CCLI License #308328
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].lines.first?.text, "line a")
        XCTAssertTrue(doc.metadata["copyright-footer"]?.hasPrefix("Reuben Morgan\nCCLI Song #2397964") == true)
        XCTAssertNil(doc.metadata["authors"])
    }

    func testCCLIMatchingPreservesOriginalMetadataValues() {
        let author = "Author\u{200D} Name"
        let copyright = "© 2026 Music\u{200D} Works"
        let claim = "Copyright\u{200D} claim"
        let rights = "For use solely with Song\u{200D}Select Terms of Use. www.ccli.com"
        let raw = """
        Verse
        line a

        Authors: \(author)
        C\u{034F}CLI Song #12345
        \(copyright)
        \(claim)
        \(rights)
        CCLI License #67890
        """

        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")

        XCTAssertEqual(doc.metadata["authors"], author)
        XCTAssertEqual(doc.metadata["ccli-songnumber"], "12345")
        XCTAssertEqual(doc.metadata["copyright"], copyright)
        XCTAssertEqual(doc.metadata["copyright-claim"], claim)
        XCTAssertEqual(doc.metadata["rights"], rights)
        XCTAssertEqual(doc.metadata["ccli-licensenumber"], "67890")
        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].lines.first?.text, "line a")
    }

    func testCCLILineInsideLyricsDoesNotStripContent() {
        let raw = """
        Verse
        My CCLI reference is in the lyric line

        Chorus
        Keep singing
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 2)
        XCTAssertEqual(doc.slides[0].lines.first?.text, "My CCLI reference is in the lyric line")
        XCTAssertEqual(doc.slides[1].lines.first?.text, "Keep singing")
    }

    func testSongSelectWordInsideLyricsDoesNotStripContent() {
        let raw = """
        Verse
        We sing songselect together
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides[0].lines.first?.text, "We sing songselect together")
    }

    func testUnconfirmedCCLIFooterRemainsLyricContent() {
        let raw = """
        Verse
        line a

        CCLI Song #2397964
        Not really metadata
        """
        let doc = LyricsParser.parseDocument(raw, fileName: "test.txt")
        XCTAssertEqual(doc.slides.count, 1)
        XCTAssertEqual(doc.slides.first?.lines.first?.text, "line a\n\nCCLI Song #2397964\nNot really metadata")
    }

    func testHeadingMatchesMustConsumeTheEntireLine() {
        for lyric in ["Verse 1 of your goodness", "Pre Chorus 2 sing with us", "Meaning is everywhere", "Chorus 1 2", "Verse -1"] {
            XCTAssertNil(LyricsSectionCatalog.parseHeader(lyric))
            XCTAssertEqual(LyricsParser.parseDocument("Verse\n" + lyric).slides.first?.lines.first?.text, lyric)
        }
    }

    func testStandaloneFirstStanzaIsNotGuessedToBeATitle() {
        let document = LyricsParser.parseDocument("First lyric\n\nSecond lyric")
        XCTAssertNil(document.metadata["title"])
        XCTAssertEqual(document.slides.map { $0.lines.first?.text }, ["First lyric", "Second lyric"])
    }

    func testExplicitAndFilenameSupportedTitlesPreserveLegacyDocuments() {
        let document = LyricsParser.parseDocument("#title: می\u{200C}خوانم\n\nFirst lyric\n\nSecond lyric")
        XCTAssertEqual(document.metadata["title"], "می\u{200C}خوانم")
        XCTAssertEqual(document.slides.count, 2)
        let legacy = LyricsParser.parseDocument("My Song\n\nFirst lyric", fileName: "My Song.txt")
        XCTAssertEqual(legacy.metadata["title"], "My Song")
        XCTAssertEqual(legacy.slides.first?.lines.first?.text, "First lyric")
    }

    func testAllLineEndingsAndDecoratedBoundariesUseTheSameRules() {
        for newline in ["\r", "\r\n", "\u{0085}", "\u{2028}", "\u{2029}"] {
            let document = LyricsParser.parseDocument("Verse" + newline + "One" + newline + "Chorus" + newline + "Two")
            XCTAssertEqual(document.slides.map { $0.lines.first?.text }, ["One", "Two"])
        }
        XCTAssertEqual(LyricsParser.parseDocument("One\n---\u{FEFF}\nTwo").slides.count, 2)
        XCTAssertEqual(LyricsParser.parseDocument("One\n----\nTwo").slides.count, 2)
        XCTAssertEqual(LyricsParser.parseDocument("One\n\u{FEFF}\nTwo").slides.count, 2)
    }

    func testCCLIFooterWithoutAuthorNeverRemovesFinalLyric() {
        for gap in ["\n", "\n\n"] {
            let document = LyricsParser.parseDocument("Verse\nKeep this final lyric" + gap + "CCLI Song #123\nCCLI License #456")
            XCTAssertEqual(document.slides.first?.lines.first?.text, "Keep this final lyric")
            XCTAssertNil(document.metadata["authors"])
        }
    }

    func testOnlyASeparatedCopyrightParagraphDefinesTheWholeCreditBoundary() {
        for prefix in ["Verse\n", "Verse\nOne\n\n"] {
            let document = LyricsParser.parseDocument(prefix + "Final lyric\nCCLI Song #123\n© 2026 Publisher\nFor use solely with SongSelect Terms of Use. ccli.com\nCCLI License #456")
            // Without a separate paragraph, explicit legacy CCLI fields keep
            // the adjacent lyric. A separated © paragraph now includes ALL of
            // its nonempty lines, even the formerly ambiguous "Final lyric".
            XCTAssertEqual(document.slides.first?.lines.first?.text, prefix == "Verse\n" ? "Final lyric" : "One")
            if prefix != "Verse\n" {
                XCTAssertTrue(document.metadata["copyright-footer"]?.hasPrefix("Final lyric\nCCLI Song #123") == true)
            }
            XCTAssertNil(document.metadata["authors"])
        }
    }

    func testMetadataLookingWordsAndUnknownFooterTextRemainLyrics() {
        let input = "Verse\nCCLI is part of this lyric\n© We sing together\nCCLI Song #123\nCCLI License #456\nKeep singing"
        let document = LyricsParser.parseDocument(input)
        XCTAssertTrue(document.metadata.isEmpty)
        XCTAssertEqual(document.slides.first?.lines.first?.text, String(input.dropFirst(6)))
    }

    func testEmptyHeadingsAndRepeatedSeparatorsDoNotProduceEmptySlides() {
        let document = LyricsParser.parseDocument("---\nVerse 1\n---\n---\nChorus\nOne\n---\nMeaning\n---")
        XCTAssertEqual(document.slides.count, 1)
        XCTAssertEqual(document.slides.first?.index, 1)
        XCTAssertEqual(document.slides.first?.lines.first?.text, "One")
    }

    func testTitleImmediatelyBeforeASectionHeadingIsRecognized() {
        let document = LyricsParser.parseDocument("My Song\nVerse 1\nFirst lyric")
        XCTAssertEqual(document.metadata["title"], "My Song")
        XCTAssertEqual(document.slides.first?.label, "Verse 1")
        XCTAssertEqual(document.slides.first?.lines.first?.text, "First lyric")
    }

    func testBlankLinesBeforeCompanionsStayInTheSameUnheadedSlide() {
        let document = LyricsParser.parseDocument("First lyric\n\nMeaning\nFirst meaning\n\nTranslation\nFirst translation\n\nSecond lyric")
        XCTAssertEqual(document.slides.count, 2)
        XCTAssertEqual(document.slides.first?.lines.map(\.text), ["First lyric", "First meaning", "First translation"])
        XCTAssertEqual(document.slides.last?.lines.first?.text, "Second lyric")
    }

    func testFilenameMatchingLyricsWithCompanionsAreNotRemovedAsATitle() {
        for gap in ["\n", "\n\n"] {
            let document = LyricsParser.parseDocument("First lyric" + gap + "Translation\nTranslated lyric", fileName: "First lyric.txt")
            XCTAssertNil(document.metadata["title"])
            XCTAssertEqual(document.slides.count, 1)
            XCTAssertEqual(document.slides.first?.lines.map(\.text), ["First lyric", "Translated lyric"])
        }
    }

    func testFilenameMatchingTitleBeforeAnExplicitSeparatorIsRecognized() {
        let document = LyricsParser.parseDocument("My Song\n---\nFirst lyric", fileName: "My Song.txt")
        XCTAssertEqual(document.metadata["title"], "My Song")
        XCTAssertEqual(document.slides.count, 1)
        XCTAssertEqual(document.slides.first?.lines.first?.text, "First lyric")
    }

    func testLyricsWithoutCopyrightDoNotInventCCLINumbers() {
        let document = LyricsParser.parseDocument("Verse 1\nAmazing grace\n\nChorus\nPraise God", fileName: "Grace.txt")
        XCTAssertNil(document.metadata["ccli-songnumber"])
        XCTAssertNil(document.metadata["ccli-licensenumber"])
        XCTAssertNil(document.metadata["authors"])
        XCTAssertNil(document.metadata["copyright"])
        XCTAssertEqual(document.slides.map(\.lines.first?.text), ["Amazing grace", "Praise God"])
    }

    func testChorusRepeatMarkerStaysLyricText() {
        let document = LyricsParser.parseDocument("Chorus x2\nSing it again", fileName: "Repeat.txt")
        XCTAssertFalse(LyricsSectionCatalog.isHeading("Chorus x2"))
        XCTAssertEqual(document.slides.count, 1)
        XCTAssertEqual(document.slides[0].lines.map(\.text), ["Chorus x2\nSing it again"])
        XCTAssertNotEqual(document.slides[0].label, "Chorus")
    }

    func testCopyrightClaimAtTheEndOfAConfirmedFooterIsNotProjected() {
        for suffix in ["", "\n", "\n\n"] {
            let document = LyricsParser.parseDocument("Verse\nKeep this lyric\nCCLI Song #123\n© 2026 Publisher\n(Admin. by Publisher)" + suffix)
            XCTAssertEqual(document.slides.first?.lines.first?.text, "Keep this lyric")
            XCTAssertEqual(document.metadata["copyright-claim"], "(Admin. by Publisher)")
        }
    }
}
