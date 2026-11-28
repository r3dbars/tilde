import Foundation
import Testing
@testable import TildeCore

@Suite("Inline suggestion state")
struct InlineSuggestionStateTests {
    @Test("Stale client, bundle, context, and range tickets cannot present")
    func stalePresentationIsRejected() {
        let expected = ticket()
        let staleTickets = [
            ticket(client: "other"),
            ticket(bundle: "other.app"),
            ticket(context: "different"),
            ticket(location: 8),
            ticket(length: 2),
        ]

        for stale in staleTickets {
            var state = InlineSuggestionState()
            #expect(state.reduce(.awaitSuggestion(expected)).isEmpty)
            #expect(state.reduce(.present(" world", stale)).isEmpty)
            #expect(!state.isVisible)
        }
    }

    @Test("A streamed update may extend only the same live ticket")
    func streamedUpdateRequiresCurrentTicket() {
        let current = ticket(request: 4)
        let stale = ticket(request: 3)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))

        #expect(state.reduce(.update(" world", stale)).isEmpty)
        #expect(!state.isVisible)
        #expect(state.reduce(.update(" world", current)) == [
            .shown, .show(" world"),
        ])
        #expect(state.reduce(.update(" world again", current)) == [
            .show(" world again"),
        ])
        #expect(state.reduce(.update(" world", current)).isEmpty)
        #expect(state.reduce(.update(" rewritten", current)).isEmpty)
        #expect(state.reduce(.update(" world again", current)).isEmpty)
        #expect(state.visibleText == " world again")
    }

    /// Mid-word puts two predictors on one ticket for the first time: the
    /// system dictionary answers immediately and the model answers later,
    /// into the same request. The grow-only rule is what makes that safe —
    /// the writer is already reading the dictionary's suffix, and a model
    /// answer may only ever add to it.
    @Test("A mid-word model answer may extend a visible dictionary ghost, never rewrite it")
    func modelMayOnlyGrowADictionaryGhost() {
        let request = ticket(request: 7)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(request))

        // The dictionary's completion of "writ" lands first.
        #expect(state.reduce(.update("ing", request)) == [.shown, .show("ing")])

        // A model answer that extends it grows the same ghost, with no second
        // impression and no hide/show flicker.
        #expect(state.reduce(.update("ing the report", request)) == [.show("ing the report")])
        #expect(state.visibleText == "ing the report")

        // A model answer that disagrees with what is on screen is dropped:
        // "ten" would have retracted the writer's "ing" and re-marked a
        // different word under their caret.
        #expect(state.reduce(.update("ten a draft", request)).isEmpty)
        #expect(state.reduce(.update("ing", request)).isEmpty)
        #expect(state.visibleText == "ing the report")
    }

    @Test("With no dictionary suffix the mid-word model answer is the first thing shown")
    func modelAnswersAloneWhenTheDictionaryHasNothing() {
        let request = ticket(request: 7)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(request))

        // An empty dictionary suffix leaves the request pending, not resolved.
        #expect(state.reduce(.update("", request)).isEmpty)
        #expect(!state.isVisible)
        #expect(state.pendingTicket == request)

        #expect(state.reduce(.update("ting the report", request)) == [
            .shown, .show("ting the report"),
        ])
        #expect(state.visibleText == "ting the report")
    }

    @Test("A newer request rejects an older result for the same field state")
    func requestOrderRejectsLateResult() {
        let older = ticket(request: 1)
        let newer = ticket(request: 2)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(older))
        _ = state.reduce(.awaitSuggestion(newer))

        #expect(state.reduce(.present(" old", older)).isEmpty)
        #expect(state.reduce(.present(" new", newer)) == [.shown, .show(" new")])
    }

    @Test("Replacement and dismissal clear every older suggestion")
    func replacementAndDismissalClearState() {
        let first = ticket(request: 1)
        // A request for a different field state replaces the visible ghost.
        let second = ticket(context: "hello ", location: 6, request: 2)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(first))
        _ = state.reduce(.present(" first", first))

        #expect(state.reduce(.awaitSuggestion(second)) == [.hide])
        #expect(state.reduce(.present(" late", first)).isEmpty)
        #expect(state.pendingTicket == second)
        #expect(state.reduce(.dismiss).isEmpty)
        #expect(state.pendingTicket == nil)
        #expect(state.reduce(.present(" later", second)).isEmpty)
        #expect(!state.isVisible)
    }

    @Test("Matching type-through inserts and re-marks in one step without scheduling")
    func matchingTypeThroughConsumesOneGrapheme() {
        let current = ticket(context: "caf", location: 3)
        let advanced = current.advancing(with: "é", boundedContext: "caf", utf16Limit: 3_000)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present("é noir", current))

        #expect(state.reduce(.type("é", current: current, advanced: advanced)) == [
            .typeThrough("é", remainder: " noir"),
        ])
        #expect(state.visibleTicket == advanced)
        #expect(state.pendingTicket == nil)
    }

    @Test("Multiple type-through characters keep the visible request valid for Tab")
    func multipleTypeThroughCharactersThenAccept() {
        let original = ticket(context: "h", location: 1, request: 7)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(original))
        _ = state.reduce(.present("ello", original))

        let afterE = original.advancing(with: "e", boundedContext: "h", utf16Limit: 3_000)
        #expect(state.reduce(.type("e", current: original, advanced: afterE)) == [
            .typeThrough("e", remainder: "llo"),
        ])

        // Scheduling revisions may advance while the visible request remains 7.
        let liveAfterE = ticket(context: "he", location: 2, request: 99)
        let matchedAfterE = state.visibleTicket.flatMap {
            $0.matchesFieldState(of: liveAfterE) ? $0 : nil
        }
        let afterL = matchedAfterE?.advancing(
            with: "l",
            boundedContext: "he",
            utf16Limit: 3_000
        )
        #expect(state.reduce(.type("l", current: matchedAfterE, advanced: afterL)) == [
            .typeThrough("l", remainder: "lo"),
        ])

        let liveAfterL = ticket(context: "hel", location: 3, request: 100)
        let matchedForTab = state.visibleTicket.flatMap {
            $0.matchesFieldState(of: liveAfterL) ? $0 : nil
        }
        #expect(state.reduce(.acceptNextWord(
            current: matchedForTab,
            boundedContext: "hel",
            utf16Limit: 3_000
        )) == [.hide, .insert("lo "), .accepted])
    }

    @Test("Divergence hides, inserts, then schedules a new request")
    func divergenceEffectOrder() {
        let current = ticket()
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present(" world", current))

        let advanced = current.advancing(
            with: "!",
            boundedContext: "hello",
            utf16Limit: 3_000
        )
        #expect(state.reduce(.type("!", current: current, advanced: advanced)) == [
            .hide, .insert("!"), .schedule(afterTyping: "!"),
        ])
    }

    @Test("Bounded context rollover uses the live quantized window and keeps type-through valid for Tab")
    func boundedContextRollover() {
        let context = String(repeating: "a", count: 3_000)
        let current = ticket(context: context, location: 3_000, request: 7)
        // The live read past the limit starts on a 250-unit quantum, exactly
        // as `contextBeforeCaret` reads it, not one character later.
        let start = RawContinuationPrompt.stableWindowStart(end: 3_001, limit: 3_000)
        #expect(start == 250)
        let rolledContext = String((context + "b").dropFirst(start))
        let advanced = current.advancing(
            with: "b",
            boundedContext: context,
            utf16Limit: 3_000
        )
        let live = ticket(context: rolledContext, location: 3_001, request: 99)
        #expect(advanced.matchesFieldState(of: live))
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present("bc", current))

        #expect(state.reduce(.type("b", current: current, advanced: advanced)) == [
            .typeThrough("b", remainder: "c"),
        ])
        let matchedForTab = state.visibleTicket.flatMap {
            $0.matchesFieldState(of: live) ? $0 : nil
        }
        #expect(state.reduce(.acceptNextWord(
            current: matchedForTab,
            boundedContext: rolledContext,
            utf16Limit: 3_000
        )) == [.hide, .insert("c "), .accepted])
    }

    @Test("Non-BMP fallback shares the ticket's quantized UTF-16 context window")
    func nonBMPFallbackRollover() {
        var fallback = InlineSuggestionTicket.boundedContext(
            String(repeating: "😀", count: 1_500),
            utf16Limit: 3_000
        )
        let current = ticket(context: fallback, location: 3_000, request: 8)
        let advanced = current.advancing(
            with: "b",
            boundedContext: fallback,
            utf16Limit: 3_000
        )
        // The keyboard's typed fallback advances with the same helper.
        fallback = InlineSuggestionTicket.advancedContext(
            fallback,
            appending: "b",
            selectionLocation: 3_000,
            utf16Limit: 3_000
        )
        #expect((fallback as NSString).length == 2_751)
        let live = ticket(context: fallback, location: 3_001, request: 101)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present("bc", current))

        #expect(state.reduce(.type("b", current: current, advanced: advanced)) == [
            .typeThrough("b", remainder: "c"),
        ])
        let matchedForTab = state.visibleTicket.flatMap {
            $0.matchesFieldState(of: live) ? $0 : nil
        }
        #expect(state.reduce(.acceptNextWord(
            current: matchedForTab,
            boundedContext: fallback,
            utf16Limit: 3_000
        )) == [.hide, .insert("c "), .accepted])
    }

    @Test("Tab advances through a suggestion one word at a time")
    func repeatedTabAcceptsWords() {
        let current = ticket(context: "hello", location: 5, request: 7)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present(" world and beyond", current))

        #expect(state.reduce(.acceptNextWord(
            current: current,
            boundedContext: "hello",
            utf16Limit: 3_000
        )) == [.hide, .insert(" world "), .show("and beyond"), .accepted])

        let afterWorld = current.advancing(
            with: " world ",
            boundedContext: "hello",
            utf16Limit: 3_000
        )
        #expect(state.visibleTicket == afterWorld)
        #expect(state.reduce(.acceptNextWord(
            current: afterWorld,
            boundedContext: "hello world ",
            utf16Limit: 3_000
        )) == [.hide, .insert("and "), .show("beyond")])

        let afterAnd = afterWorld.advancing(
            with: "and ",
            boundedContext: "hello world ",
            utf16Limit: 3_000
        )
        #expect(state.reduce(.acceptNextWord(
            current: afterAnd,
            boundedContext: "hello world and ",
            utf16Limit: 3_000
        )) == [.hide, .insert("beyond ")])
        #expect(!state.isVisible)
    }

    @Test("Tab accepts only a current suggestion")
    func acceptanceRequiresCurrentTicket() {
        let current = ticket()
        var stale = InlineSuggestionState()
        _ = stale.reduce(.awaitSuggestion(current))
        _ = stale.reduce(.present(" world", current))
        #expect(stale.reduce(.acceptNextWord(
            current: ticket(location: 99),
            boundedContext: "hello",
            utf16Limit: 3_000
        )) == [.hide])

        var live = InlineSuggestionState()
        _ = live.reduce(.awaitSuggestion(current))
        _ = live.reduce(.present(" world", current))
        #expect(live.reduce(.acceptNextWord(
            current: current,
            boundedContext: "hello",
            utf16Limit: 3_000
        )) == [.hide, .insert(" world "), .accepted])
    }

    @Test("Full accept inserts the whole current suggestion and dismisses it")
    func fullAcceptance() {
        let current = ticket(context: "hello", location: 5, request: 7)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present(" world and beyond", current))

        #expect(state.reduce(.acceptAll(current: current)) == [
            .hide, .insert(" world and beyond"), .accepted,
        ])
        #expect(!state.isVisible)
        #expect(state.visibleTicket == nil)
    }

    @Test("Full accept can move the following separator into the inserted text, like a word accept")
    func fullAcceptAppendsSeparatorWhenAsked() {
        let current = ticket(context: "hello ", location: 6, request: 3)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present("see you tomorrow", current))
        let effects = state.reduce(.acceptAll(current: current, appendsSeparator: true))
        #expect(effects == [.hide, .insert("see you tomorrow "), .accepted])
        #expect(!state.isVisible)

        // A ghost that already ends in whitespace is not doubled.
        var again = InlineSuggestionState()
        _ = again.reduce(.awaitSuggestion(current))
        _ = again.reduce(.present("see you ", current))
        #expect(again.reduce(.acceptAll(current: current, appendsSeparator: true))
            == [.hide, .insert("see you "), .accepted])
    }

    @Test("Full accept rejects a stale suggestion")
    func fullAcceptanceRequiresCurrentTicket() {
        let current = ticket(context: "hello", location: 5, request: 7)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present(" world and beyond", current))

        #expect(state.reduce(.acceptAll(current: ticket(location: 99))) == [.hide])
        #expect(!state.isVisible)
    }

    @Test("Shown counts only fresh presentations; accepted counts only the first accept")
    func presentationCountingSemantics() {
        let current = ticket(context: "hello", location: 5, request: 1)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))

        // A fresh presentation is shown.
        #expect(state.reduce(.present(" world and beyond", current)) == [
            .shown, .show(" world and beyond"),
        ])

        // A matching keystroke consumes a character without re-recording shown.
        let advanced = current.advancing(with: " ", boundedContext: "hello", utf16Limit: 3_000)
        #expect(state.reduce(.type(" ", current: current, advanced: advanced)) == [
            .typeThrough(" ", remainder: "world and beyond"),
        ])

        // The first Tab-walk accept of this presentation is recorded once...
        #expect(state.reduce(.acceptNextWord(
            current: advanced,
            boundedContext: "hello ",
            utf16Limit: 3_000
        )) == [.hide, .insert("world "), .show("and beyond"), .accepted])

        let afterWorld = advanced.advancing(with: "world ", boundedContext: "hello ", utf16Limit: 3_000)
        // ...and a later Tab-walk accept of the same presentation is not.
        #expect(state.reduce(.acceptNextWord(
            current: afterWorld,
            boundedContext: "hello world ",
            utf16Limit: 3_000
        )) == [.hide, .insert("and "), .show("beyond")])

        // A brand-new presentation is a fresh shown, and its first accept
        // records again.
        let next = ticket(context: "hello world and beyond", location: 23, request: 2)
        _ = state.reduce(.awaitSuggestion(next))
        #expect(state.reduce(.present(" next", next)) == [.shown, .show(" next")])
        #expect(state.reduce(.acceptNextWord(
            current: next,
            boundedContext: "hello world and beyond",
            utf16Limit: 3_000
        )) == [.hide, .insert(" next "), .accepted])
    }

    @Test("Typing immediately after a word accept uses the inserted space")
    func fastTypingAfterWordAcceptance() {
        let current = ticket(context: "hello", location: 5, request: 7)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present(" world again", current))

        #expect(state.reduce(.acceptNextWord(
            current: current,
            boundedContext: "hello",
            utf16Limit: 3_000
        )) == [.hide, .insert(" world "), .show("again"), .accepted])

        let afterAccept = current.advancing(
            with: " world ",
            boundedContext: "hello",
            utf16Limit: 3_000
        )
        let afterTyping = afterAccept.advancing(
            with: "a",
            boundedContext: "hello world ",
            utf16Limit: 3_000
        )
        #expect(state.reduce(.type(
            "a",
            current: afterAccept,
            advanced: afterTyping
        )) == [.typeThrough("a", remainder: "gain")])
    }

    @Test("A stale callback cannot dismiss a newer request")
    func targetedDismissPreservesNewerRequest() {
        let old = ticket(request: 1)
        let newer = ticket(context: "hello ", location: 6, request: 2)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(old))
        _ = state.reduce(.present(" world", old))
        _ = state.reduce(.awaitSuggestion(newer))

        #expect(state.reduce(.dismissTicket(old)).isEmpty)
        #expect(state.pendingTicket == newer)
        #expect(!state.isVisible)
    }

    @Test("Quantized advancing matches the live window across a 250 boundary past 3,000 UTF-16")
    func quantizedAdvancingCrossesQuantumBoundary() {
        let limit = 3_000
        // A field of 3,249 characters reads a window starting at 250; the
        // next key moves the caret to 3,250, still in the same quantum, and
        // the one after to 3,251, which moves the start to 500.
        let field = String(repeating: "x", count: 3_249)
        func liveWindow(_ text: String) -> String {
            let end = (text as NSString).length
            let start = RawContinuationPrompt.stableWindowStart(end: end, limit: limit)
            return (text as NSString).substring(from: start)
        }
        var text = field
        var current = ticket(context: liveWindow(text), location: 3_249, request: 3)
        var context = liveWindow(text)
        for key in ["y", "z", "w"] {
            let advanced = current.advancing(with: key, boundedContext: context, utf16Limit: limit)
            text += key
            let live = ticket(context: liveWindow(text), location: (text as NSString).length, request: 9)
            #expect(advanced.matchesFieldState(of: live))
            context = liveWindow(text)
            current = advanced
        }
        #expect(RawContinuationPrompt.stableWindowStart(end: 3_252, limit: limit) == 500)
        // The old plain-suffix window would have drifted from the live read.
        let plain = InlineSuggestionTicket.boundedContext(field + "yz", utf16Limit: limit)
        #expect(plain != liveWindow(field + "yz"))
    }

    @Test("Type-through is case-insensitive for letters and folds curly quotes")
    func tolerantTypeThrough() {
        #expect(TypeThroughMatch.matches(typed: "T", ghost: "t"))
        #expect(TypeThroughMatch.matches(typed: "t", ghost: "T"))
        #expect(TypeThroughMatch.matches(typed: "'", ghost: "\u{2019}"))
        #expect(TypeThroughMatch.matches(typed: "'", ghost: "\u{2018}"))
        #expect(TypeThroughMatch.matches(typed: "\"", ghost: "\u{201C}"))
        #expect(TypeThroughMatch.matches(typed: "\"", ghost: "\u{201D}"))
        #expect(!TypeThroughMatch.matches(typed: "'", ghost: "\u{201D}"))
        #expect(!TypeThroughMatch.matches(typed: "a", ghost: "b"))
        #expect(!TypeThroughMatch.matches(typed: ",", ghost: "."))

        let current = ticket(context: "I ", location: 2, request: 4)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present("don\u{2019}t know", current))
        var live = current
        var context = "I "
        for key in ["D", "o", "n", "'"] {
            let advanced = live.advancing(with: key, boundedContext: context, utf16Limit: 3_000)
            let effects = state.reduce(.type(key, current: live, advanced: advanced))
            // The writer's own character is inserted; the ghost keeps the rest.
            guard case let .typeThrough(inserted, _)? = effects.first else {
                Issue.record("expected a type-through for \(key)")
                return
            }
            #expect(inserted == key)
            live = advanced
            context += key
        }
        #expect(state.visibleText == "t know")
        #expect(state.visibleTicket == live)
    }

    @Test("A typed-through ghost grows only from a rebased frame that extends its remainder")
    func rebasedGrowOnlyUpdateAfterTypeThrough() {
        let original = ticket(context: "see ", location: 4, request: 5)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(original))
        _ = state.reduce(.present("you", original))
        let afterY = original.advancing(with: "Y", boundedContext: "see ", utf16Limit: 3_000)
        #expect(state.reduce(.type("Y", current: original, advanced: afterY)) == [
            .typeThrough("Y", remainder: "ou"),
        ])

        // The stream's later frame still starts with what was typed
        // (tolerantly), so its tail grows the visible remainder.
        let rebased = TypeThroughMatch.rebasedFrame("you soon", consumed: "Y", visibleRemainder: state.visibleText)
        #expect(rebased == "ou soon")
        #expect(state.reduce(.update(rebased ?? "", afterY)) == [.show("ou soon")])
        #expect(state.visibleTicket == afterY)

        // Shorter, repeated, and diverging frames never touch the ghost.
        #expect(TypeThroughMatch.rebasedFrame("you", consumed: "Y", visibleRemainder: "ou soon") == nil)
        #expect(TypeThroughMatch.rebasedFrame("you soon", consumed: "Y", visibleRemainder: "ou soon") == nil)
        #expect(TypeThroughMatch.rebasedFrame("yes indeed", consumed: "Y", visibleRemainder: "ou soon") == nil)
        #expect(TypeThroughMatch.rebasedFrame("we will", consumed: "Y", visibleRemainder: "ou soon") == nil)
        #expect(state.reduce(.update("ou", afterY)).isEmpty)
        #expect(state.reduce(.update("ow then", afterY)).isEmpty)
        #expect(state.visibleText == "ou soon")
    }

    @Test("A pending result may only grow a matching visible ghost; shorter, empty, and diverging results are dropped")
    func pendingResultIsGrowOnlyWhileMatchingGhostVisible() {
        let first = ticket(request: 1)
        let second = ticket(request: 2) // same field state, newer request
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(first))
        _ = state.reduce(.present(" world", first))

        // `.awaitSuggestion` keeps a ghost that still matches the field.
        #expect(state.reduce(.awaitSuggestion(second)).isEmpty)
        #expect(state.isVisible)
        #expect(state.visibleText == " world")
        #expect(state.visibleTicket == first)
        #expect(state.pendingTicket == second)

        #expect(state.reduce(.update("", second)).isEmpty)
        #expect(state.reduce(.update(" wor", second)).isEmpty)
        #expect(state.reduce(.update(" world", second)).isEmpty)
        #expect(state.reduce(.update(" there", second)).isEmpty)
        #expect(state.reduce(.present(" there it is", second)).isEmpty)
        #expect(state.visibleText == " world")
        #expect(state.pendingTicket == second)

        // A longer result that starts with the visible text replaces it
        // without a second impression.
        #expect(state.reduce(.update(" world again", second)) == [.show(" world again")])
        #expect(state.visibleTicket == second)
        #expect(state.pendingTicket == nil)
    }

    @Test("Exhausting a ghost by typing asks for the next words")
    func exhaustionSchedules() {
        let current = ticket(context: "hel", location: 3, request: 2)
        var state = InlineSuggestionState()
        _ = state.reduce(.awaitSuggestion(current))
        _ = state.reduce(.present("lo", current))
        let afterL = current.advancing(with: "l", boundedContext: "hel", utf16Limit: 3_000)
        #expect(state.reduce(.type("l", current: current, advanced: afterL)) == [
            .typeThrough("l", remainder: "o"),
        ])
        let afterO = afterL.advancing(with: "o", boundedContext: "hell", utf16Limit: 3_000)
        #expect(state.reduce(.type("o", current: afterL, advanced: afterO)) == [
            .typeThrough("o", remainder: ""), .schedule(afterTyping: "o"),
        ])
        #expect(!state.isVisible)
    }

    @Test("Type-through settle verdict: settled, still settling, drifted")
    func typeThroughSettleVerdict() {
        let t0 = ticket(context: "hel", location: 3, request: 1)
        let t1 = t0.advancing(with: "l", boundedContext: "hel", utf16Limit: 3_000)
        let t2 = t1.advancing(with: "o", boundedContext: "hell", utf16Limit: 3_000)
        // Live reads carry the current schedule revision; only field state counts.
        let liveT2 = ticket(context: "hello", location: 5, request: 40)
        let liveT0 = ticket(context: "hel", location: 3, request: 40)
        let autocorrected = ticket(context: "hellp", location: 5, request: 40)

        #expect(TypeThroughFieldChain.settleVerdict(live: liveT2, expected: t2, earlierExpected: [t0, t1]) == .settled)
        #expect(TypeThroughFieldChain.settleVerdict(live: liveT0, expected: t2, earlierExpected: [t0, t1]) == .stillSettling)
        #expect(TypeThroughFieldChain.settleVerdict(live: autocorrected, expected: t2, earlierExpected: [t0, t1]) == .drifted)
        #expect(TypeThroughFieldChain.settleVerdict(live: liveT0, expected: t2, earlierExpected: []) == .drifted)

        var chain = TypeThroughFieldChain()
        chain.reset(.init(ticket: t0, context: "hel"))
        chain.append(.init(ticket: t1, context: "hell"))
        chain.append(.init(ticket: t2, context: "hello"))
        // A host still showing "hel" keeps the ghost and advances from the
        // stored expected context, not the stale live one, when settling is
        // tolerated (Chromium/Electron hosts).
        let settling = chain.resolve(live: liveT0, liveContext: "hel", visible: t2, toleratesSettling: true)
        #expect(settling.verdict == .stillSettling)
        #expect(settling.entry?.context == "hello")
        #expect(chain.containsFieldState(matching: liveT0))
        #expect(chain.containsFieldState(matching: liveT2))
        #expect(!chain.containsFieldState(matching: autocorrected))
        #expect(chain.resolve(live: autocorrected, liveContext: "hellp", visible: t2, toleratesSettling: true).entry == nil)
        #expect(chain.resolve(live: liveT2, liveContext: "hello", visible: t2, toleratesSettling: true).verdict == .settled)

        // Native hosts (`toleratesSettling: false`) require an exact match:
        // reverting to an earlier chain state is drift, not settling.
        let nativeEarlier = chain.resolve(live: liveT0, liveContext: "hel", visible: t2, toleratesSettling: false)
        #expect(nativeEarlier.verdict == .drifted)
        #expect(nativeEarlier.entry == nil)
        let nativeExact = chain.resolve(live: liveT2, liveContext: "hello", visible: t2, toleratesSettling: false)
        #expect(nativeExact.verdict == .settled)
        #expect(nativeExact.entry?.context == "hello")

        // At most three expected states are kept.
        let t3 = t2.advancing(with: " ", boundedContext: "hello", utf16Limit: 3_000)
        chain.append(.init(ticket: t3, context: "hello "))
        #expect(chain.entries.count == TypeThroughFieldChain.capacity)
        #expect(chain.resolve(live: liveT0, liveContext: "hel", visible: t3, toleratesSettling: true).entry == nil)

        // A chain that does not describe the visible ghost accepts only an
        // exact live match.
        #expect(chain.resolve(live: liveT0, liveContext: "hel", visible: t0, toleratesSettling: true).verdict == .settled)
        #expect(chain.resolve(live: liveT2, liveContext: "hello", visible: t0, toleratesSettling: true).entry == nil)
    }

    @Test("Only a first-character mismatch counts as typed past")
    func closeReasonsAreHonest() {
        #expect(GhostCloseReason.afterTypedKey(fieldMatched: true, firstCharacterMatched: false) == .firstCharMismatch)
        #expect(GhostCloseReason.afterTypedKey(fieldMatched: false, firstCharacterMatched: false) == .fieldDrift)
        #expect(GhostCloseReason.afterTypedKey(fieldMatched: false, firstCharacterMatched: true) == .fieldDrift)
        #expect(GhostCloseReason.afterTypedKey(fieldMatched: true, firstCharacterMatched: true) == .exhausted)
        #expect(GhostCloseReason.allCases.filter(\.countsAsTypedPast) == [.firstCharMismatch])
        #expect(Set(GhostCloseReason.allCases.map(\.rawValue)) == [
            "first-char-mismatch", "field-drift", "exhausted", "delete", "nav-key", "click",
            "commit-composition", "focus-lost", "replaced", "escape", "accepted",
        ])
    }

    private func ticket(
        client: String = "client-1",
        bundle: String = "com.example.editor",
        context: String = "hello",
        location: Int = 5,
        length: Int = 0,
        request: Int = 0
    ) -> InlineSuggestionTicket {
        InlineSuggestionTicket(
            clientIdentifier: client,
            bundleIdentifier: bundle,
            contextFingerprint: InlineSuggestionTicket.fingerprint(context),
            selectionLocation: location,
            selectionLength: length,
            requestIdentifier: request
        )
    }
}
