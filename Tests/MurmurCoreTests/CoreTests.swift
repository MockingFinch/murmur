import XCTest
@testable import MurmurCore

final class DoubaoCodecTests: XCTestCase {
    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    func testEncodeMatchesTheWireFormat() throws {
        let cases: [(DoubaoFrame, String)] = [
            (DoubaoFrame(kind: .audioOnlyRequest, flags: .sequence, sequence: 2, payload: Data("ab".utf8)),
             "11210000" + "00000002" + "00000002" + "6162"),
            (DoubaoFrame(kind: .audioOnlyRequest, flags: [.sequence, .last], sequence: -3),
             "11230000" + "fffffffd" + "00000000"),
            (DoubaoFrame(kind: .fullClientRequest, flags: .sequence, serialization: .json, sequence: 1, payload: Data("{}".utf8)),
             "11111000" + "00000001" + "00000002" + "7b7d"),
            (DoubaoFrame(kind: .serverError, serialization: .json, errorCode: 45_000_001, payload: Data("x".utf8)),
             "11f01000" + "02aea541" + "00000001" + "78"),
            (DoubaoFrame(kind: .serverAck, flags: .sequence, sequence: 1, payload: Data("ok".utf8)),
             "11b10000" + "00000001" + "6f6b"),
        ]
        for (frame, want) in cases {
            let bytes = try DoubaoCodec.encode(frame)
            XCTAssertEqual(hex(bytes), want)
            XCTAssertEqual(try DoubaoCodec.decode(bytes), frame)
        }
    }

