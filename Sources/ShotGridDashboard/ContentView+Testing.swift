import AppKit
import ImageIO
import SwiftUI
import UserNotifications

/// Test stills, the demo tour and trailer, and profiling: ContentView's test-mode
/// code, kept apart from the window itself (split from App.swift, 2026-10-15).
extension ContentView {
    // MARK: Test mode

    /// SGD_TEST: a still of each screen on demo data, to build/test, then quit.
    func testStills() async {
        guard let wanted = Demo.test else { return }
        let started = Date()
        let domain = Demo.defaultsDomain
        let savedDefaults = Demo.defaults.persistentDomain(forName: domain) ?? [:]
        defer { Demo.defaults.setPersistentDomain(savedDefaults, forName: domain) }
        while store.data == nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return }
        window.setFrame(NSRect(x: -20000, y: -20000, width: 1600, height: 900), display: true)  // off-screen
        store.showDetails = true
        let out = store.root.appendingPathComponent("build/test")
        try? FileManager.default.removeItem(at: out)
        if let toolbar = window.toolbar {
            store.log("test: toolbar items=\(toolbar.items.map { $0.itemIdentifier.rawValue }) visible=\(toolbar.visibleItems?.map { $0.itemIdentifier.rawValue } ?? [])")
        }
        let screens = store.displaySections.map(\.id) + ["inbox"]
        for screen in screens where wanted.isEmpty || wanted.contains(screen) {
            if screen != "inbox", let section = store.displaySections.first(where: { $0.id == screen }) {
                store.selectedRows[screen] = Grouping.rows(for: section, collapsed: [])
                    .first { $0.item != nil }.map { [$0.id] } ?? []
            } else {
                inboxSelection = store.data?.notes.first?.id
            }
            currentList = screen
            try? await Task.sleep(for: .milliseconds(400))  // let the list and thumbnails settle
            do {
                try await WindowStill.save(window, to: out.appendingPathComponent("\(screen).png"))
            } catch {
                store.log("test: \(screen) still failed: \(error.localizedDescription)")
            }
        }
        // Quick Look and the media viewer, on the first Revisions row (demo movies).
        for screen in ["quicklook", "viewer", "compare"] where wanted.isEmpty || wanted.contains(screen) {
            currentList = "revisions"
            if let section = store.displaySections.first(where: { $0.id == "revisions" }),
               let first = Grouping.rows(for: section, collapsed: []).first(where: {
                   $0.item != nil && ($0.item?.linkType == "Asset") == (ProcessInfo.processInfo.environment["SGD_TEST_ASSET"] == "1") }) {
                store.selectedRows["revisions"] = [first.id]
                if screen == "quicklook" { store.quickLook = true } else { store.openMedia(for: first.item!) }
                if screen == "compare" {
                    try? await Task.sleep(for: .milliseconds(1000))
                    store.demoViewerCommand = "compare"
                }
            }
            try? await Task.sleep(for: .milliseconds(1500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("\(screen).png"))
            store.quickLook = false
            store.mediaTarget = nil
            try? await Task.sleep(for: .milliseconds(300))
        }
        // "keys": press Space and → the way the keyboard would, and log whether the
        // list's shortcuts saw them (Quick Look opens, the frame steps).
        if wanted.contains("keys") {
            currentList = "revisions"
            let wantAsset = ProcessInfo.processInfo.environment["SGD_TEST_ASSET"] == "1"
            if let section = store.displaySections.first(where: { $0.id == "revisions" }),
               let first = Grouping.rows(for: section, collapsed: []).first(where: {
                   $0.item != nil && ($0.item?.linkType == "Asset") == wantAsset }) {
                store.selectedRows["revisions"] = [first.id]
            }
            if ProcessInfo.processInfo.environment["SGD_TEST_BARE_WINDOW"] == "1" {
                window.makeFirstResponder(nil)  // the old focus reset, for comparison
            } else {
                window.focusContent()
            }
            try? await Task.sleep(for: .milliseconds(300))
            func press(_ chars: String, _ code: UInt16) {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, characters: chars,
                                                   charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
                else { return }
                // Space goes through the app (its key monitor handles it); arrows to the window.
                if code == 49 { NSApp.sendEvent(event) }
                else if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            }
            if ProcessInfo.processInfo.environment["SGD_TEST_AFTER_VIEWER"] == "1",
               let item = store.selectedItem(in: store.displaySections.first { $0.id == "revisions" }!) {
                // The bug path: full viewer, Back, then Space.
                store.openMedia(for: item)
                try? await Task.sleep(for: .milliseconds(1200))
                store.mediaTarget = nil
                try? await Task.sleep(for: .milliseconds(500))
            }
            press(" ", 49)
            try? await Task.sleep(for: .milliseconds(800))
            let opened = store.quickLook
            store.lastFrameStep = nil
            press(String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)), 124)
            try? await Task.sleep(for: .milliseconds(200))
            store.log("test: keys space→quickLook=\(opened) right→stepped=\(store.lastFrameStep != nil) responder=\(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
            store.quickLook = false
        }
        // "checklist": tick every item of the first Revisions row's notes.
        if wanted.contains("checklist"),
           let section = store.displaySections.first(where: { $0.id == "revisions" }),
           let first = Grouping.rows(for: section, collapsed: []).first(where: { $0.item != nil }), let item = first.item {
            currentList = "revisions"
            store.selectedRows["revisions"] = [first.id]
            for note in item.notes ?? [] {
                store.makeChecklist(for: note)
                for index in store.checklists[note.id]?.items.indices ?? 0..<0 { store.toggle(index, in: note) }
            }
            try? await Task.sleep(for: .milliseconds(500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("checklist.png"))
            store.log("test: checklist step=\(store.shownStep(for: item)?.text ?? "-")")
        }
        // "override": mark sh0130's missing cache published as its untagged one.
        if wanted.contains("override"),
           let section = store.displaySections.first(where: { $0.items.contains { ($0.title ?? "").contains("sh0130") } }),
           let item = section.items.first(where: { ($0.title ?? "").contains("sh0130") }),
           let missing = item.nextStep?.checklist?.first(where: { $0.kind == "cache" && $0.state == "missing" }),
           let extra = item.nextStep?.checklist?.first(where: { $0.kind == "cache" && $0.state == "extra" }) {
            currentList = section.id
            store.selectedRows[section.id] = Grouping.rows(for: section, collapsed: [])
                .first { $0.item?.id == item.id }.map { [$0.id] } ?? []
            store.markDone(item, missing, publishedAs: extra.label)
            try? await Task.sleep(for: .milliseconds(500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("override.png"))
            let step = store.shownStep(for: item)
            let lines: [String] = (step?.checklist ?? []).map { line in "\(line.label):\(line.state):\(line.detail ?? "")" }
            store.log("test: override step=\(step?.text ?? "-") detail=\(step?.detail ?? "-") lines=\(lines.joined(separator: "; "))")
        }
        // "suggest": sh0130's checks open, logging any "Published as …?" suggestion.
        if wanted.contains("suggest"),
           let section = store.displaySections.first(where: { $0.items.contains { ($0.title ?? "").contains("sh0130") } }),
           let item = section.items.first(where: { ($0.title ?? "").contains("sh0130") }) {
            currentList = section.id
            store.selectedRows[section.id] = Grouping.rows(for: section, collapsed: [])
                .first { $0.item?.id == item.id }.map { [$0.id] } ?? []
            Demo.defaults.set(true, forKey: "progressExpanded")
            try? await Task.sleep(for: .milliseconds(500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("suggest.png"))
            let lines = store.shownStep(for: item)?.checklist ?? []
            let found = lines.compactMap { line in line.likelyPublishedAs(in: lines).map { "\(line.label)→\($0)" } }
            store.log("test: suggest \(found.isEmpty ? "none" : found.joined(separator: ", "))")
        }
        // "run": sh0130's Run Shot checklist; ▶ on Open, then ▶ on Save++, then the
        // playblast question and Build Scene's (still in the code behind build_choices).
        if wanted.contains("run"),
           let section = store.displaySections.first(where: { $0.items.contains { ($0.title ?? "").contains("sh0130") } }),
           let item = section.items.first(where: { ($0.title ?? "").contains("sh0130") }) {
            currentList = section.id
            store.selectedRows[section.id] = Grouping.rows(for: section, collapsed: [])
                .first { $0.item?.id == item.id }.map { [$0.id] } ?? []
            Demo.defaults.set("caches", forKey: DetailsTab.key)  // the Run tab
            await store.readChecklist(item, connection: "studio")
            try? await Task.sleep(for: .milliseconds(500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("run.png"))
            func states() -> String {
                (ShotRun.display(store.shotChecklists[item.id], store.shotRuns[item.id])?.steps ?? [])
                    .map { "\($0.id):\($0.state)" }.joined(separator: " ")
            }
            await store.startRun(item, connection: "studio", until: "open")  // Open's ▶
            try? await Task.sleep(for: .milliseconds(300))
            store.log("test: run to open: " + states())
            await store.startRun(item, connection: "studio", until: "save")  // Save++'s ▶
            try? await Task.sleep(for: .milliseconds(300))
            try? await WindowStill.save(window, to: out.appendingPathComponent("run-step.png"))
            store.log("test: run to save: " + states())
            await store.startRun(item, connection: "studio", until: "publish")
            try? await Task.sleep(for: .milliseconds(250))
            try? await WindowStill.save(window, to: out.appendingPathComponent("run-going.png"))  // the status line's step
            try? await Task.sleep(for: .milliseconds(950))  // the playblast and caches, then the publish question
            // The question shows under the card now (no sheet): the window is the still.
            try? await WindowStill.save(window, to: out.appendingPathComponent("run-question.png"))
            await store.cancelRun(item, connection: "studio")
            try? await Task.sleep(for: .milliseconds(300))
            // Build Scene's flavour question: four long answers, each must read in full.
            store.shotRuns[item.id]?.state = "waiting"
            store.shotRuns[item.id]?.question = .init(id: "q-flavour", step: "open", kind: "build_flavour",
                text: "Which Build Scene makes the first fx scene for sh0130?",
                choices: ["hdas + parameters", "latest hdas + parameters", "caches", "latest caches"]
                    .map { .init(value: $0, label: "Build Scene: \($0)") } + [.init(value: "cancel", label: "Stop the Run", role: "cancel")])
            try? await Task.sleep(for: .milliseconds(1000))
            try? await WindowStill.save(window, to: out.appendingPathComponent("run-flavour.png"))
            store.shotRuns[item.id]?.question = nil
            // A step that failed: the card says where, the step says what Houdini said.
            if let save = store.shotRuns[item.id]?.steps.firstIndex(where: { $0.id == "save" }) {
                store.shotRuns[item.id]?.state = "failed"
                store.shotRuns[item.id]?.steps[save].state = "failed"
                store.shotRuns[item.id]?.steps[save].detail = "Save failed: the v013 file is locked by another session"
                try? await Task.sleep(for: .milliseconds(500))
                try? await WindowStill.save(window, to: out.appendingPathComponent("run-failed.png"))
            }
            store.shotRuns[item.id]?.state = "cancelled"
            store.log("test: run steps=" + (store.shotRuns[item.id]?.steps ?? []).map { "\($0.id):\($0.state)" }.joined(separator: " ")
                      + " state=\(store.shotRuns[item.id]?.state ?? "-")")
        }
        // "review": the shot with a made-up unsubmitted playblast; Open in slimRV marks it seen.
        if wanted.contains("review"), await {  // the demo playblast loads just after the data
               for _ in 0..<30 where store.workPlayblasts.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
               return true }(),
           let section = store.displaySections.first(where: { $0.id == "ready" }),
           let item = section.items.first(where: { store.reviewPlayblastStep($0) != nil }) {
            currentList = "ready"
            store.selectedRows["ready"] = Grouping.rows(for: section, collapsed: [])
                .first { $0.item?.id == item.id }.map { [$0.id] } ?? []
            try? await Task.sleep(for: .milliseconds(500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("review.png"))
            store.log("test: review before=\(store.reviewPlayblastStep(item)?.detail ?? "none")")
            await store.openPlayblast(item, connection: "studio")
            store.log("test: review after=\(store.reviewPlayblastStep(item)?.detail ?? "none")")
        }
        // "revisions": the first Revisions shot's Run tab; a made-up round, then its result.
        if wanted.contains("qcbar") {  // the Approvals list with its QC review bar
            currentList = "approvals"
            try? await Task.sleep(for: .milliseconds(400))
            try? await WindowStill.save(window, to: out.appendingPathComponent("qcbar.png"))
        }
        if wanted.contains("tabshift"),  // Notes then History: the panel mustn't shift sideways
           let section = store.displaySections.first(where: { $0.id == "revisions" }),
           let item = section.items.first(where: { $0.linkType == "Shot" }) {
            currentList = "revisions"
            store.selectedRows["revisions"] = Grouping.rows(for: section, collapsed: [])
                .first { $0.item?.id == item.id }.map { [$0.id] } ?? []
            window.setContentSize(NSSize(width: 1300, height: 520))  // taller content than the panel: a scroller
            for tab in ["notes", "history"] {
                Demo.defaults.set(tab, forKey: DetailsTab.key)
                try? await Task.sleep(for: .milliseconds(600))
                try? await WindowStill.save(window, to: out.appendingPathComponent("tab-\(tab).png"))
            }
            func scrolls(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? [] + v.subviews.flatMap(scrolls) }
            let all = window.contentView.map(scrolls) ?? []
            let wide = all.filter { $0.frame.width > 200 }
            Demo.defaults.set("notes", forKey: DetailsTab.key)
            try? await Task.sleep(for: .milliseconds(500))
            func texts(_ v: NSView) -> [NSTextView] { ((v as? NSTextView).map { [$0] } ?? []) + v.subviews.flatMap(texts) }
            let notes = (window.contentView.map(texts) ?? []).filter { !$0.isEditable && $0.isSelectable && $0.string.count > 10 }
            store.log("test: note texts " + (window.contentView.map(texts) ?? []).filter { !$0.isEditable }.map { "\($0.isSelectable ? "sel" : "nosel"):\($0.string.prefix(18))" }.joined(separator: " | "))
            if let first = notes.first {
                first.setSelectedRange(NSRange(location: 0, length: min(20, first.string.utf16.count)))
                store.log("test: notes selectable \(notes.count) · selected \"\(first.selectedRanges.first.map { (first.string as NSString).substring(with: $0.rangeValue) } ?? "")\" · \(Int(first.frame.width))×\(Int(first.frame.height))")
            } else {
                store.log("test: notes selectable 0")
            }
            store.log("test: tabshift scrollers " + wide.map { "\(Int($0.frame.width))w:\($0.scrollerStyle == .overlay ? "overlay" : "legacy")" }.joined(separator: " "))
        }
        if wanted.contains("assetround"),  // a Claude round on an asset (Run tab, no Run Shot)
           let section = store.displaySections.first(where: { $0.id == "revisions" }),
           let item = section.items.first(where: { $0.linkType == "Asset" }) {
            currentList = "revisions"
            store.selectedRows["revisions"] = Grouping.rows(for: section, collapsed: [])
                .first { $0.item?.id == item.id }.map { [$0.id] } ?? []
            Demo.defaults.set("caches", forKey: DetailsTab.key)
            await store.startRevisionRound(item, feedback: "Warmer core, softer falloff.")
            try? await Task.sleep(for: .milliseconds(1800))
            try? await WindowStill.save(window, to: out.appendingPathComponent("assetround.png"))
            store.log("test: assetround \(store.revisionRounds[item.id]?.last.map { "round \($0.round) \($0.state)" } ?? "none")")
        }
        if wanted.contains("revisions"),
           let section = store.displaySections.first(where: { $0.id == "revisions" }),
           let item = section.items.first(where: { $0.linkType == "Shot" }) {
            currentList = "revisions"
            store.selectedRows["revisions"] = Grouping.rows(for: section, collapsed: [])
                .first { $0.item?.id == item.id }.map { [$0.id] } ?? []
            Demo.defaults.set("caches", forKey: DetailsTab.key)  // the Run tab
            // The field with two screenshots stacked in its corner.
            for name in ["s01_sq010_sh0140", "s01_sq020_sh0240"] {
                store.addRevisionImage(item.id, file: store.root.appendingPathComponent("demo/thumbs/\(name).png"))
            }
            try? await Task.sleep(for: .milliseconds(300))
            try? await WindowStill.save(window, to: out.appendingPathComponent("revisions-composer.png"))
            await store.startRevisionRound(item, feedback: nil)
            try? await Task.sleep(for: .milliseconds(150))
            try? await WindowStill.save(window, to: out.appendingPathComponent(wanted.contains("peek") ? "peek.png" : "revisions-running.png"))
            try? await Task.sleep(for: .milliseconds(1500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("revisions.png"))
            store.log("test: revisions \(store.revisionRounds[item.id]?.last.map { "round \($0.round) \($0.state)" } ?? "none")")
            // A second round, with feedback: the first folds away under "Earlier rounds".
            await store.startRevisionRound(item, feedback: "Push the sparks a bit further and keep the fade.")
            try? await Task.sleep(for: .milliseconds(1500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("revisions-r2.png"))
            // A round whose setup failed: where it stopped, and that nothing changed.
            if let last = store.revisionRounds[item.id]?.indices.last {
                let kept = store.revisionRounds[item.id]![last]
                store.revisionRounds[item.id]?[last].state = "failed"
                store.revisionRounds[item.id]?[last].sceneOut = nil
                store.revisionRounds[item.id]?[last].changes = nil
                store.revisionRounds[item.id]?[last].summary = nil
                store.revisionRounds[item.id]?[last].activity = "Save++ failed: v014 already exists"
                try? await Task.sleep(for: .milliseconds(400))
                try? await WindowStill.save(window, to: out.appendingPathComponent("revisions-failed.png"))
                store.revisionRounds[item.id]?[last] = kept
            }
            store.log("test: revisions r2 \(store.revisionRounds[item.id]?.count ?? 0) rounds")
        }
        // "link": open sgdash://shot/0230 and log what it opened.
        if wanted.contains("link"), let url = URL(string: "sgdash://shot/sh0230") {
            store.open(link: url)
            try? await Task.sleep(for: .milliseconds(600))
            store.log("test: link opened=\(store.mediaTarget?.title ?? "nothing") list=\(currentList)")
            store.mediaTarget = nil
        }
        // "pins": pin the last Ready row and capture the list.
        if wanted.contains("pins"), let last = store.displaySections.first(where: { $0.id == "ready" })?.items.last {
            store.togglePinned(last)
            currentList = "ready"
            try? await Task.sleep(for: .milliseconds(500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("pins.png"))
            store.togglePinned(last)
        }
        // "timeline": the first Revisions row with its timeline open.
        if wanted.contains("timeline"),
           let section = store.displaySections.first(where: { $0.id == "revisions" }),
           let first = Grouping.rows(for: section, collapsed: []).first(where: { $0.item != nil }) {
            currentList = "revisions"
            store.selectedRows["revisions"] = [first.id]
            Demo.defaults.set("history", forKey: DetailsTab.key)
            // Each History view in turn: the timeline, every step's status, the playblasts.
            for (tab, file) in [("timeline", "timeline"), ("steps", "steps"), ("versions", "versions")] {
                Demo.defaults.set(tab, forKey: "historyTab")
                try? await Task.sleep(for: .milliseconds(700))
                try? await WindowStill.save(window, to: out.appendingPathComponent("\(file).png"))
            }
            Demo.defaults.set("timeline", forKey: "historyTab")
        }
        // "switcher": ⌘K with "0" typed.
        if wanted.contains("switcher") {
            store.switcherSeed = "0"
            store.switcherOpen = true
            try? await Task.sleep(for: .milliseconds(600))
            store.log("test: switcher focus=\((window.firstResponder as? NSTextView)?.isEditable == true ? "in the field" : "not in the field (\(window.firstResponder.map { String(describing: type(of: $0)).prefix(30) } ?? "none"))")")
            try? await WindowStill.save(window, to: out.appendingPathComponent("switcher.png"))
            store.switcherOpen = false
        }
        // "done": the Done tab, then a card picked (its lookup in the Details panel).
        if wanted.contains("done") {
            currentList = ListID.done
            try? await Task.sleep(for: .milliseconds(700))
            try? await WindowStill.save(window, to: out.appendingPathComponent("done.png"))
            if let first = store.pastWork.first {
                store.openPast(first)
                try? await Task.sleep(for: .milliseconds(900))
                store.log("test: done lookup=\(store.lookup?.linkName ?? "nothing")")
                try? await WindowStill.save(window, to: out.appendingPathComponent("done-picked.png"))
            }
            // Typed "sq02": the search's suggestions (episodes, then shots).
            currentList = "ready"
            try? await Task.sleep(for: .milliseconds(300))
            store.doneSearchSeed = "sq02"
            currentList = ListID.done
            try? await Task.sleep(for: .milliseconds(700))
            try? await WindowStill.save(window, to: out.appendingPathComponent("done-suggest.png"))
            currentList = "ready"
        }
        // "pastwork": ⌘K empty (recent lookups, then your finished work), then "sh01" typed.
        if wanted.contains("pastwork") {
            store.switcherOpen = true
            try? await Task.sleep(for: .milliseconds(700))
            try? await WindowStill.save(window, to: out.appendingPathComponent("pastwork.png"))
            store.switcherOpen = false
            try? await Task.sleep(for: .milliseconds(400))
            store.switcherSeed = "sh01"
            store.switcherOpen = true
            try? await Task.sleep(for: .milliseconds(700))
            try? await WindowStill.save(window, to: out.appendingPathComponent("pastwork-typed.png"))
            store.switcherOpen = false
        }
        // "lookup": ⌘K on a shot that isn't in your lists (a ShotGrid search on real data),
        // the lookup in the Details panel, then ⌘K empty with it under Recent lookups.
        if wanted.contains("lookup") {
            currentList = "revisions"
            try? await Task.sleep(for: .milliseconds(400))  // the previous screen's switcher fades out first
            store.switcherSeed = "sh90"
            store.switcherOpen = true
            try? await Task.sleep(for: .milliseconds(1200))
            try? await WindowStill.save(window, to: out.appendingPathComponent("lookup-search.png"))
            store.switcherOpen = false
            if let found = Demo.find("sh90", in: store.displaySections).first {
                store.openFound(found)
                try? await Task.sleep(for: .milliseconds(900))
                store.log("test: lookup shown=\(store.lookup?.linkName ?? "nothing") current=\(store.currentItem?.linkName ?? "nothing")")
                try? await WindowStill.save(window, to: out.appendingPathComponent("lookup.png"))
                Demo.defaults.set("history", forKey: DetailsTab.key)
                try? await Task.sleep(for: .milliseconds(900))
                try? await WindowStill.save(window, to: out.appendingPathComponent("lookup-history.png"))
                Demo.defaults.set("notes", forKey: DetailsTab.key)
            }
            store.switcherOpen = true
            try? await Task.sleep(for: .milliseconds(600))
            try? await WindowStill.save(window, to: out.appendingPathComponent("lookup-recent.png"))
            store.switcherOpen = false
            store.closeLookup()
        }
        // "return": switch lists, then Return should open the new list's selected row.
        if wanted.contains("return") {
            for list in ["ready", "approvals"] {
                currentList = list
                if let section = store.displaySections.first(where: { $0.id == list }),
                   let first = Grouping.rows(for: section, collapsed: []).first(where: { $0.item != nil }) {
                    store.selectedRows[list] = [first.id]
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            window.focusContent()
            let expected = store.currentItem?.linkName ?? "?"
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: "\r",
                                            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36),
               !window.performKeyEquivalent(with: event) {
                window.sendEvent(event)
            }
            try? await Task.sleep(for: .milliseconds(400))
            store.log("test: return expected=\(expected) opened=\(store.mediaTarget?.title ?? "nothing")")
            store.mediaTarget = nil
        }
        // "viewerkeys": ↓ in the full viewer moves to the next version.
        if wanted.contains("zoom"),  // the viewer's stage at fit, then zoomed 3× toward the top left
           let section = store.displaySections.first(where: { $0.id == "revisions" }),
           let first = Grouping.rows(for: section, collapsed: []).first(where: { $0.item != nil }), let item = first.item {
            currentList = "revisions"
            store.selectedRows["revisions"] = [first.id]
            store.openMedia(for: item)
            try? await Task.sleep(for: .milliseconds(2500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("zoom-fit.png"))
            store.testViewerZoom = ZoomPan(scale: 3, offset: CGSize(width: 400, height: 200))
            try? await Task.sleep(for: .milliseconds(600))
            try? await WindowStill.save(window, to: out.appendingPathComponent("zoom-3x.png"))
            store.log("test: zoom stills taken")
        }
        if wanted.contains("viewerkeys"),
           let section = store.displaySections.first(where: { $0.id == "revisions" }),
           let first = Grouping.rows(for: section, collapsed: []).first(where: { $0.item != nil }), let item = first.item {
            currentList = "revisions"
            store.selectedRows["revisions"] = [first.id]
            store.openMedia(for: item)
            try? await Task.sleep(for: .milliseconds(1500))
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil,
                                            characters: String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)),
                                            charactersIgnoringModifiers: String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)),
                                            isARepeat: false, keyCode: 125) {
                NSApp.sendEvent(event)
            }
            try? await Task.sleep(for: .milliseconds(500))
            let right = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.shift, .function, .numericPad],
                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                            characters: right, charactersIgnoringModifiers: right, isARepeat: false, keyCode: 124) {
                NSApp.sendEvent(event)  // ⇧→: next category
            }
            try? await Task.sleep(for: .milliseconds(600))
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: "r",
                                            charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15) {
                NSApp.sendEvent(event)  // R: reply at this frame
            }
            try? await Task.sleep(for: .milliseconds(500))
            try? await WindowStill.save(window, to: out.appendingPathComponent("reply.png"))
            store.mediaTarget = nil
        }
        // "slide": a short recording of the category highlight moving, to check it animates.
        if wanted.contains("slide"), #available(macOS 15.0, *) {
            currentList = "ready"
            try? await Task.sleep(for: .milliseconds(400))
            let recorder = WindowRecorder()
            try? await recorder.start(window: window, to: out.appendingPathComponent("slide.mp4"))
            try? await Task.sleep(for: .milliseconds(300))
            currentList = "approvals"
            try? await Task.sleep(for: .milliseconds(900))
            await recorder.stop()
        }
        store.log("test: keyboard with \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing")")
        store.log("test: stills in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        Demo.defaults.setPersistentDomain(savedDefaults, forName: domain)
        exit(0)  // not terminate: an open sheet or dialog could keep a hidden test alive
    }

    // MARK: Demo tour

    /// SGD_DEMO=1 SGD_DEMO_TOUR=1: a captioned walk through every feature on
    /// made-up data, recorded from this window only to build/demo/explainer.mp4.
    func demoTour() async {
        guard Demo.enabled, Demo.tour, !Demo.trailer else { return }
        // The tour changes folds, pins, columns and filters; put the user's own
        // settings back afterwards (a copy is also kept on disk in case of a crash).
        let domain = Demo.defaultsDomain
        let savedDefaults = Demo.defaults.persistentDomain(forName: domain) ?? [:]
        if let plist = try? PropertyListSerialization.data(fromPropertyList: savedDefaults, format: .binary, options: 0) {
            try? plist.write(to: store.root.appendingPathComponent("build/demo/defaults-backup.plist"))
        }
        defer { Demo.defaults.setPersistentDomain(savedDefaults, forName: domain) }
        try? await Task.sleep(for: .seconds(1.5))
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return }
        // 16:9 so the edit can zoom without letterboxing.
        window.setFrame(NSRect(x: 60, y: 60, width: 1600, height: 900), display: true)
        // Key window, so the toolbar and selection colours look active on camera.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        store.showDetails = true
        detailsWidth = 340
        try? await Task.sleep(for: .seconds(1))
        guard #available(macOS 15.0, *) else { return }
        let pointer = DemoPointer()
        pointer.show(over: window)
        let recorder = WindowRecorder()
        let out = store.root.appendingPathComponent("build/demo/raw.mp4")
        do {
            try await recorder.start(window: window, overlay: pointer.window, to: out)
        } catch {
            store.log("demo: recording failed: \(error.localizedDescription)")
        }
        let shots = DemoShotList(window: window)

        func hold(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
        func select(_ list: String, _ name: String) {
            guard let section = store.displaySections.first(where: { $0.id == list }) else { return }
            if let row = Grouping.rows(for: section, collapsed: []).first(where: { $0.item?.linkName == name }) {
                store.selectedRows[list] = [row.id]
            }
        }
        func item(_ list: String, _ name: String) -> Item? {
            store.displaySections.first { $0.id == list }?.items.first { $0.linkName == name }
        }

        currentList = "ready"
        await hold(1.2)
        shots.mark("Everything on your plate", "Your ShotGrid artist page, grouped by when it's due", focus: ["area:list"])
        await hold(2.5)
        await pointer.click("chevron:Last Few Weeks") { store.collapsedGroups["ready"] = ["ready/Last Few Weeks"] }
        await hold(0.8)
        await pointer.click("chevron:Last Few Weeks") { store.collapsedGroups["ready"] = [] }
        await hold(0.6)

        shots.mark("Know the next step", "Every task says what to do, and why",
                   focus: ["row:s01_sq010_sh0100", "row:s01_sq020_sh0220", "row:s01_sq010_sh0110"])
        await pointer.click("row:s01_sq010_sh0110") { select("ready", "s01_sq010_sh0110") }
        await hold(1.6)
        await pointer.click("row:s01_sq020_sh0220") { select("ready", "s01_sq020_sh0220") }
        await hold(2.2)

        shots.mark("Notes that matter", "Revisions with their notes, by department, pinned",
                   focus: ["row:s01_sq010_sh0140", "viewMedia", "notesFilter", "pin:21"])
        await pointer.click("pill:revisions") { currentList = "revisions" }
        await pointer.click("row:s01_sq010_sh0140") { select("revisions", "s01_sq010_sh0140") }
        await hold(1.5)
        await pointer.click("notesFilter", at: 0.5) { Demo.defaults.set("other", forKey: "notesFilter") }
        await hold(1.2)
        await pointer.click("notesFilter", at: 0.17) { Demo.defaults.set("mine", forKey: "notesFilter") }
        await pointer.click("pin:21") {
            if let task = item("revisions", "s01_sq010_sh0140") { store.pinnedNotes[task.id] = 21 }
        }
        await hold(1.8)

        shots.mark("Approvals, checked for you", "Cache publishes and QC status drive the next step",
                   focus: ["row:s01_sq010_sh0120", "row:s01_sq030_sh0320", "viewMedia"])
        await pointer.click("pill:approvals") { currentList = "approvals" }
        await pointer.click("row:s01_sq010_sh0130") { select("approvals", "s01_sq010_sh0130") }
        await hold(2)
        await pointer.click("row:s01_sq020_sh0240") { select("approvals", "s01_sq020_sh0240") }
        await hold(2.2)

        shots.mark("Pending and Inbox", "What's waiting on others, and the notes sent to you",
                   focus: ["pill:inbox", "pill:\(DashboardStore.pendingID)"])
        await pointer.click("pill:\(DashboardStore.pendingID)") { currentList = DashboardStore.pendingID }
        await hold(1.6)
        await pointer.click("pill:inbox") { currentList = ListID.inbox }
        await hold(0.4)
        await pointer.click("inbox:900") { inboxSelection = 900 }
        await hold(2)

        shots.mark("Quick Look", "Press Space to preview and scrub", focus: [])
        await pointer.click("pill:revisions") { currentList = "revisions" }
        await pointer.click("row:s01_sq010_sh0140") { select("revisions", "s01_sq010_sh0140") }
        await pointer.press("Space") { store.quickLook = true }
        await hold(2.8)
        await pointer.press("Space") { store.quickLook = false }

        shots.mark("Review without leaving", "Stream playblasts and QC renders straight from ShotGrid", focus: [])
        await pointer.move(to: "row:s01_sq010_sh0140")
        await pointer.click("row:s01_sq010_sh0140")
        await pointer.click("row:s01_sq010_sh0140") {
            if let task = item("revisions", "s01_sq010_sh0140") { store.openMedia(for: task) }
        }
        await hold(1.5)
        await pointer.click("viewerTracks", at: 0.37) { store.demoViewerCommand = "track:FX" }
        await pointer.press("↓") { store.demoViewerCommand = "next" }
        await hold(1.2)

        shots.mark("Compare side by side", "Animation against QC, on one transport", focus: [])
        await pointer.click("viewerTracks", at: 0.88) { store.demoViewerCommand = "compare" }
        await hold(0.5)
        await pointer.press("Space") { store.demoViewerCommand = "play" }
        await hold(3.2)
        await pointer.press("Esc") { store.mediaTarget = nil }

        shots.mark("Design, for assets", "Flip through every design version and its notes", focus: [])
        await pointer.click("pill:ready") { currentList = "ready" }
        await pointer.click("row:comet_trail_a") { select("ready", "comet_trail_a") }
        await pointer.click("viewMedia") {
            if let asset = item("ready", "comet_trail_a") { store.openMedia(for: asset) }
        }
        await hold(2.8)
        await pointer.press("Esc") { store.mediaTarget = nil }

        shots.mark("Make it yours", "Reorder, resize and hide columns, per list",
                   focus: ["toolbar:viewOptions", "row:s01_sq010_sh0100"])
        await pointer.click("toolbar:viewOptions") {
            var layout = store.gridLayout(for: "ready")
            layout.hidden = ["season", "episode", "wipDue"]
            store.setGridLayout(layout, for: "ready")
        }
        await hold(2.2)
        store.setGridLayout(GridLayout(), for: "ready")
        await pointer.press("⌘R") {}
        await hold(1.5)
        shots.mark("", "", focus: [])
        pointer.hide()
        await hold(0.5)
        try? shots.write(to: store.root.appendingPathComponent("build/demo/shotlist.json"))

        await recorder.stop()
        store.log("demo: recorded \(out.path)")
        Demo.defaults.setPersistentDomain(savedDefaults, forName: domain)
        Demo.defaults.synchronize()
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
    }

    // MARK: Trailer takes

    /// SGD_DEMO=1 SGD_DEMO_TOUR=trailer: one quick take per feature, recorded to
    /// build/trailer/raw.mp4 with a mark at the start of each take
    /// (build/trailer/takes.json); demo/trailer.swift cuts them to music.
    func demoTrailer() async {
        guard Demo.enabled, Demo.trailer else { return }
        let domain = Demo.defaultsDomain
        let savedDefaults = Demo.defaults.persistentDomain(forName: domain) ?? [:]
        if let plist = try? PropertyListSerialization.data(fromPropertyList: savedDefaults, format: .binary, options: 0) {
            try? FileManager.default.createDirectory(at: store.root.appendingPathComponent("build/trailer"), withIntermediateDirectories: true)
            try? plist.write(to: store.root.appendingPathComponent("build/trailer/defaults-backup.plist"))
        }
        defer { Demo.defaults.setPersistentDomain(savedDefaults, forName: domain) }
        Demo.defaults.set("notes", forKey: DetailsTab.key)
        Demo.defaults.set("timeline", forKey: "historyTab")
        Demo.defaults.set("mine", forKey: "notesFilter")
        Demo.defaults.set("", forKey: "timelineHidden")
        try? await Task.sleep(for: .seconds(1.5))
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return }
        window.setFrame(NSRect(x: 60, y: 60, width: 1600, height: 900), display: true)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        store.showDetails = true
        detailsWidth = 380
        try? await Task.sleep(for: .seconds(1))
        guard #available(macOS 15.0, *) else { return }
        let pointer = DemoPointer()
        pointer.show(over: window)
        let recorder = WindowRecorder()
        let out = store.root.appendingPathComponent("build/trailer/raw.mp4")
        do {
            try await recorder.start(window: window, overlay: pointer.window, to: out)
        } catch {
            store.log("trailer: recording failed: \(error.localizedDescription)")
        }
        let takes = DemoShotList(window: window)
        pointer.onAction = { takes.click() }

        func hold(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
        func select(_ list: String, _ name: String) {
            guard let section = store.displaySections.first(where: { $0.id == list }) else { return }
            if let row = Grouping.rows(for: section, collapsed: []).first(where: { $0.item?.linkName == name }) {
                store.selectedRows[list] = [row.id]
            }
        }
        func item(_ list: String, _ name: String) -> Item? {
            store.displaySections.first { $0.id == list }?.items.first { $0.linkName == name }
        }
        func note(_ id: Int, of task: Item?) -> TaskNote? { task?.notes?.first { $0.id == id } }

        currentList = "ready"
        select("ready", "s01_sq010_sh0100")
        await hold(0.8)
        takes.mark("ready", "", focus: ["area:list"])
        await hold(1.0)
        await pointer.click("chevron:Last Few Weeks") { store.collapsedGroups["ready"] = ["ready/Last Few Weeks"] }
        await hold(0.5)
        await pointer.click("chevron:Last Few Weeks") { store.collapsedGroups["ready"] = [] }
        await hold(0.8)

        takes.mark("nextstep", "", focus: ["area:details"])
        await pointer.click("row:s01_sq010_sh0110") { select("ready", "s01_sq010_sh0110") }
        await hold(1.2)
        await pointer.click("row:s01_sq020_sh0220") { select("ready", "s01_sq020_sh0220") }
        await hold(1.5)

        takes.mark("revisions", "", focus: ["pill:inbox", "pill:approvals"])
        await pointer.click("pill:revisions") { currentList = "revisions" }
        await pointer.click("row:s01_sq010_sh0140") { select("revisions", "s01_sq010_sh0140") }
        await hold(1.2)

        takes.mark("notes", "", focus: ["notesFilter", "pin:21"])
        await pointer.click("notesFilter", at: 0.5) { Demo.defaults.set("other", forKey: "notesFilter") }
        await hold(0.9)
        await pointer.click("notesFilter", at: 0.17) { Demo.defaults.set("mine", forKey: "notesFilter") }
        await pointer.click("pin:21") {
            if let task = item("revisions", "s01_sq010_sh0140") { store.pinnedNotes[task.id] = 21 }
        }
        await hold(1.2)

        takes.mark("checklist", "", focus: ["pin:21", "notesFilter"])
        let task140 = item("revisions", "s01_sq010_sh0140")
        if let n = note(21, of: task140) {
            await pointer.click("pin:21") { store.makeChecklist(for: n) }
            await hold(0.7)
            for index in store.checklists[n.id]?.items.indices ?? 0..<0 {
                store.toggle(index, in: n)
                await hold(0.55)
            }
        }
        await hold(1.0)

        takes.mark("timeline", "", focus: ["history"])
        if let n = note(21, of: task140) { store.removeChecklist(for: n) }
        await pointer.click("history") { Demo.defaults.set("history", forKey: DetailsTab.key) }
        await hold(2.2)
        takes.mark("steps", "", focus: ["history"])
        await pointer.click("history", at: 0.5) { Demo.defaults.set("steps", forKey: "historyTab") }
        await hold(2.0)
        takes.mark("versions", "", focus: ["history"])
        await pointer.click("history", at: 0.83) { Demo.defaults.set("versions", forKey: "historyTab") }
        await hold(2.2)
        Demo.defaults.set("notes", forKey: DetailsTab.key)
        Demo.defaults.set("timeline", forKey: "historyTab")

        takes.mark("approvals", "", focus: ["area:details"])
        await pointer.click("pill:approvals") { currentList = "approvals" }
        await pointer.click("row:s01_sq010_sh0130") { select("approvals", "s01_sq010_sh0130") }
        await hold(1.4)
        await pointer.click("row:s01_sq020_sh0240") { select("approvals", "s01_sq020_sh0240") }
        await hold(1.6)

        takes.mark("inbox", "", focus: ["area:list"])
        await pointer.click("pill:inbox") { currentList = ListID.inbox }
        await pointer.click("inbox:900") { inboxSelection = 900 }
        await hold(1.0)
        await pointer.click("inbox:901") { inboxSelection = 901 }
        await hold(1.4)

        takes.mark("quicklook", "", focus: [])
        await pointer.click("pill:revisions") { currentList = "revisions" }
        select("revisions", "s01_sq010_sh0140")
        await pointer.press("Space") { store.quickLook = true }
        await hold(2.6)
        await pointer.press("Space") { store.quickLook = false }

        takes.mark("viewer", "", focus: [])
        await pointer.press("Return") {
            if let task = item("revisions", "s01_sq010_sh0140") { store.openMedia(for: task) }
        }
        await hold(0.8)
        await pointer.click("viewerTracks", at: 0.37) { store.demoViewerCommand = "track:FX" }
        await pointer.press("↓") { store.demoViewerCommand = "next" }
        await hold(0.8)

        takes.mark("compare", "", focus: [])
        await pointer.click("viewerTracks", at: 0.88) { store.demoViewerCommand = "compare" }
        await hold(0.3)
        await pointer.press("Space") { store.demoViewerCommand = "play" }
        await hold(2.8)
        store.mediaTarget = nil
        await hold(0.4)

        takes.mark("design", "", focus: [])
        currentList = "ready"
        select("ready", "comet_trail_a")
        if let asset = item("ready", "comet_trail_a") { store.openMedia(for: asset) }
        await hold(1.2)
        await pointer.press("↓") { store.demoViewerCommand = "next" }
        await hold(0.6)
        await pointer.press("↓") { store.demoViewerCommand = "next" }
        await hold(0.6)
        store.mediaTarget = nil
        await hold(0.4)

        takes.mark("switcher", "", focus: [])
        await pointer.press("⌘K") {
            store.switcherSeed = "sh02"
            store.switcherOpen = true
        }
        await hold(1.6)
        store.switcherOpen = false
        await hold(0.3)

        takes.mark("columns", "", focus: ["toolbar:viewOptions", "row:s01_sq010_sh0100"])
        await pointer.click("toolbar:viewOptions") {
            var layout = store.gridLayout(for: "ready")
            layout.hidden = ["season", "episode", "wipDue"]
            store.setGridLayout(layout, for: "ready")
        }
        await hold(1.4)
        store.setGridLayout(GridLayout(), for: "ready")
        await hold(0.6)

        takes.mark("refresh", "", focus: [])
        await pointer.press("⌘R") {}
        await hold(1.2)
        takes.mark("end", "", focus: [])
        pointer.hide()
        await hold(0.4)
        try? takes.write(to: store.root.appendingPathComponent("build/trailer/takes.json"))

        await recorder.stop()
        store.log("trailer: recorded \(out.path)")
        Demo.defaults.setPersistentDomain(savedDefaults, forName: domain)
        Demo.defaults.synchronize()
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
    }

    // MARK: Hand-off recording (debug)

    /// SGD_RECORD_QUICKLOOK=<shot short name>: records this window while Quick
    /// Look opens on that row twice (cold, then after prefetch), to
    /// build/demo/quicklook.mp4, for checking the filmstrip-to-video hand-off.
    func recordQuickLook(_ name: String) async {
        guard #available(macOS 15.0, *) else { return }
        let domain = Demo.defaultsDomain
        let saved = Demo.defaults.persistentDomain(forName: domain) ?? [:]
        defer { Demo.defaults.setPersistentDomain(saved, forName: domain) }
        try? await Task.sleep(for: .seconds(2))
        await store.refresh(.full)  // current data, not the saved copy
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain }),
              let section = store.displaySections.first(where: { $0.items.contains { $0.shortTitle == name } }),
              let row = Grouping.rows(for: section, collapsed: []).first(where: { $0.item?.shortTitle == name })
        else { store.log("record: no row \(name)"); NSApp.terminate(nil); return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        currentList = section.id
        try? await Task.sleep(for: .seconds(1))
        let recorder = WindowRecorder()
        let out = store.root.appendingPathComponent("build/demo/quicklook.mp4")
        do { try await recorder.start(window: window, to: out) } catch {
            store.log("record: failed \(error.localizedDescription)"); NSApp.terminate(nil); return
        }
        store.log("record: start")
        for pass in ["cold", "warm"] {
            store.selectedRows[section.id] = [row.id]
            if pass == "warm" { try? await Task.sleep(for: .seconds(2.5)) }
            store.log("record: quicklook \(pass)")
            store.quickLook = true
            try? await Task.sleep(for: .seconds(5))
            store.quickLook = false
            try? await Task.sleep(for: .seconds(1))
            store.selectedRows[section.id] = []
            try? await Task.sleep(for: .milliseconds(300))
        }
        await recorder.stop()
        store.log("record: done")
        Demo.defaults.setPersistentDomain(saved, forName: domain)
        NSApp.terminate(nil)
    }

