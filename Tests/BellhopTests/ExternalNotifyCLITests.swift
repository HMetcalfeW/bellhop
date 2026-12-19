import BellhopSupport
import Darwin
import Foundation
import Testing

@Suite struct ExternalNotifyCLITests {
    private let fixedNow: Int64 = 1_766_000_000
    private let fixedUUID = UUID(uuidString: "12345678-9ABC-4DEF-8012-3456789ABCDE")!

    private func parse(
        _ args: [String],
        nowUnix: Int64? = nil,
        maxFrameBytes: Int = ExternalWire.maxFrameBytes
    ) -> Result<ExternalNotifyCLI.ParseOutcome, ExternalNotifyCLI.ValidationError> {
        ExternalNotifyCLI.parse(
            args,
            nowUnix: nowUnix ?? fixedNow,
            makeUUID: { fixedUUID },
            maxFrameBytes: maxFrameBytes
        )
    }

    private func expectSend(
        _ args: [String],
        nowUnix: Int64? = nil,
        maxFrameBytes: Int = ExternalWire.maxFrameBytes
    ) throws -> ExternalNotifyCLI.Command {
        let outcome = try parse(args, nowUnix: nowUnix, maxFrameBytes: maxFrameBytes).get()
        guard case .send(let command) = outcome else {
            Issue.record("Expected .send outcome for \(args)")
            throw ExternalNotifyCLI.ValidationError("unexpected .help")
        }
        return command
    }