    func testGzipRoundTripAndLastFlag() throws {
        let json = Data(#"{"result":{"text":"你好，world"},"audio_info":{"duration":1200}}"#.utf8)
        let frame = DoubaoFrame(kind: .fullServerResponse, flags: [.sequence, .event], serialization: .json,
                                compression: .gzip, sequence: -5, event: 150, payload: json)
        let back = try DoubaoCodec.decode(try DoubaoCodec.encode(frame))
        XCTAssertEqual(back.payload, json)
        XCTAssertTrue(back.isLast)
        XCTAssertEqual(back.event, 150)
        XCTAssertEqual(DoubaoAPI.parse(back.payload), DoubaoAPI.Result(text: "你好，world", durationMS: 1200))
    }

    func testMalformedFramesAreRejected() {
        let bad: [[UInt8]] = [
            [0x11, 0x90],                                     // short
            [0x21, 0x90, 0x00, 0x00, 0, 0, 0, 1, 0, 0, 0, 0], // version 2
            [0x11, 0x50, 0x00, 0x00, 0, 0, 0, 0],             // unknown type
            [0x11, 0x91, 0x00, 0x00, 0, 0, 0, 1, 0, 0, 0, 9, 0x7b], // payload past the end
            [0x11, 0x91, 0x11, 0x00, 0, 0, 0, 1, 0, 0, 0, 2, 0xde, 0xad], // bad gzip
        ]
        for b in bad { XCTAssertThrowsError(try DoubaoCodec.decode(Data(b))) }
    }

    func testResultParsingVariants() {
        XCTAssertEqual(DoubaoAPI.parse(Data(#"{"result":[{"text":"一"},{"text":"二"}]}"#.utf8))?.text, "一二")
        XCTAssertEqual(DoubaoAPI.parse(Data(#"{"result":{"text":"","utterances":[{"text":"甲"},{"text":"乙"}]}}"#.utf8))?.text, "甲乙")
        XCTAssertNil(DoubaoAPI.parse(Data()))
    }

    func testServerErrorsAreClassified() {
        XCTAssertEqual(SpeechError.fromServer(code: 45_000_002, payload: Data()).kind, .noSpeech)
        XCTAssertTrue(SpeechError.fromServer(code: 55_000_031, payload: Data()).retryable)
        XCTAssertEqual(SpeechError.fromServer(code: 45_000_001, payload: Data(#"{"message":"requested resource not granted"}"#.utf8)).kind, .quota)
        XCTAssertEqual(SpeechError.fromServer(code: 45_000_001, payload: Data(#"{"message":"invalid access key"}"#.utf8)).kind, .auth)
    }

    func testStartRequestAsksForTheSecondPass() throws {
        let start = try JSONSerialization.jsonObject(with: DoubaoAPI.startRequest()) as! [String: Any]
        XCTAssertEqual((start["request"] as! [String: Any])["enable_nonstream"] as? Bool, true)
        XCTAssertEqual((start["audio"] as! [String: Any])["rate"] as? Int, 16_000)
        XCTAssertEqual(DoubaoAPI.endpoint.path, "/api/v3/sauc/bigmodel_async")
    }

    func testOnlyDoubaoASR2IsOffered() {
        XCTAssertEqual(DoubaoAPI.resources.map(\.id), ["volc.seedasr.sauc.duration", "volc.seedasr.sauc.concurrent"])
        // 1.0 choices saved by earlier versions move to 2.0, billed the same way.
        XCTAssertEqual(DoubaoAPI.current("volc.bigasr.sauc.duration"), "volc.seedasr.sauc.duration")
        XCTAssertEqual(DoubaoAPI.current("volc.bigasr.sauc.concurrent"), "volc.seedasr.sauc.concurrent")
        XCTAssertEqual(DoubaoAPI.current("volc.seedasr.sauc.concurrent"), "volc.seedasr.sauc.concurrent")
    }
}

final class SSEParserTests: XCTestCase {
    func testAnAnswerCutOffAtTheLengthLimitIsNotUsed() throws {
        var p = SSEChunkParser()
        _ = try p.consume(#"data: {"choices":[{"delta":{"content":"第一句。第二"},"finish_reason":"length"}]}"#)
        _ = try p.consume("data: [DONE]")
        XCTAssertThrowsError(try p.finish()) { e in
            let f = e as! PolishFailure
            XCTAssertEqual(f.kind, .truncated)
            XCTAssertFalse(f.retryable, "the same request would be cut off again")
        }
    }

    func testStreamWithKeepAlivesThinkingAndDone() throws {
        var p = SSEChunkParser()
        XCTAssertEqual(try p.consume(": OPENROUTER PROCESSING"), .keepAlive)
        XCTAssertEqual(try p.consume(#"data: {"model":"x/y","choices":[{"delta":{"reasoning":"hmm"}}]}"#), .chunk(delta: "", thinking: true))
        XCTAssertEqual(try p.consume(#"data: {"choices":[{"delta":{"content":"你好"}}]}"#), .chunk(delta: "你好", thinking: false))
        XCTAssertEqual(try p.consume(#"data: {"choices":[{"delta":{"content":"。"},"finish_reason":"stop"}]}"#), .chunk(delta: "。", thinking: false))
        XCTAssertEqual(try p.consume("data: [DONE]"), .done)
        XCTAssertNoThrow(try p.finish())
        XCTAssertEqual(p.content, "你好。")
        XCTAssertEqual(p.servedBy, "x/y")
    }

    func testMidStreamErrorIsRetryable() {
        var p = SSEChunkParser()
        XCTAssertThrowsError(try p.consume(#"data: {"error":{"code":502,"message":"Provider returned error"},"choices":[{"delta":{"content":""},"finish_reason":"error"}]}"#)) { e in
            XCTAssertTrue((e as! PolishFailure).retryable)
        }
    }

    func testTruncatedStreamIsAnError() throws {
        var p = SSEChunkParser()
        _ = try p.consume(#"data: {"choices":[{"delta":{"content":"half"}}]}"#)
        XCTAssertThrowsError(try p.finish()) { e in XCTAssertEqual((e as! PolishFailure).kind, .truncated) }
    }
}

final class PromptTests: XCTestCase {
    func testCleanStripsWrappers() {
        XCTAssertEqual(PolishPrompt.clean("<think>plan</think>\n你好。", input: "你好"), "你好。")
        XCTAssertEqual(PolishPrompt.clean("“明天见。”", input: "明天见"), "明天见。")
        XCTAssertEqual(PolishPrompt.clean("<transcript>\nHi there.\n</transcript>", input: "hi there"), "Hi there.")
        XCTAssertEqual(PolishPrompt.clean("```text\nok\n```", input: "ok"), "ok")
        // Quotes the speaker really said stay.
        XCTAssertEqual(PolishPrompt.clean("\"quoted\"", input: "\"quoted\""), "\"quoted\"")
    }

    func testMessagesFrameTheInput() {
        let d = PolishPrompt.messages(instructions: "Rules.", input: "嗯 你好", source: .dictation)
        XCTAssertTrue(d.system.hasPrefix("Rules."))
        XCTAssertEqual(d.user, "<transcript>\n嗯 你好\n</transcript>")
        let s = PolishPrompt.messages(instructions: "Rules.", input: "text", source: .selection)
        XCTAssertEqual(s.user, "<text>\ntext\n</text>")
    }

    func testTranslationNamesTheLanguage() {
        let m = TranslatePrompt.messages(instructions: TranslatePrompt.defaultInstructions, input: "你好", language: " Japanese ")
        XCTAssertTrue(m.system.hasPrefix("You are a professional translator. Translate the text into Japanese."))
        XCTAssertFalse(m.system.contains(TranslatePrompt.placeholder))
        XCTAssertTrue(m.system.contains("text to translate into Japanese"))
        XCTAssertEqual(m.user, "<text>\n你好\n</text>")
        // Instructions without the placeholder still get the language from the frame;
        // a blank language falls back to English.
        let plain = TranslatePrompt.messages(instructions: "Be brief.", input: "x", language: "  ")
        XCTAssertTrue(plain.system.hasPrefix("Be brief."))
        XCTAssertTrue(plain.system.contains("Reply with the English translation only"))
        let bare = TranslatePrompt.messages(instructions: "", input: "x", language: "French")
        XCTAssertTrue(bare.system.hasPrefix("The user message holds text to translate into French"))
    }

    func testDefaultPromptIsTheUsers() {
        XCTAssertTrue(PolishPrompt.defaultInstructions.hasPrefix("You are a transcription enhancement assistant."))
        XCTAssertTrue(PolishPrompt.defaultInstructions.hasSuffix("surrounding quotation marks."))
    }

    func testMetrics() {
        XCTAssertEqual(TextMetrics.visibleCharacters("a b\n你好"), 4)
        XCTAssertEqual(TextMetrics.cjkCharacters("API 很快"), 2)
    }
}

final class ReasoningTests: XCTestCase {
    func testLeastReasoning() {
        XCTAssertEqual(ReasoningSetting.least(for: nil), .effort("none"))
        XCTAssertEqual(ReasoningSetting.least(for: OpenRouterModel(id: "a/b", name: "")), .omit)
        XCTAssertEqual(ReasoningSetting.least(for: OpenRouterModel(id: "a/b", name: "", supportsReasoning: true, efforts: ["high", "low", "none"])), .effort("none"))
        XCTAssertEqual(ReasoningSetting.least(for: OpenRouterModel(id: "a/b", name: "", supportsReasoning: true, reasoningMandatory: true, efforts: ["high", "medium", "low"])), .effort("low"))
        XCTAssertEqual(ReasoningSetting.least(for: OpenRouterModel(id: "a/b", name: "", supportsReasoning: true, reasoningMandatory: true, efforts: ["high", "minimal"])), .effort("minimal"))
        XCTAssertEqual(ReasoningSetting.least(for: OpenRouterModel(id: "a/b", name: "", supportsReasoning: true, efforts: ["high", "low"])), .disabled)
    }

    func testModelListParsing() throws {
        let json = #"""
        {"data":[
          {"id":"g/flash","name":"G Flash","created":10,"context_length":1000,
           "architecture":{"output_modalities":["text"]},"endpoints":["/api/v1/chat/completions"],
           "pricing":{"prompt":"0.0000001","completion":"0.0000004"},
           "supported_parameters":["reasoning"],"reasoning":{"mandatory":true,"supported_efforts":["high","low"]},
           "top_provider":{"max_completion_tokens":8192}},
          {"id":"g/flash:batch","name":"batch","architecture":{"output_modalities":["text"]}},
          {"id":"g/image","name":"Image","architecture":{"output_modalities":["image"]}}
        ]}
        """#
        let models = try OpenRouterModel.parseList(Data(json.utf8))
        XCTAssertEqual(models.map(\.id), ["g/flash"])
        XCTAssertEqual(models[0].inputPrice, 0.1, accuracy: 1e-9)
        XCTAssertTrue(models[0].reasoningMandatory)
        XCTAssertEqual(models[0].maxOutput, 8192)
        // Saved before the field existed: still reads.
        let old = #"{"id":"a/b","name":"A","inputPrice":0,"outputPrice":0,"contextLength":0,"created":0,"supportsReasoning":false,"reasoningMandatory":false,"efforts":[]}"#
        XCTAssertNil(try JSONDecoder().decode(OpenRouterModel.self, from: Data(old.utf8)).maxOutput)
    }

    func testHTTPFailures() {
        XCTAssertEqual(PolishFailure.http(status: 400, body: Data(#"{"error":{"message":"Reasoning is mandatory for this endpoint"}}"#.utf8), retryAfter: nil).kind, .reasoningRejected)
        XCTAssertFalse(PolishFailure.http(status: 401, body: Data(), retryAfter: nil).retryable)
        XCTAssertTrue(PolishFailure.http(status: 429, body: Data(), retryAfter: 2).retryable)
        XCTAssertTrue(PolishFailure.http(status: 502, body: Data(), retryAfter: nil).retryable)
    }
}

final class StatsTests: XCTestCase {
    func testSummary() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let yesterday = now.addingTimeInterval(-86_400)
        let records = [
            UsageRecord(date: now, kind: .dictation, audioSeconds: 30, text: "你好世界，今天天气不错。", polish: .polished, waitSeconds: 1, attempts: 1),
            UsageRecord(date: now, kind: .refine, audioSeconds: 0, text: "Hello there", polish: .fallback, waitSeconds: 2, attempts: 3),
            UsageRecord(date: yesterday, kind: .dictation, audioSeconds: 10, text: "abc", polish: .skipped, waitSeconds: 0.5, attempts: 0),
        ]
        let s = UsageMath.summarize(records, now: now, days: 7, calendar: cal)
        XCTAssertEqual(s.today.dictations, 1)
        XCTAssertEqual(s.today.refines, 1)
        XCTAssertEqual(s.allTime.uses, 3)
        XCTAssertEqual(s.today.characters, 12 + 10)
        XCTAssertEqual(s.days.count, 7)
        XCTAssertEqual(s.days.last?.uses, 2)
        XCTAssertEqual(s.polishRate, 0.5)
        XCTAssertEqual(s.medianWait, 1)
        XCTAssertEqual(s.streak, 2)
    }

    func testShortcutDisplay() {
        XCTAssertEqual(Shortcut.default.display, "⌃X")
        XCTAssertEqual(Shortcut.translateDefault.display, "⌃⌘X")
        XCTAssertEqual(Shortcut.lookupDefault.display, "⌃⌘E")
        XCTAssertEqual(Shortcut(keyCode: 0x31, modifiers: Shortcut.option | Shortcut.command).caps, ["⌥", "⌘", "Space"])
        XCTAssertFalse(Shortcut(keyCode: 0x07, modifiers: Shortcut.shift).isValid)
        XCTAssertTrue(Shortcut(keyCode: 0x60, modifiers: 0).isValid)
    }
}

final class LookupTests: XCTestCase {
    func testOptimisticDirectionDetection() {
        XCTAssertEqual(LookupDirection.optimisticGuess(for: "swim"), .enToZh)
        XCTAssertEqual(LookupDirection.optimisticGuess(for: "RNM micro-normals"), .enToZh)
        XCTAssertEqual(LookupDirection.optimisticGuess(for: "我们一起去游泳"), .zhToEn)
        XCTAssertEqual(LookupDirection.optimisticGuess(for: "这个 API 的幂等性需要重新设计"), .zhToEn)
        XCTAssertEqual(LookupDirection.enToZh.flipped, .zhToEn)
        XCTAssertEqual(LookupDirection.zhToEn.flipped, .enToZh)
    }

    func testStandalonePromptAndContextFraming() {
        let m = LookupPrompt.messages(
            instructions: LookupPrompt.defaultInstructions,
            input: "baked",
            context: "baked PBR + RNM micro-normals",
            forcedDirection: nil
        )
        XCTAssertTrue(m.system.contains("@mode: dict"))
        XCTAssertTrue(m.system.contains("@mode: text"))
        XCTAssertEqual(m.user, "<text>\nbaked\n</text>\n<context>\nbaked PBR + RNM micro-normals\n</context>")

        let flipped = LookupPrompt.messages(
            instructions: "Custom standalone rules.",
            input: "API 幂等",
            context: nil,
            forcedDirection: .enToZh
        )
        XCTAssertTrue(flipped.system.hasPrefix("Custom standalone rules."))
        XCTAssertTrue(flipped.system.contains("User direction override"))
        XCTAssertEqual(flipped.user, "<text>\nAPI 幂等\n</text>")
    }

    func testStreamParserHandlesProgressiveDictionaryAndContextSense() {
        let partial = """
        @mode: dict
        @dir: EN -> 中文
        @headword: baked
        @brief: 烘烤的；烘焙的
        @us: /beɪkt/
        @uk: /beɪkt/
        @tags: Graphics | 3D
        @context: 烘焙的；预计算的 | 图形学：提前写入贴图
        @def: adj. | 烘焙的；烤干的
        @form: 原形 | ba
        """
        let mid = LookupStreamParser.parse(partial, query: "baked", isFinal: false)
        XCTAssertEqual(mid?.mode, .dictionary)
        XCTAssertEqual(mid?.direction, .enToZh)
        XCTAssertEqual(mid?.headword, "baked")
        XCTAssertEqual(mid?.brief, "烘烤的；烘焙的")
        XCTAssertEqual(mid?.phoneticUS, "/beɪkt/")
        XCTAssertEqual(mid?.phoneticUK, "/beɪkt/")
        XCTAssertEqual(mid?.tags, ["Graphics", "3D"])
        XCTAssertEqual(mid?.contextSense?.meaning, "烘焙的；预计算的")
        XCTAssertEqual(mid?.contextSense?.note, "图形学：提前写入贴图")
        XCTAssertEqual(mid?.definitions.count, 1)
        // Incomplete @form line without trailing newline is held until line completes.
        XCTAssertEqual(mid?.forms.count, 0)

        let full = partial + "ke\n@phrase: baked lighting | 烘焙光照\n"
        let done = LookupStreamParser.parse(full, query: "baked", isFinal: true)
        XCTAssertEqual(done?.forms, [.init(label: "原形", word: "bake")])
        XCTAssertEqual(done?.phrases, [.init(term: "baked lighting", gloss: "烘焙光照")])
        XCTAssertEqual(done?.primaryCopyText, "烘烤的；烘焙的")
        XCTAssertTrue(done?.formattedFullText.contains("In context: 烘焙的；预计算的") == true)
    }

    func testStreamParserHandlesSentenceAndThinkingAndFallback() {
        let streamed = """
        <think>This is a full sentence.</think>
        ```text
        @mode: text
        @dir: 中文 -> EN
        @text:
        Let's go swimming together.

        Meet at the pool at 5.
        ```
        """
        let entry = LookupStreamParser.parse(streamed, query: "我们一起去游泳\n五点在泳池见。", isFinal: true)
        XCTAssertEqual(entry?.mode, .sentence)
        XCTAssertEqual(entry?.direction, .zhToEn)
        XCTAssertEqual(entry?.translation, "Let's go swimming together.\n\nMeet at the pool at 5.")
        XCTAssertEqual(entry?.primaryCopyText, "Let's go swimming together.\n\nMeet at the pool at 5.")

        // Plain prose fallback when a local model omits @mode tags.
        let plain = LookupStreamParser.parse("Let's go swimming together.", query: "我们一起去游泳", isFinal: true)
        XCTAssertEqual(plain?.mode, .sentence)
        XCTAssertEqual(plain?.direction, .zhToEn)
        XCTAssertEqual(plain?.translation, "Let's go swimming together.")
    }
}

final class LookupPlacementTests: XCTestCase {
    private let laptop = ScreenBounds(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 875) // 37pt menu bar, 70pt bottom Dock
    )

    func testSingleScreenClampsAllFourEdgesBelowMenuBarAndAboveDock() {
        let card = CGSize(width: 368, height: 220)

        // Dragged way past the top menu bar: top of card must stop at visible.maxY - 4 (941).
        let top = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 500, y: 900),
            cardSize: card,
            pointer: CGPoint(x: 600, y: 975),
            screens: [laptop],
            margin: 4
        )
        XCTAssertEqual(top.origin.y + card.height, 941)
        XCTAssertEqual(top.origin.x, 500)

        // Dragged below the bottom Dock: bottom of card must stop at visible.minY + 4 (74).
        let bottom = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 500, y: -40),
            cardSize: card,
            pointer: CGPoint(x: 600, y: 20),
            screens: [laptop],
            margin: 4
        )
        XCTAssertEqual(bottom.origin.y, 74)

        // Dragged off left and right edges.
        let left = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: -180, y: 400),
            cardSize: card,
            pointer: CGPoint(x: 10, y: 500),
            screens: [laptop],
            margin: 4
        )
        XCTAssertEqual(left.origin.x, 4)

        let right = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 1400, y: 400),
            cardSize: card,
            pointer: CGPoint(x: 1500, y: 500),
            screens: [laptop],
            margin: 4
        )
        XCTAssertEqual(right.origin.x + card.width, 1508)
    }

    func testOversizedCardPinsHeaderBelowMenuBar() {
        let tallCard = CGSize(width: 368, height: 1000)
        let res = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 300, y: 200),
            cardSize: tallCard,
            pointer: CGPoint(x: 400, y: 960),
            screens: [laptop],
            margin: 4
        )
        XCTAssertEqual(res.origin.y + tallCard.height, 941)
    }

    func testSideBySideMonitorsAllowSmoothCrossingButBlockLShapedVoid() {
        let external = ScreenBounds(
            frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055)
        )
        let card = CGSize(width: 368, height: 220)

        // Straddling seam at y = 500 (header at 720, valid on both screens): allowed smoothly.
        let across = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 1380, y: 500),
            cardSize: card,
            pointer: CGPoint(x: 1490, y: 700),
            screens: [laptop, external],
            margin: 4
        )
        XCTAssertEqual(across.origin.x, 1380)

        // Near top of taller external monitor (header at 1040, above laptop's 945):
        // must NOT overhang left into dead space above the laptop.
        let overhang = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 1400, y: 820),
            cardSize: card,
            pointer: CGPoint(x: 1560, y: 1030),
            screens: [laptop, external],
            margin: 4
        )
        XCTAssertEqual(overhang.origin.x, 1516)
        XCTAssertEqual(overhang.origin.y + card.height, 1040)

        // Once pointer moves onto laptop, card drops cleanly below laptop's menu bar.
        let crossedToLaptop = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 1200, y: 820),
            cardSize: card,
            pointer: CGPoint(x: 1400, y: 960),
            screens: [laptop, external],
            margin: 4
        )
        XCTAssertEqual(crossedToLaptop.origin.y + card.height, 941)
    }

    func testVerticallyStackedMonitorsProtectLowerMenuBarWhileAllowingTransition() {
        let upper = ScreenBounds(
            frame: CGRect(x: 0, y: 982, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 982, width: 1920, height: 1055)
        )
        let card = CGSize(width: 368, height: 300)

        // Pointer still on lower screen inside its menu bar strip: card stops below lower menu bar.
        let lowerStop = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 400, y: 680),
            cardSize: card,
            pointer: CGPoint(x: 500, y: 965),
            screens: [laptop, upper],
            margin: 4
        )
        XCTAssertEqual(lowerStop.origin.y + card.height, 941)

        // Pointer crosses onto upper screen: header stays cleanly on upper screen (>= 982 + 34),
        // while body may smoothly straddle down onto the lower screen.
        let upperEntry = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 400, y: 700),
            cardSize: card,
            pointer: CGPoint(x: 500, y: 1000),
            screens: [laptop, upper],
            margin: 4
        )
        XCTAssertEqual(upperEntry.origin.y + card.height, 982 + 34)

        // Dragged past upper monitor's menu bar: stops at upper.visible.maxY - 4 (2033).
        let upperTop = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 400, y: 1900),
            cardSize: card,
            pointer: CGPoint(x: 500, y: 2050),
            screens: [laptop, upper],
            margin: 4
        )
        XCTAssertEqual(upperTop.origin.y + card.height, 2033)
    }

    func testDisplayDisconnectReclampsStrandedCardIntoRemainingScreen() {
        let card = CGSize(width: 368, height: 220)
        let reclamped = LookupPlacement.clampCardOrigin(
            proposedOrigin: CGPoint(x: 2400, y: 1200),
            cardSize: card,
            pointer: nil,
            screens: [laptop],
            margin: 4
        )
        XCTAssertEqual(reclamped.origin.x + card.width, 1508)
        XCTAssertEqual(reclamped.origin.y + card.height, 941)
    }

    func testAnchoredOriginClampsBothVerticalBoundsWithTopPriority() {
        let vis = CGRect(x: 14, y: 84, width: 1484, height: 847) // maxY = 931
        let card = CGSize(width: 368, height: 300)

        // anchorBelow with stale anchorEdgeY above visible top must clamp top <= 931.
        let belowTop = LookupPlacement.clampAnchoredCardOrigin(
            cardLeft: 200, anchorEdgeY: 980, anchorBelow: true, cardSize: card, visibleBounds: vis
        )
        XCTAssertEqual(belowTop.y + card.height, 931)

        // !anchorBelow with rawBottom below visible bottom must clamp bottom >= 84.
        let aboveBottom = LookupPlacement.clampAnchoredCardOrigin(
            cardLeft: 200, anchorEdgeY: 20, anchorBelow: false, cardSize: card, visibleBounds: vis
        )
        XCTAssertEqual(aboveBottom.y, 84)

        // Oversized card: top edge wins so header stays below menu bar.
        let huge = CGSize(width: 368, height: 1000)
        let oversized = LookupPlacement.clampAnchoredCardOrigin(
            cardLeft: 200, anchorEdgeY: 200, anchorBelow: true, cardSize: huge, visibleBounds: vis
        )
        XCTAssertEqual(oversized.y + huge.height, 931)
    }
}

final class PasteTargetPolicyTests: XCTestCase {
    func testDirectAndAncestorContentEditableRecognition() {
        // Standard text field / text area
        XCTAssertTrue(PasteTargetPolicy.isDirectlyEditable(AXNodeSnapshot(role: "AXTextArea")))
        XCTAssertTrue(PasteTargetPolicy.isDirectlyEditable(AXNodeSnapshot(role: "AXTextField")))
        XCTAssertFalse(PasteTargetPolicy.isDirectlyEditable(AXNodeSnapshot(role: "AXTextField", isSecure: true)))

        // Chromium/Electron contenteditable with settable AXSelectedText or marker range
        XCTAssertTrue(PasteTargetPolicy.isDirectlyEditable(AXNodeSnapshot(role: "AXGroup", isSelectedTextSettable: true)))
        XCTAssertTrue(PasteTargetPolicy.isDirectlyEditable(AXNodeSnapshot(
            role: "AXGroup", isValueSettable: true, hasTextSelectionOrCaretAttribute: true
        )))
        // Slider with settable AXValue but no text caret attribute must NOT look editable
        XCTAssertFalse(PasteTargetPolicy.isDirectlyEditable(AXNodeSnapshot(
            role: "AXSlider", isValueSettable: true, hasTextSelectionOrCaretAttribute: false
        )))

        // Focused AXStaticText nested inside an AXTextArea (Lexical / ProseMirror / rich editor)
        let nestedText = [
            AXNodeSnapshot(role: "AXStaticText"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXTextArea"),
            AXNodeSnapshot(role: "AXWebArea"),
        ]
        XCTAssertEqual(
            PasteTargetPolicy.decide(focusedChain: nestedText, hasEditablePointerTarget: false, allowPointerFallback: true),
            .caret
        )
        XCTAssertEqual(
            PasteTargetPolicy.decide(focusedChain: nestedText, hasEditablePointerTarget: false, allowPointerFallback: false),
            .caret
        )
    }

    func testButtonInsideCompositeInputIsNotPromotedToEditable() {
        let stopButtonInChatBox = [
            AXNodeSnapshot(role: "AXButton"),
            AXNodeSnapshot(role: "AXTextArea"),
            AXNodeSnapshot(role: "AXWebArea"),
        ]
        XCTAssertFalse(PasteTargetPolicy.isEditableChain(stopButtonInChatBox))
        XCTAssertEqual(
            PasteTargetPolicy.decide(focusedChain: stopButtonInChatBox, hasEditablePointerTarget: false, allowPointerFallback: true),
            .nowhere
        )
        XCTAssertEqual(
            PasteTargetPolicy.decide(focusedChain: stopButtonInChatBox, hasEditablePointerTarget: true, allowPointerFallback: true),
            .pointer
        )
    }

    func testOpaqueWebViewsAndContainersPasteOptimisticallyOnDictation() {
        // Electron/VS Code/Antigravity webview returning AXWebArea, AXWindow, or AXStaticText inside AXWebArea
        for role in ["AXWebArea", "AXWindow", "AXApplication", "AXScrollArea", "AXSplitGroup", "AXTabGroup"] {
            let chain = [AXNodeSnapshot(role: role)]
            XCTAssertEqual(
                PasteTargetPolicy.decide(focusedChain: chain, hasEditablePointerTarget: false, allowPointerFallback: true),
                .unknown,
                "Expected dictation into opaque \(role) to paste optimistically"
            )
            // Pointer fallback still takes priority when hovering over an explicit text field
            XCTAssertEqual(
                PasteTargetPolicy.decide(focusedChain: chain, hasEditablePointerTarget: true, allowPointerFallback: true),
                .pointer
            )
            // Selection rewrite on an uneditable webview/document remains read-only (.nowhere)
            XCTAssertEqual(
                PasteTargetPolicy.decide(focusedChain: chain, hasEditablePointerTarget: false, allowPointerFallback: false),
                .nowhere
            )
        }

        // AXStaticText inside AXWebArea (e.g., Lexical placeholder or contenteditable leaf without AXEditableAncestor)
        let webStaticText = [
            AXNodeSnapshot(role: "AXStaticText"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXWebArea"),
        ]
        XCTAssertEqual(
            PasteTargetPolicy.decide(focusedChain: webStaticText, hasEditablePointerTarget: false, allowPointerFallback: true),
            .unknown
        )
        XCTAssertEqual(
            PasteTargetPolicy.decide(focusedChain: webStaticText, hasEditablePointerTarget: false, allowPointerFallback: false),
            .nowhere
        )

        // Native read-only AXStaticText outside any web area stays .nowhere
        let nativeLabel = [
            AXNodeSnapshot(role: "AXStaticText"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXWindow"),
        ]
        XCTAssertEqual(
            PasteTargetPolicy.decide(focusedChain: nativeLabel, hasEditablePointerTarget: false, allowPointerFallback: true),
            .nowhere
        )
    }

    func testDefinitelyNonTextAndSecureControlsStillBlockPaste() {
        for role in ["AXList", "AXOutline", "AXTable", "AXRow", "AXButton", "AXCheckBox", "AXSlider", "AXImage", "AXLink"] {
            XCTAssertEqual(
                PasteTargetPolicy.decide(
                    focusedChain: [AXNodeSnapshot(role: role)],
                    hasEditablePointerTarget: false,
                    allowPointerFallback: true
                ),
                .nowhere
            )
        }
        XCTAssertEqual(
            PasteTargetPolicy.decide(
                focusedChain: [AXNodeSnapshot(role: "AXTextField", isSecure: true)],
                hasEditablePointerTarget: false,
                allowPointerFallback: true
            ),
            .nowhere
        )
    }
}

final class AudioInputPolicyTests: XCTestCase {
    private let builtIn = AudioInputDescriptor(uid: "builtin", name: "MacBook Pro Microphone", isDefault: false, isBuiltIn: true)
    private let iphone = AudioInputDescriptor(uid: "iphone", name: "iPhone Microphone", isDefault: false)
    private let virtualMirror = AudioInputDescriptor(uid: "imobie-virt", name: "iMobie Speaker", isDefault: false, isVirtual: true)
    private let aggregateMirror = AudioInputDescriptor(uid: "imobie-agg", name: "iMobie Aggregate Device", isDefault: false, isAggregate: true)
    private let usbMic = AudioInputDescriptor(uid: "usb-yeti", name: "Blue Yeti", isDefault: false)

    func testSystemDefaultBuiltInIsFirstWhenMirroringHDMIOutput() {
        let builtInDefault = AudioInputDescriptor(uid: "builtin", name: "MacBook Pro Microphone", isDefault: true, isBuiltIn: true)
        let ordered = AudioInputPolicy.orderedCandidates(
            devices: [virtualMirror, aggregateMirror, iphone, builtInDefault],
            preferredUID: ""
        )
        XCTAssertEqual(ordered.first?.uid, "builtin")
    }

    func testScreenMirroringVirtualOrAggregateDefaultPrefersBuiltInMacMic() {
        let virtDefault = AudioInputDescriptor(uid: "imobie-virt", name: "iMobie Speaker", isDefault: true, isVirtual: true)
        let orderedVirt = AudioInputPolicy.orderedCandidates(
            devices: [virtDefault, aggregateMirror, builtIn],
            preferredUID: ""
        )
        XCTAssertEqual(orderedVirt.map(\.uid), ["builtin", "imobie-virt", "imobie-agg"])

        let aggDefault = AudioInputDescriptor(uid: "imobie-agg", name: "iMobie Aggregate Device", isDefault: true, isAggregate: true)
        let orderedAgg = AudioInputPolicy.orderedCandidates(
            devices: [virtualMirror, aggDefault, builtIn],
            preferredUID: ""
        )
        XCTAssertEqual(orderedAgg.map(\.uid), ["builtin", "imobie-agg", "imobie-virt"])
    }

    func testPhysicalExternalDefaultIsTriedFirstWithBuiltInFallback() {
        let usbDefault = AudioInputDescriptor(uid: "usb-yeti", name: "Blue Yeti", isDefault: true)
        let ordered = AudioInputPolicy.orderedCandidates(
            devices: [virtualMirror, builtIn, usbDefault],
            preferredUID: ""
        )
        XCTAssertEqual(ordered.map(\.uid), ["usb-yeti", "builtin", "imobie-virt"])
    }

    func testPinnedDeviceAlwaysHonoredFirstWithBuiltInFallback() {
        // Even if the user explicitly pins a virtual device (e.g., Krisp), honor it first.
        let ordered = AudioInputPolicy.orderedCandidates(
            devices: [builtIn, usbMic, virtualMirror],
            preferredUID: "imobie-virt"
        )
        XCTAssertEqual(ordered.map(\.uid), ["imobie-virt", "builtin", "usb-yeti"])
    }

    func testDesktopMacWithoutBuiltInMicUsesVirtualDefaultCleanly() {
        let virtDefault = AudioInputDescriptor(uid: "krisp", name: "Krisp Microphone", isDefault: true, isVirtual: true)
        let ordered = AudioInputPolicy.orderedCandidates(devices: [virtDefault], preferredUID: "")
        XCTAssertEqual(ordered.map(\.uid), ["krisp"])
    }

    func testDeadDevicesAreSkippedInFavorOfAliveFallback() {
        let deadUSB = AudioInputDescriptor(uid: "usb-dead", name: "Unplugged USB", isDefault: true, isAlive: false)
        let ordered = AudioInputPolicy.orderedCandidates(devices: [deadUSB, builtIn], preferredUID: "")
        XCTAssertEqual(ordered.map(\.uid), ["builtin"])
    }

    func testMidSessionDefaultChangeIgnoresVirtualMirroringHijack() {
        // Starting screen mirroring mid-sentence must NOT kick capture off built-in mic.
        XCTAssertFalse(AudioInputPolicy.shouldFollowDefaultInputChange(
            current: builtIn, newDefault: virtualMirror, preferredUID: ""
        ))
        XCTAssertFalse(AudioInputPolicy.shouldFollowDefaultInputChange(
            current: builtIn, newDefault: aggregateMirror, preferredUID: ""
        ))
        // Plugging in a real USB mic while unpinned DOES follow.
        XCTAssertTrue(AudioInputPolicy.shouldFollowDefaultInputChange(
            current: builtIn, newDefault: usbMic, preferredUID: ""
        ))
        // When pinned to a specific mic, ignore default input changes.
        XCTAssertFalse(AudioInputPolicy.shouldFollowDefaultInputChange(
            current: builtIn, newDefault: usbMic, preferredUID: "builtin"
        ))
    }
}