    // MARK: Profiling

    /// SGD_PROFILE=1: scripted list switches and resizes for timing, then quit.
    func profileRun() async {
        if ProcessInfo.processInfo.environment["SGD_RECORD_QUICKLOOK"] != nil {
            await recordQuickLook(ProcessInfo.processInfo.environment["SGD_RECORD_QUICKLOOK"] ?? "")
            return
        }
        guard DashboardStore.profiling else { return }
        try? await Task.sleep(for: .seconds(2))
        let ids = store.displaySections.map(\.id)
        // SGD_PROFILE_TABS=1: each Details tab in turn, every list switched to and its
        // first rows picked. Logs the main thread's CPU time per tab ("profile: cpu"),
        // which a busy Mac doesn't inflate the way wall-clock timings are.
        if ProcessInfo.processInfo.environment["SGD_PROFILE_TABS"] != nil {
            func mainCPU() -> Double {
                var info = thread_basic_info()
                var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
                let thread = pthread_mach_thread_np(pthread_self())
                let result = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                    }
                }
                guard result == KERN_SUCCESS else { return -1 }
                return Double(info.user_time.seconds + info.system_time.seconds)
                    + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
            }
            // Off-screen, like the test stills: nothing shows on your screen.
            NSApp.windows.first { $0.canBecomeMain }?.setFrame(NSRect(x: -20000, y: -20000, width: 1600, height: 900), display: true)
            for tab in ["notes", "caches", "history"] {
                let all = Dictionary(uniqueKeysWithValues: ids.map { ($0, tab) })
                Demo.defaults.set(String(decoding: (try? JSONEncoder().encode(all)) ?? Data(), as: UTF8.self), forKey: "detailsTabs")
                Demo.defaults.set(tab, forKey: DetailsTab.key)
                store.log("profile: tab \(tab)")
                try? await Task.sleep(for: .milliseconds(800))
                let cpuStart = mainCPU()
                for _ in 0..<2 {
                    for id in ids {
                        currentList = id
                        try? await Task.sleep(for: .milliseconds(600))
                        guard let section = store.displaySections.first(where: { $0.id == id }) else { continue }
                        for row in Grouping.rows(for: section, collapsed: []).filter({ $0.item != nil }).prefix(6) {
                            let started = Date()
                            store.selectedRows[id] = [row.id]
                            DispatchQueue.main.async { store.log("select: \(Int(Date().timeIntervalSince(started) * 1000)) ms · \(tab)") }
                            try? await Task.sleep(for: .milliseconds(350))
                        }
                    }
                }
                store.log("profile: cpu tab=\(tab) main_ms=\(Int((mainCPU() - cpuStart) * 1000))")
            }
            store.log("profile: tabs done")
            NSApp.terminate(nil)
            return
        }
        for _ in 0..<3 {
            for id in ids {
                currentList = id
                try? await Task.sleep(for: .milliseconds(500))
            }
            currentList = ListID.inbox
            try? await Task.sleep(for: .milliseconds(500))
        }
        // Row selection timing: picking rows in Ready, one after another.
        currentList = "ready"
        try? await Task.sleep(for: .milliseconds(500))
        if let section = store.displaySections.first(where: { $0.id == "ready" }) {
            for row in Grouping.rows(for: section, collapsed: []).filter({ $0.item != nil }).prefix(8) {
                let started = Date()
                store.selectedRows["ready"] = [row.id]
                DispatchQueue.main.async { store.log("select: \(Int(Date().timeIntervalSince(started) * 1000)) ms") }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        // Quick Look timing: cold (pressed straight away) and after selection prefetch.
        currentList = "revisions"
        try? await Task.sleep(for: .milliseconds(500))
        if let section = store.displaySections.first(where: { $0.id == "revisions" }) {
            let rows = Grouping.rows(for: section, collapsed: []).filter { $0.item != nil }
            for (index, row) in rows.prefix(5).enumerated() {
                store.selectedRows["revisions"] = [row.id]
                if index >= 1 { try? await Task.sleep(for: .seconds(2.5)) }  // later ones: give prefetch time
                store.log("profile: quicklook \(index == 0 ? "cold" : "after prefetch") on \(row.item?.shortTitle ?? "")")
                store.quickLook = true
                try? await Task.sleep(for: .seconds(4))
                store.quickLook = false
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
            let frame = window.frame
            for step in 0..<20 {
                let started = Date()
                var next = frame
                next.size.width = frame.width - CGFloat(step % 2 == 0 ? 200 : 0)
                window.setFrame(next, display: true)
                store.log("resize step: \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                try? await Task.sleep(for: .milliseconds(150))
            }
            window.setFrame(frame, display: true)
        }
        NSApp.terminate(nil)
    }
}