    private func expectFailure(
        _ args: [String],
        containing fragment: String? = nil,
        nowUnix: Int64? = nil,
        maxFrameBytes: Int = ExternalWire.maxFrameBytes
    ) {
        switch parse(args, nowUnix: nowUnix, maxFrameBytes: maxFrameBytes) {
        case .success(let outcome):
            Issue.record("Expected failure for \(args), got \(outcome)")
        case .failure(let error):
            #expect(!error.message.isEmpty)
            if let fragment {
                #expect(
                    error.message.contains(fragment),
                    "Expected error '\(error.message)' to contain '\(fragment)'"
                )
            }
        }
    }

    // MARK: - Help & Documentation

    @Test func helpFlagsReturnHelpAndDocumentSnapshotSemanticsAndReservedSource() throws {
        #expect(try parse(["--help"]).get() == .help)
        #expect(try parse(["-h"]).get() == .help)

        let usage = ExternalNotifyCLI.usageText
        #expect(usage.contains("doorman"))
        #expect(usage.contains("reserved"))
        #expect(usage.contains("level-triggered"))
        #expect(usage.contains("1 notice"))
        #expect(usage.contains("--clear"))
        #expect(usage.contains("notices: []"))
        #expect(usage.contains("124"))
    }

    @Test func helpFlagsRejectValuesAndCombinationsWhileTitleCanHoldHelpStrings() throws {
        expectFailure(["--help=1"], containing: "does not take a value")
        expectFailure(["-h=1"], containing: "does not take a value")
        expectFailure(["--source", "my_tool", "--help"])
        expectFailure(["--help", "--clear"])

        let dashH = try expectSend(["--source", "my_tool", "--id", "n1", "--kind", "info", "--title", "-h"])
        let longHelp = try expectSend(["--source", "my_tool", "--id", "n1", "--kind", "info", "--title", "--help"])
        if case .snapshot(_, let noticesA) = dashH.frame,
           case .snapshot(_, let noticesB) = longHelp.frame {
            #expect(noticesA.first?.title == "-h")
            #expect(noticesB.first?.title == "--help")
        } else {
            Issue.record("Expected snapshot frames")
        }
    }

    // MARK: - Defaults & Happy Paths

    @Test func minimalNoticeUsesDefaultsAndRoundTripsThroughExternalWire() throws {
        let command = try expectSend([
            "--source", "ci_script",
            "--id", "build:42",
            "--kind", "ci_failed",
            "--title", "Build failed",
        ])

        #expect(command.timeoutSeconds == 2)
        #expect(command.encodedFrame.count <= ExternalWire.maxFrameBytes)
        let wireText = try #require(String(bytes: command.encodedFrame, encoding: .utf8))
        #expect(!wireText.contains(#"\/"#))

        let expectedNotice = ExternalNotice(
            id: "build:42",
            eventID: "cli:12345678-9abc-4def-8012-3456789abcde",
            kind: .ciFailed,
            urgency: .error,
            title: "Build failed",
            detail: "",
            worktree: "",
            url: "",
            expiresAtUnix: fixedNow + 3600,
            reconcile: false
        )
        #expect(command.frame == .snapshot(source: "ci_script", notices: [expectedNotice]))

        let decoded = try ExternalWire.decodeFrame(command.encodedFrame, effectiveNowUnix: fixedNow)
        #expect(decoded == command.frame)
    }

    @Test func fullNoticeSupportsAllFlagsAndInlineEqualsValues() throws {
        let command = try expectSend([
            "--source=my-script_1",
            "--id=gh:repo:1:pr:42",
            "--kind=info",
            "--urgency=attention",
            "--title=PR #42 key=value",
            "--detail=Checks passed: 4/4",
            "--event-id=custom:evt_1-2.3",
            "--ttl=120",
            "--worktree=/work/app",
            "--url=https://github.com/owner/repo/pull/42",
            "--reconcile",
            "--timeout=15",
        ])

        #expect(command.timeoutSeconds == 15)
        let expectedNotice = ExternalNotice(
            id: "gh:repo:1:pr:42",
            eventID: "custom:evt_1-2.3",
            kind: .info,
            urgency: .attention,
            title: "PR #42 key=value",
            detail: "Checks passed: 4/4",
            worktree: "/work/app",
            url: "https://github.com/owner/repo/pull/42",
            expiresAtUnix: fixedNow + 120,
            reconcile: true
        )
        #expect(command.frame == .snapshot(source: "my-script_1", notices: [expectedNotice]))
        let decoded = try ExternalWire.decodeFrame(command.encodedFrame, effectiveNowUnix: fixedNow)
        #expect(decoded == command.frame)

        let rawJSON = try #require(String(bytes: command.encodedFrame, encoding: .utf8))
        #expect(!rawJSON.contains(#"\/"#))
        #expect(rawJSON.contains(#""reconcile":true"#))
    }

    @Test func clearProducesEmptyNoticesSnapshotAndAcceptsTimeout() throws {
        let defaultTimeout = try expectSend(["--source", "local_tool", "--clear"])
        #expect(defaultTimeout.timeoutSeconds == 2)
        #expect(defaultTimeout.frame == .snapshot(source: "local_tool", notices: []))
        #expect(try ExternalWire.decodeFrame(defaultTimeout.encodedFrame, effectiveNowUnix: fixedNow) == defaultTimeout.frame)

        let customTimeout = try expectSend(["--clear", "--source", "local_tool", "--timeout", "30"])
        #expect(customTimeout.timeoutSeconds == 30)
        #expect(customTimeout.frame == .snapshot(source: "local_tool", notices: []))
    }

    @Test func clearRejectsEveryNoticeFlag() {
        let conflictingCases: [[String]] = [
            ["--source", "s", "--clear", "--id", "n1"],
            ["--source", "s", "--clear", "--kind", "info"],
            ["--source", "s", "--clear", "--urgency", "done"],
            ["--source", "s", "--clear", "--title", "hello"],
            ["--source", "s", "--clear", "--detail", "details"],
            ["--source", "s", "--clear", "--event-id", "e1"],
            ["--source", "s", "--clear", "--ttl", "600"],
            ["--source", "s", "--clear", "--worktree", "/tmp"],
            ["--source", "s", "--clear", "--url", "https://github.com/owner/repo/pull/1"],
            ["--source", "s", "--clear", "--reconcile"],
        ]
        for args in conflictingCases {
            expectFailure(args, containing: "--clear cannot be combined")
        }
    }

    // MARK: - Source Validation & Reserved Source

    @Test func rejectsReservedSourceDoormanAndInvalidSources() throws {
        expectFailure(["--source", "doorman", "--clear"], containing: "reserved")
        expectFailure(
            ["--source", "doorman", "--id", "n1", "--kind", "info", "--title", "hi"],
            containing: "reserved"
        )

        // Exact match only: prefixed/suffixed names stay valid.
        _ = try expectSend(["--source", "doorman2", "--clear"])
        _ = try expectSend(["--source", "my-doorman", "--clear"])

        // Boundary lengths 1 and 24 accepted; 0 and 25 rejected.
        _ = try expectSend(["--source", "a", "--clear"])
        _ = try expectSend(["--source", String(repeating: "a", count: ExternalWire.maxSourceLength), "--clear"])
        expectFailure(["--source", "", "--clear"], containing: "--source")
        expectFailure(
            ["--source", String(repeating: "a", count: ExternalWire.maxSourceLength + 1), "--clear"],
            containing: "--source"
        )

        // Disallowed characters in source.
        for bad in ["MyTool", "my.tool", "my tool", "my/tool", "my:tool", "café"] {
            expectFailure(["--source", bad, "--clear"], containing: "--source")
        }
    }

    // MARK: - Timeout & TTL Bounds

    @Test func timeoutValidatesStrictIntegerInOneThroughThirty() throws {
        #expect(try expectSend(["--source", "s", "--clear", "--timeout", "1"]).timeoutSeconds == 1)
        #expect(try expectSend(["--source", "s", "--clear", "--timeout", "30"]).timeoutSeconds == 30)

        for bad in ["0", "31", "-1", "", "abc", "2.0", "+2", " 2", "2 ", "9999999999999999999999", "\u{0662}"] {
            expectFailure(["--source", "s", "--clear", "--timeout", bad], containing: "--timeout")
            expectFailure(
                ["--source", "s", "--id", "n1", "--kind", "info", "--title", "hi", "--timeout", bad],
                containing: "--timeout"
            )
        }
    }

    @Test func ttlValidatesStrictIntegerInSixtyThroughEightySixThousandFourHundred() throws {
        let minTTL = try expectSend(["--source", "s", "--id", "n1", "--kind", "info", "--title", "hi", "--ttl", "60"])
        let maxTTL = try expectSend(["--source", "s", "--id", "n1", "--kind", "info", "--title", "hi", "--ttl", "86400"])
        if case .snapshot(_, let n1) = minTTL.frame, case .snapshot(_, let n2) = maxTTL.frame {
            #expect(n1.first?.expiresAtUnix == fixedNow + 60)
            #expect(n2.first?.expiresAtUnix == fixedNow + 86_400)
        } else {
            Issue.record("Expected snapshot frames")
        }

        for bad in ["59", "86401", "0", "-60", "", "abc", "3600s", "+3600", "3600.0", " 60", "9999999999999999999999"] {
            expectFailure(
                ["--source", "s", "--id", "n1", "--kind", "info", "--title", "hi", "--ttl", bad],
                containing: "--ttl"
            )
        }

        // Non-positive or overflowing nowUnix fails closed.
        expectFailure(
            ["--source", "s", "--id", "n1", "--kind", "info", "--title", "hi"],
            containing: "timestamp",
            nowUnix: 0
        )
        expectFailure(
            ["--source", "s", "--id", "n1", "--kind", "info", "--title", "hi", "--ttl", "60"],
            containing: "overflowed",
            nowUnix: Int64.max - 10
        )
    }

    // MARK: - Kinds, Default Urgencies, and Legal/Illegal Pairs

    @Test func everyExternalNoticeKindHasALegalDefaultUrgencyAndRoundTrips() throws {
        #expect(ExternalNoticeKind.allCases.count == 13)
        for kind in ExternalNoticeKind.allCases {
            let expectedUrgency = ExternalNotifyCLI.defaultUrgency(for: kind)
            #expect(
                ExternalWire.behavior(for: kind, urgency: expectedUrgency) != nil,
                "Default urgency \(expectedUrgency.rawValue) for \(kind.rawValue) must be legal"
            )

            let command = try expectSend([
                "--source", "s",
                "--id", "id:\(kind.rawValue)",
                "--kind", kind.rawValue,
                "--title", "Notice for \(kind.rawValue)",
            ])
            guard case .snapshot(_, let notices) = command.frame, let notice = notices.first else {
                Issue.record("Expected 1-item snapshot for \(kind.rawValue)")
                continue
            }
            #expect(notice.kind == kind)
            #expect(notice.urgency == expectedUrgency)
            #expect(try ExternalWire.decodeFrame(command.encodedFrame, effectiveNowUnix: fixedNow) == command.frame)
        }
    }

    @Test func acceptsAllFifteenLegalPairsAndRejectsAllTwentyFourIllegalPairs() throws {
        let legalSet = Set(ExternalWire.legalPairs.map { "\($0.0.rawValue)/\($0.1.rawValue)" })
        #expect(legalSet.count == 15)

        var acceptedCount = 0
        var rejectedCount = 0
        for kind in ExternalNoticeKind.allCases {
            for urgency in ExternalNoticeUrgency.allCases {
                let args = [
                    "--source", "s",
                    "--id", "n1",
                    "--kind", kind.rawValue,
                    "--urgency", urgency.rawValue,
                    "--title", "hello",
                ]
                let key = "\(kind.rawValue)/\(urgency.rawValue)"
                if legalSet.contains(key) {
                    let command = try expectSend(args)
                    guard case .snapshot(_, let notices) = command.frame, let notice = notices.first else {
                        Issue.record("Expected snapshot for legal pair \(key)")
                        continue
                    }
                    #expect(notice.kind == kind)
                    #expect(notice.urgency == urgency)
                    acceptedCount += 1
                } else {
                    expectFailure(args, containing: "illegal (kind, urgency) pair")
                    rejectedCount += 1
                }
            }
        }
        #expect(acceptedCount == 15)
        #expect(rejectedCount == 24)

        expectFailure(["--source", "s", "--id", "n1", "--kind", "bogus", "--title", "hi"], containing: "--kind")
        expectFailure(
            ["--source", "s", "--id", "n1", "--kind", "info", "--urgency", "urgent", "--title", "hi"],
            containing: "--urgency"
        )
    }

    // MARK: - ID, Event-ID, Title, Detail, Worktree, URL

    @Test func validatesIDAndEventIDGrammarsAndBounds() throws {
        let maxID = String(repeating: "A", count: ExternalWire.maxIDLength)
        _ = try expectSend(["--source", "s", "--id", maxID, "--kind", "info", "--title", "t"])
        _ = try expectSend(["--source", "s", "--id", "a.b_c:d/e#f-1", "--kind", "info", "--title", "t"])

        expectFailure(["--source", "s", "--id", "", "--kind", "info", "--title", "t"], containing: "--id")
        expectFailure(
            ["--source", "s", "--id", String(repeating: "A", count: ExternalWire.maxIDLength + 1), "--kind", "info", "--title", "t"],
            containing: "--id"
        )
        for badID in ["has space", "bad?query", "bad@at", "café"] {
            expectFailure(["--source", "s", "--id", badID, "--kind", "info", "--title", "t"], containing: "--id")
        }

        let maxEventID = String(repeating: "e", count: ExternalWire.maxEventIDLength)
        let customEvent = try expectSend([
            "--source", "s", "--id", "n1", "--event-id", maxEventID, "--kind", "info", "--title", "t",
        ])
        if case .snapshot(_, let notices) = customEvent.frame {
            #expect(notices.first?.eventID == maxEventID)
        } else {
            Issue.record("Expected snapshot")
        }

        // Explicit empty --event-id must fail instead of falling back to UUID.
        expectFailure(
            ["--source", "s", "--id", "n1", "--event-id", "", "--kind", "info", "--title", "t"],
            containing: "--event-id"
        )
        expectFailure(
            ["--source", "s", "--id", "n1", "--event-id", String(repeating: "e", count: ExternalWire.maxEventIDLength + 1), "--kind", "info", "--title", "t"],
            containing: "--event-id"
        )
        for badEventID in ["e/1", "e#1", "e 1", "café"] {
            expectFailure(
                ["--source", "s", "--id", "n1", "--event-id", badEventID, "--kind", "info", "--title", "t"],
                containing: "--event-id"
            )
        }
    }

    @Test func validatesPostSanitizerTitleAndDetailScalarBounds() throws {
        // ANSI escapes are stripped before measuring the 64-scalar cap.
        let coloredMaxTitle = "\u{1B}[31m" + String(repeating: "漢", count: 64) + "\u{1B}[0m"
        let cmd = try expectSend([
            "--source", "s", "--id", "n1", "--kind", "info",
            "--title", coloredMaxTitle,
            "--detail", "Line1\nLine2\t\u{1B}[1mBold\u{1B}[0m",
        ])
        if case .snapshot(_, let notices) = cmd.frame, let notice = notices.first {
            #expect(notice.title == String(repeating: "漢", count: 64))
            #expect(notice.title.unicodeScalars.count == 64)
            #expect(notice.detail == "Line1 Line2 Bold")
        } else {
            Issue.record("Expected snapshot")
        }

        // Empty or post-sanitizer empty titles are rejected.
        for emptyTitle in ["", "\u{1B}[31m\u{1B}[0m", "\u{200B}\u{202E}\u{FE0F}", "\u{0000}\u{0007}"] {
            expectFailure(["--source", "s", "--id", "n1", "--kind", "info", "--title", emptyTitle], containing: "--title")
        }
        // Oversize title (65 scalars, and 33 decomposed e+acute = 66 scalars) is rejected.
        expectFailure(
            ["--source", "s", "--id", "n1", "--kind", "info", "--title", String(repeating: "a", count: 65)],
            containing: "--title"
        )
        expectFailure(
            ["--source", "s", "--id", "n1", "--kind", "info", "--title", String(repeating: "e\u{0301}", count: 33)],
            containing: "--title"
        )
        _ = try expectSend(["--source", "s", "--id", "n1", "--kind", "info", "--title", String(repeating: "e\u{0301}", count: 32)])

        // Detail accepts empty, post-sanitizer empty, and exact 120 scalars; rejects 121 scalars.
        _ = try expectSend(["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--detail", ""])
        let strippedDetail = try expectSend([
            "--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--detail", "\u{200B}\u{202E}",
        ])
        if case .snapshot(_, let notices) = strippedDetail.frame {
            #expect(notices.first?.detail == "")
        }
        _ = try expectSend([
            "--source", "s", "--id", "n1", "--kind", "info", "--title", "t",
            "--detail", String(repeating: "d", count: 120),
        ])
        expectFailure(
            ["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--detail", String(repeating: "d", count: 121)],
            containing: "--detail"
        )
    }

    @Test func validatesWorktreeAndGitHubURL() throws {
        // Valid worktrees including 1024-byte boundary and multi-byte UTF-8.
        _ = try expectSend(["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--worktree", "/"])
        _ = try expectSend(["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--worktree", "/work/日本語"])
        _ = try expectSend([
            "--source", "s", "--id", "n1", "--kind", "info", "--title", "t",
            "--worktree", "/" + String(repeating: "w", count: ExternalWire.maxWorktreeBytes - 1),
        ])

        // Invalid worktrees: empty, relative, oversize, control chars, U+2028/U+2029.
        let invalidWorktrees = [
            "",
            "relative/path",
            "/" + String(repeating: "w", count: ExternalWire.maxWorktreeBytes),
            "/work/\u{0000}a",
            "/work/line\nbreak",
            "/work/tab\tpath",
            "/work/\u{001F}ctrl",
            "/work/\u{007F}del",
            "/work/\u{0085}nel",
            "/work/sep\u{2028}a",
            "/work/sep\u{2029}a",
        ]
        for bad in invalidWorktrees {
            expectFailure(
                ["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--worktree", bad],
                containing: "--worktree"
            )
        }

        // Valid public GitHub pull and issue URLs.
        _ = try expectSend([
            "--source", "s", "--id", "n1", "--kind", "info", "--title", "t",
            "--url", "https://github.com/owner/repo/pull/42",
        ])
        _ = try expectSend([
            "--source", "s", "--id", "n1", "--kind", "info", "--title", "t",
            "--url", "https://github.com/owner/repo/issues/7",
        ])

        // Invalid URLs.
        let invalidURLs = [
            "",
            "http://github.com/owner/repo/pull/1",
            "https://github.com:443/owner/repo/pull/1",
            "https://user@github.com/owner/repo/pull/1",
            "https://github.com/owner/repo/pull/1?w=1",
            "https://github.com/owner/repo/pull/1#diff",
            "https://github.com/owner/repo/pull/1/",
            "https://github.com/owner/repo/pull/0",
            "https://ghe.example.com/owner/repo/pull/1",
        ]
        for bad in invalidURLs {
            expectFailure(
                ["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--url", bad],
                containing: "--url"
            )
        }
    }

    // MARK: - Parser Hygiene & Frame Byte Cap

    @Test func rejectsMissingRequiredFlagsDuplicatesUnknownFlagsAndPositionals() {
        expectFailure([], containing: "--source")
        expectFailure(["--source", "s"], containing: "--id")
        expectFailure(["--source", "s", "--id", "n1"], containing: "--kind")
        expectFailure(["--source", "s", "--id", "n1", "--kind", "info"], containing: "--title")

        // Unknown flags and positional args.
        expectFailure(["--source", "s", "--clear", "extra"], containing: "unexpected argument")
        expectFailure(["--source", "s", "--clear", "--bogus"], containing: "unknown flag")
        expectFailure(["--source", "s", "--clear", "--bogus=1"], containing: "unknown flag")
        expectFailure(["--source", "s", "--clear", "--"], containing: "unknown flag")

        // Missing value at end of argv.
        expectFailure(["--source"], containing: "missing value for --source")
        expectFailure(["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--detail"], containing: "missing value for --detail")

        // Boolean flags rejecting inline values.
        expectFailure(["--source", "s", "--clear=true"], containing: "does not take a value")
        expectFailure(["--source", "s", "--id", "n1", "--kind", "info", "--title", "t", "--reconcile=1"], containing: "does not take a value")

        // Duplicate flags (both separate and inline forms).
        expectFailure(["--source", "a", "--source", "b", "--clear"], containing: "duplicate flag --source")
        expectFailure(["--source", "a", "--source=b", "--clear"], containing: "duplicate flag --source")
        expectFailure(["--source", "a", "--clear", "--clear"], containing: "duplicate flag --clear")
        expectFailure(["--source", "a", "--clear", "--timeout", "2", "--timeout", "3"], containing: "duplicate flag --timeout")
        expectFailure(
            ["--source", "a", "--id", "1", "--kind", "info", "--title", "t", "--reconcile", "--reconcile"],
            containing: "duplicate flag --reconcile"
        )
    }

    @Test func enforcesEncodedFrameByteCapAtExactBoundary() throws {
        let args = [
            "--source", String(repeating: "s", count: ExternalWire.maxSourceLength),
            "--id", String(repeating: "i", count: ExternalWire.maxIDLength),
            "--event-id", String(repeating: "e", count: ExternalWire.maxEventIDLength),
            "--kind", "info",
            "--urgency", "attention",
            "--title", String(repeating: "漢", count: ExternalWire.maxTitleScalars),
            "--detail", String(repeating: "語", count: ExternalWire.maxDetailScalars),
            "--worktree", "/" + String(repeating: "\\", count: ExternalWire.maxWorktreeBytes - 1),
            "--url", "https://github.com/owner/repo/pull/42",
            "--reconcile",
        ]

        // Maximum legal single notice fits well inside the 16 KiB wire cap and decodes cleanly.
        let full = try expectSend(args)
        #expect(full.encodedFrame.count <= ExternalWire.maxFrameBytes)
        #expect(try ExternalWire.decodeFrame(full.encodedFrame, effectiveNowUnix: fixedNow) == full.frame)

        // Exact cap passes; 1 byte under cap is rejected.
        let exact = try expectSend(args, maxFrameBytes: full.encodedFrame.count)
        #expect(exact.encodedFrame.count == full.encodedFrame.count)
        expectFailure(args, containing: "exceeds", maxFrameBytes: full.encodedFrame.count - 1)
    }

    // MARK: - Socket Exchange Framing & ACK Strictness

    @Test func exchangeWritesFrameHalfClosesAndValidatesAckOverSocketPair() throws {
        let command = try expectSend(["--source", "ci_bot", "--id", "n1", "--kind", "ready_to_merge", "--title", "Ready"])

        func runPair(serverReply: Data) throws -> (received: Data, result: Result<ExternalWireAck, ExternalNotifyCLI.ExchangeFailure>) {
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            var clientFD = pair[0]
            var serverFD = pair[1]
            defer {
                if clientFD >= 0 {
                    close(clientFD)
                    clientFD = -1
                }
                if serverFD >= 0 {
                    close(serverFD)
                    serverFD = -1
                }
            }
            try #require(UnixSocketIO.setCloseOnExec(clientFD))
            try #require(UnixSocketIO.setNoSigPipe(clientFD))
            try #require(UnixSocketIO.setCloseOnExec(serverFD))
            try #require(UnixSocketIO.setNoSigPipe(serverFD))

            let serverDone = DispatchSemaphore(value: 0)
            let ownedServerFD = serverFD
            serverFD = -1
            var received = Data()
            DispatchQueue.global().async {
                defer {
                    close(ownedServerFD)
                    serverDone.signal()
                }
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.read(ownedServerFD, &buf, buf.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    received.append(contentsOf: buf[0..<n])
                }
                var off = 0
                while off < serverReply.count {
                    let n = serverReply.withUnsafeBytes { raw in
                        Darwin.write(ownedServerFD, raw.baseAddress!.advanced(by: off), serverReply.count - off)
                    }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    off += n
                }
            }

            let result = ExternalNotifyCLI.exchange(fd: clientFD, frame: command.encodedFrame)
            close(clientFD)
            clientFD = -1
            serverDone.wait()
            return (received, result)
        }

        // Valid snapshot ACK.
        let ok = try runPair(serverReply: Data(#"{"ok":true,"accepted":1}"#.utf8) + Data([0x0A]))
        #expect(ok.received == command.encodedFrame)
        #expect(ok.result == .success(.snapshotOK(accepted: 1)))

        // Bare ping ACK lacks accepted count required for snapshot replies.
        let pingOK = try runPair(serverReply: Data(#"{"ok":true}"#.utf8) + Data([0x0A]))
        #expect(pingOK.result == .failure(.ackMalformed(.invalidSchema)))

        // Exact 256-byte valid ACK succeeds.
        let maxAck = Data((#"{"ok":true,"accepted":1}"# + String(repeating: " ", count: 231) + "\n").utf8)
        #expect(maxAck.count == ExternalWire.maxAckBytes)
        #expect(try runPair(serverReply: maxAck).result == .success(.snapshotOK(accepted: 1)))

        // 257-byte ACK and buffer-exceeding ACK rejected as oversize without blocking or raising SIGPIPE.
        let oversizeAck = Data((#"{"ok":true,"accepted":1}"# + String(repeating: " ", count: 232) + "\n").utf8)
        #expect(oversizeAck.count == ExternalWire.maxAckBytes + 1)
        #expect(try runPair(serverReply: oversizeAck).result == .failure(.ackOversize))
        let largeOversizeAck = Data((#"{"ok":true,"accepted":1}"# + String(repeating: " ", count: 256 * 1024) + "\n").utf8)
        #expect(try runPair(serverReply: largeOversizeAck).result == .failure(.ackOversize))

        // Server rejection.
        let rejected = try runPair(serverReply: Data(#"{"ok":false,"error":"disabled"}"#.utf8) + Data([0x0A]))
        #expect(rejected.result == .failure(.rejected(.disabled)))

        // Trailing bytes, missing newline, unknown field, and empty close all fail.
        #expect(try runPair(serverReply: Data("{\"ok\":true,\"accepted\":1}\nextra".utf8)).result == .failure(.ackMalformed(.malformedJSON)))
        #expect(try runPair(serverReply: Data("{\"ok\":true,\"accepted\":1}".utf8)).result == .failure(.ackMalformed(.malformedJSON)))
        #expect(try runPair(serverReply: Data("{\"ok\":true,\"extra\":1}\n".utf8)).result == .failure(.ackMalformed(.unknownField)))
        #expect(try runPair(serverReply: Data()).result == .failure(.ackMalformed(.malformedJSON)))
    }

    @Test func exchangeHandlesPartialWritesEINTRAndErrorPaths() {
        let frame = Data(#"{"kind":"snapshot","notices":[],"schema":"bellhop.external.v1","source":"s"}"#.utf8)
        let ack = Array(#"{"ok":true,"accepted":0}"#.utf8) + [0x0A]

        // 1-byte writes, shutdown, and reads interleaved with EINTR retries.
        var writtenBytes = Data()
        var writeStep = 0
        var shutdownAttempts = 0
        var shutdownHow: Int32?
        var readIndex = 0
        var readStep = 0

        let ok = ExternalNotifyCLI.exchange(
            fd: -1,
            frame: frame,
            writeCall: { _, ptr, count in
                writeStep += 1
                if writeStep % 3 == 1 {
                    errno = EINTR
                    return -1
                }
                let take = min(count, 1)
                writtenBytes.append(ptr.assumingMemoryBound(to: UInt8.self), count: take)
                return take
            },
            shutdownCall: { _, how in
                shutdownAttempts += 1
                shutdownHow = how
                if shutdownAttempts < 3 {
                    errno = EINTR
                    return -1
                }
                return 0
            },
            readCall: { _, ptr, _ in
                readStep += 1
                if readStep % 2 == 1 {
                    errno = EINTR
                    return -1
                }
                if readIndex >= ack.count { return 0 }
                ptr.storeBytes(of: ack[readIndex], as: UInt8.self)
                readIndex += 1
                return 1
            }
        )
        #expect(ok == .success(.snapshotOK(accepted: 0)))
        #expect(writtenBytes == frame)
        #expect(shutdownAttempts == 3)
        #expect(shutdownHow == SHUT_WR)

        // Write failure with no rejection reply falls back to .writeFailed.
        for pipeErrno in [EPIPE, ECONNRESET] {
            let writeErr = ExternalNotifyCLI.exchange(
                fd: -1,
                frame: frame,
                writeCall: { _, _, _ in
                    errno = pipeErrno
                    return -1
                },
                shutdownCall: { _, _ in
                    Issue.record("shutdownCall should not run after write failure")
                    return 0
                },
                readCall: { _, _, _ in 0 }
            )
            #expect(writeErr == .failure(.writeFailed(errno: pipeErrno)))
        }

        // Write EPIPE and ECONNRESET surface an early server rejection ACK, never an early ok:true.
        let earlyReject = Array(#"{"ok":false,"error":"rate_limited"}"#.utf8) + [0x0A]
        for pipeErrno in [EPIPE, ECONNRESET] {
            var rejOnWriteSent = false
            let rejectOnWrite = ExternalNotifyCLI.exchange(
                fd: -1,
                frame: frame,
                writeCall: { _, _, _ in
                    errno = pipeErrno
                    return -1
                },
                shutdownCall: { _, _ in
                    Issue.record("shutdownCall should not run after write failure")
                    return 0
                },
                readCall: { _, ptr, count in
                    if rejOnWriteSent { return 0 }
                    rejOnWriteSent = true
                    let n = min(count, earlyReject.count)
                    ptr.copyMemory(from: earlyReject, byteCount: n)
                    return n
                }
            )
            #expect(rejectOnWrite == .failure(.rejected(.rateLimited)))

            var okOnWriteSent = false
            let okIgnoredOnWriteFailure = ExternalNotifyCLI.exchange(
                fd: -1,
                frame: frame,
                writeCall: { _, _, _ in
                    errno = pipeErrno
                    return -1
                },
                shutdownCall: { _, _ in 0 },
                readCall: { _, ptr, count in
                    if okOnWriteSent { return 0 }
                    okOnWriteSent = true
                    let n = min(count, ack.count)
                    ptr.copyMemory(from: ack, byteCount: n)
                    return n
                }
            )
            #expect(okIgnoredOnWriteFailure == .failure(.writeFailed(errno: pipeErrno)))
        }

        // Non-pipe write failure does not probe readCall.
        var unexpectedRead = false
        let nonPipeWriteErr = ExternalNotifyCLI.exchange(
            fd: -1,
            frame: frame,
            writeCall: { _, _, _ in
                errno = EIO
                return -1
            },
            shutdownCall: { _, _ in 0 },
            readCall: { _, _, _ in
                unexpectedRead = true
                return 0
            }
        )
        #expect(nonPipeWriteErr == .failure(.writeFailed(errno: EIO)))
        #expect(!unexpectedRead)

        // Shutdown ENOTCONN surfaces early server rejection, never early ok:true.
        var rejSent = false
        let rejectOnShutdown = ExternalNotifyCLI.exchange(
            fd: -1,
            frame: frame,
            writeCall: { _, _, count in count },
            shutdownCall: { _, _ in
                errno = ENOTCONN
                return -1
            },
            readCall: { _, ptr, count in
                if rejSent { return 0 }
                rejSent = true
                let n = min(count, earlyReject.count)
                ptr.copyMemory(from: earlyReject, byteCount: n)
                return n
            }
        )
        #expect(rejectOnShutdown == .failure(.rejected(.rateLimited)))

        var okSent = false
        let okIgnoredOnShutdownFailure = ExternalNotifyCLI.exchange(
            fd: -1,
            frame: frame,
            writeCall: { _, _, count in count },
            shutdownCall: { _, _ in
                errno = ENOTCONN
                return -1
            },
            readCall: { _, ptr, count in
                if okSent { return 0 }
                okSent = true
                let n = min(count, ack.count)
                ptr.copyMemory(from: ack, byteCount: n)
                return n
            }
        )
        #expect(okIgnoredOnShutdownFailure == .failure(.shutdownFailed(errno: ENOTCONN)))

        // Read error and failure message formatting.
        let readErr = ExternalNotifyCLI.exchange(
            fd: -1,
            frame: frame,
            writeCall: { _, _, count in count },
            shutdownCall: { _, _ in 0 },
            readCall: { _, _, _ in
                errno = ECONNRESET
                return -1
            }
        )
        #expect(readErr == .failure(.readFailed(errno: ECONNRESET)))
        #expect(ExternalNotifyCLI.ExchangeFailure.writeFailed(errno: EPIPE).message.contains("Broken pipe"))
        #expect(!ExternalNotifyCLI.ExchangeFailure.readFailed(errno: 99_999).message.isEmpty)
        #expect(ExternalNotifyCLI.ExchangeFailure.ackMalformed(.invalidSchema).message.contains("invalid_schema"))
        #expect(ExternalNotifyCLI.ExchangeFailure.rejected(.disabled).message.contains("disabled"))
        #expect(ExternalNotifyCLI.timeoutExitCode == 124)
    }
}
