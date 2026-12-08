import AppKit
import Carbon

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

@main
struct ProfileBarTests {
    static func main() {
        expect(
            ChromeWindowTitleMatcher.matches(
                windowTitle: "Calendar - Google Chrome – Taylor (Work)",
                profileName: "Work",
                personName: "Taylor"
            ),
            "a qualified work-profile window should match"
        )
        expect(
            ChromeWindowTitleMatcher.matches(
                windowTitle: "Image generation review - Google Chrome – Personal",
                profileName: "Personal",
                personName: "Personal"
            ),
            "a personal-profile window should match"
        )
        expect(
            !ChromeWindowTitleMatcher.matches(
                windowTitle: "Calendar - Google Chrome – Taylor (Side Project)",
                profileName: "Work",
                personName: "Taylor"
            ),
            "another profile must not match"
        )
        expect(
            !ChromeWindowTitleMatcher.matches(
                windowTitle: "A page mentioning Taylor (Work)",
                profileName: "Work",
                personName: "Taylor"
            ),
            "page content without Chrome's title separator must not match"
        )
        let menuTitles = ["Work", "Taylor (Work)", "Taylor (Work)", "Personal", "Taylor", "", "Add Profile…"]
        expect(
            ChromeWindowTitleMatcher.profileMenuItemIndices(
                titles: menuTitles, profileName: "Work", personName: "Taylor")
                == [1, 2],
            "qualified menu entries should be counted without a bare entry for another profile")
        expect(
            ChromeWindowTitleMatcher.profileMenuItemIndices(titles: menuTitles, profileName: "Work", personName: nil)
                == [0],
            "a plain menu entry should match a profile without a person name")
        expect(
            ChromeWindowTitleMatcher.profileMenuItemIndices(
                titles: ["Personal", "Work"], profileName: "Work", personName: "Taylor") == [1],
            "a bare profile name should match when no entry shows the qualified label")
        expect(
            ChromeWindowTitleMatcher.profileMenuItemIndices(
                titles: menuTitles, profileName: "Personal", personName: "Personal") == [3],
            "a person name equal to the profile name should match the plain entry")
        expect(
            ChromeWindowTitleMatcher.profileMenuItemIndices(
                titles: ["Taylor"], profileName: "Work", personName: "Taylor"
            )
            .isEmpty,
            "a shared person name must not identify a profile")
        let namesakeProfiles = [
            try! ChromeProfile(directory: "Profile 5", name: "Taylor", personName: "Taylor"),
            try! ChromeProfile(directory: "Default", name: "Work", personName: "Taylor"),
            try! ChromeProfile(directory: "Profile 3", name: "Taylor", personName: nil),
        ]
        expect(
            ChromeWindowTitleMatcher.profilesSharingLabel(with: namesakeProfiles[0], in: namesakeProfiles)
                .map(\.directory) == ["Profile 3", "Profile 5"],
            "same-named profiles should follow Chrome's Profiles menu order"
        )
        expect(
            ChromeWindowTitleMatcher.profilesSharingLabel(with: namesakeProfiles[1], in: namesakeProfiles)
                == [namesakeProfiles[1]],
            "a uniquely named profile should share its label with no other profile"
        )
        let renamedProfile = try! ChromeProfile(directory: "Profile 5", name: "Work", personName: nil)
        expect(
            [namesakeProfiles[2], renamedProfile].current(namesakeProfiles[0]) == renamedProfile,
            "a profile held from before a rename should resolve to Chrome's current details")
        expect(
            [renamedProfile].current(namesakeProfiles[2]) == namesakeProfiles[2],
            "a profile Chrome no longer lists should be used as given")
        let labelCollision = [
            try! ChromeProfile(directory: "Profile 2", name: "Alex (Work)", personName: nil),
            try! ChromeProfile(directory: "Default", name: "Work", personName: "Alex"),
        ]
        expect(
            ChromeWindowTitleMatcher.profilesSharingLabel(with: labelCollision[0], in: labelCollision)
                .map(\.directory) == ["Default", "Profile 2"],
            "profiles sharing a displayed label should be ordered by directory, as Chrome does")
        expect(
            ChromeWindowTitleMatcher.matches(
                windowTitle: "  CALENDAR - GOOGLE CHROME — TAYLOR (WORK)  ",
                profileName: "Work",
                personName: "Taylor"
            ),
            "window matching should ignore case and surrounding whitespace"
        )
        expect(
            (try? ChromeProfile(directory: "Default", name: "Personal", personName: nil)) != nil,
            "a normal directory should be valid"
        )
        for directory in ["", ".", "..", "../Work", "Work/Profile", "Work\\Profile", "Work\0Profile"] {
            expect(
                (try? ChromeProfile(directory: directory, name: "Work", personName: nil)) == nil,
                "an unsafe directory must be rejected"
            )
        }

        let localState = try! JSONSerialization.data(withJSONObject: [
            "profile": [
                "info_cache": [
                    "Profile 2": ["name": "Work", "gaia_given_name": "Taylor"],
                    "Default": ["name": "", "shortcut_name": "Personal", "gaia_given_name": ""],
                    "Profile 1": [:],
                    "Profile 9": ["name": "Hidden", "is_omitted": true],
                ]
            ]
        ])
        let profiles = try! ChromeProfileStore.parse(localState)
        expect(
            profiles.map(\.name) == ["Personal", "Profile 1", "Work"],
            "profiles should use name fallbacks, skip profiles Chrome omits, and sort by display name"
        )
        expect(profiles[0].personName == nil, "an empty person name should be omitted")
        expect(profiles[2].personName == "Taylor", "a person name should be loaded")
        expect(
            (try? ChromeProfileStore.parse(Data("{}".utf8))) == nil,
            "missing profile data should be rejected"
        )
        expect(
            (try? ChromeProfileStore.parse(Data("not json".utf8))) == nil,
            "malformed profile data should be rejected"
        )
        let unsafeLocalState = try! JSONSerialization.data(withJSONObject: [
            "profile": ["info_cache": ["../Work": ["name": "Work"]]]
        ])
        expect(
            (try? ChromeProfileStore.parse(unsafeLocalState)) == nil,
            "an unsafe directory from Chrome data should be rejected"
        )

        let workProfile = try! ChromeProfile(directory: "Profile 2", name: "Work", personName: nil)
        let otherWorkProfile = try! ChromeProfile(directory: "Profile 3", name: "Work", personName: nil)
        expect(
            ChromeFocusedProfile.match(
                windowTitle: "Calendar - Google Chrome – Work", profiles: [workProfile]) == workProfile,
            "a unique focused Chrome window should identify its profile")
        expect(
            ChromeFocusedProfile.match(
                windowTitle: "Calendar - Google Chrome – Work",
                profiles: [workProfile, otherWorkProfile]) == nil,
            "an ambiguous profile label must leave all destinations visible")
        var openedURLs: [URL]?
        var openedSplits: TabSplits?
        var openedGroup: TabGroupDetails?
        var groupedResult = true
        var settingsProfile: ChromeProfile?
        var savedLinkRouting: LinkRoutingSettings?
        var identifiedCaller: String?
        let bridge = ProfileBridge(
            loadProfiles: { [workProfile] },
            focusedProfile: { _ in workProfile },
            openURLs: { _, urls, splits in
                openedURLs = urls
                openedSplits = splits
            },
            openGroup: { _, _, group, splits, _ in
                openedGroup = group
                openedSplits = splits
                return groupedResult
            },
            openProfileSettings: { profile, _ in
                settingsProfile = profile
                return true
            },
            saveLinkRouting: { savedLinkRouting = try $0.validated() },
            identifyProfiles: { _, extensionID in
                identifiedCaller = extensionID
                return ProfileIdentification.Result(identified: ["Profile 2"], unreachable: [])
            }
        )
        let listed = bridge.handle(["type": "listProfiles"])
        expect(listed["ok"] as? Bool == true, "the helper should list Chrome profiles")
        let listedProfiles = listed["profiles"] as? [[String: String]]
        expect(listedProfiles?.first?["directory"] == "Profile 2", "profiles should be identified by directory")
        expect(
            listed["focusedProfileDirectory"] as? String == "Profile 2",
            "a verified focused profile should be returned by directory")
        let invalidURL = bridge.handle([
            "type": "openURL", "profileDirectory": "Profile 2", "url": "file:///private/tmp/example",
        ])
        expect(invalidURL["error"] as? String == "invalid_request", "the helper should reject non-web URLs")
        expect(openedURLs == nil, "an invalid URL must not launch Chrome")
        let unknownProfile = bridge.handle([
            "type": "openURL", "profileDirectory": "Profile 3", "url": "https://example.com/",
        ])
        expect(unknownProfile["error"] as? String == "profile_not_found", "a stale profile must not launch Chrome")
        expect(openedURLs == nil, "an unknown profile must not launch Chrome")
        let opened = bridge.handle([
            "type": "openURL", "profileDirectory": "Profile 2", "url": "https://example.com/path",
        ])
        expect(opened["ok"] as? Bool == true, "a valid request should open the URL")
        expect(
            openedURLs?.map(\.absoluteString) == ["https://example.com/path"],
            "the selected URL should reach the launcher"
        )
        let invalidBatch = bridge.handle([
            "type": "openURLs", "profileDirectory": "Profile 2",
            "urls": ["https://example.com/first", "chrome://settings"],
        ])
        expect(invalidBatch["error"] as? String == "invalid_request", "one invalid URL must reject the whole batch")
        expect(openedURLs?.count == 1, "an invalid batch must not launch Chrome")
        let openedBatch = bridge.handle([
            "type": "openURLs", "profileDirectory": "Profile 2",
            "urls": ["https://example.com/first", "https://example.com/second"],
        ])
        expect(openedBatch["ok"] as? Bool == true, "a valid batch should open all URLs")
        expect(
            openedURLs?.map(\.absoluteString) == ["https://example.com/first", "https://example.com/second"],
            "the launcher should receive every URL in tab order"
        )
        expect(openedSplits == TabSplits.none, "a batch without split views should open separate tabs")
        var splitBatch: [String: Any] = [
            "type": "openURLs", "profileDirectory": "Profile 2",
            "urls": ["https://example.com/a", "https://example.com/b", "https://example.com/c"],
            "splits": [[1, 2]],
        ]
        expect(bridge.handle(splitBatch)["ok"] as? Bool == true, "a batch with a split view should open")
        expect(openedSplits?.pairs == [[1, 2]], "the split view should reach the destination")
        for invalid: Any in [
            [[0, 2]], [[1, 0]], [[2, 3]], [[0, 1], [1, 2]], [[0]], [[Int.max, 0]], [[-1, 0]], "0-1", NSNull(),
        ] {
            splitBatch["splits"] = invalid
            openedSplits = nil
            expect(
                bridge.handle(splitBatch)["error"] as? String == "invalid_request" && openedSplits == nil,
                "split views must pair neighbouring tabs in the batch, each tab once: \(invalid)")
        }
        let groupRequest: [String: Any] = [
            "type": "openGroup", "profileDirectory": "Profile 2",
            "urls": ["https://example.com/first", "https://example.com/second"],
            "group": ["title": "Research", "color": "blue", "collapsed": true],
        ]
        let untrustedGroup = bridge.handle(groupRequest)
        expect(
            untrustedGroup["error"] as? String == "invalid_request",
            "a caller without an extension origin cannot open a group")
        let grouped = bridge.handle(groupRequest, callerExtensionID: NativeHostRegistration.storeExtensionID)
        expect(
            grouped["ok"] as? Bool == true && grouped["grouped"] as? Bool == true, "a valid group should be recreated")
        expect(
            openedGroup?.title == "Research" && openedGroup?.color == "blue" && openedGroup?.collapsed == true,
            "group metadata should reach the destination")
        var splitGroupRequest = groupRequest
        splitGroupRequest["splits"] = [[0, 1]]
        _ = bridge.handle(splitGroupRequest, callerExtensionID: NativeHostRegistration.storeExtensionID)
        expect(openedSplits?.pairs == [[0, 1]], "a split view inside a group should reach the destination")
        groupedResult = false
        let ungrouped = bridge.handle(groupRequest, callerExtensionID: NativeHostRegistration.storeExtensionID)
        expect(
            ungrouped["ok"] as? Bool == true && ungrouped["grouped"] as? Bool == false,
            "the native helper should report a URL-only fallback")
        let settingsRequest: [String: Any] = ["type": "openProfileSettings", "profileDirectory": "Profile 2"]
        expect(
            bridge.handle(settingsRequest)["error"] as? String == "invalid_request",
            "a caller without an extension origin cannot open profile settings")
        expect(settingsProfile == nil, "an untrusted settings request must not launch Chrome")
        let settings = bridge.handle(settingsRequest, callerExtensionID: NativeHostRegistration.storeExtensionID)
        expect(
            settings["ok"] as? Bool == true && settings["opened"] as? Bool == true && settingsProfile == workProfile,
            "profile settings should open in the requested profile")
        var invalidGroup = groupRequest
        invalidGroup["group"] = ["title": "Research", "color": "not-a-color", "collapsed": true]
        expect(
            bridge.handle(invalidGroup, callerExtensionID: NativeHostRegistration.storeExtensionID)["error"] as? String
                == "invalid_request",
            "invalid group metadata must not be launched")

        func receiverPreferences(nativeAccess: Bool, disabled: Bool = false) -> Data {
            try! JSONSerialization.data(withJSONObject: [
                "extensions": [
                    "settings": [
                        NativeHostRegistration.storeExtensionID: [
                            "manifest": ["version": "1.0.0"],
                            "disable_reasons": disabled ? [1] : [],
                            "active_permissions": ["api": nativeAccess ? ["nativeMessaging"] : []],
                        ]
                    ]
                ]
            ])
        }
        expect(
            ProfileExtensionAvailability.isEnabled(
                preferences: receiverPreferences(nativeAccess: true),
                extensionID: NativeHostRegistration.storeExtensionID), "a capable destination should receive groups")
        expect(
            !ProfileExtensionAvailability.isEnabled(
                preferences: receiverPreferences(nativeAccess: true, disabled: true),
                extensionID: NativeHostRegistration.storeExtensionID),
            "a disabled extension should use the URL-only fallback")
        expect(
            !ProfileExtensionAvailability.isEnabled(
                preferences: receiverPreferences(nativeAccess: false),
                extensionID: NativeHostRegistration.storeExtensionID),
            "a profile without native access should use the URL-only fallback")

        let relay = try! HandoffRelay(payload: ["urls": ["https://example.com/"], "group": ["title": "Research"]])
        let relayFinished = DispatchSemaphore(value: 0)
        let relayState = NSLock()
        var relayCompleted = false
        DispatchQueue.global().async {
            defer { relayFinished.signal() }
            do {
                let claimed = try relay.awaitClaim(seconds: 2)
                let completed = try relay.awaitCompletion(seconds: 2)
                relayState.lock()
                relayCompleted = claimed && completed
                relayState.unlock()
            } catch {}
        }
        let claim = try! HandoffRelay.request(token: relay.token, message: ["type": "claim"])
        expect((claim["urls"] as? [String]) == ["https://example.com/"], "the receiver should get the pending URLs")
        let completion = try! HandoffRelay.request(token: relay.token, message: ["type": "complete", "ok": true])
        expect(completion["ok"] as? Bool == true, "the receiver should get a completion acknowledgement")
        expect(relayFinished.wait(timeout: .now() + 2) == .success, "the source should finish the handoff")
        relayState.lock()
        let didComplete = relayCompleted
        relayState.unlock()
        expect(didComplete, "the source should observe the receiver's claim and completion")

        let expiredRelay = try! HandoffRelay(payload: [:])
        expect(try! !expiredRelay.awaitClaim(seconds: 0), "an absent receiver should allow a URL-only fallback")
        expiredRelay.closeListening()
        expect(
            (try? HandoffRelay.request(token: expiredRelay.token, message: ["type": "claim"])) == nil,
            "a receiver arriving after fallback must not claim the group")

        func hostRule(_ host: String, path: String? = nil, profile: String = "Profile 2") -> LinkRule {
            LinkRule(id: "rule-1", kind: .host, host: host, pathPrefix: path, text: nil, profileDirectory: profile)
        }
        func containsRule(_ text: String) -> LinkRule {
            LinkRule(id: "rule-2", kind: .contains, host: nil, pathPrefix: nil, text: text, profileDirectory: "Default")
        }
        func routingError(_ rules: [LinkRule], version: Int = 1) -> LinkRoutingError? {
            do {
                _ = try LinkRoutingSettings(version: version, rules: rules).validated()
                return nil
            } catch {
                return error as? LinkRoutingError
            }
        }
        let normalizedRule = try! LinkRoutingSettings(rules: [hostRule("GitHub.com.", path: "/team")]).validated()
            .rules[0]
        expect(
            normalizedRule.host == "github.com" && normalizedRule.pathPrefix == "/team" && normalizedRule.text == nil,
            "a host rule should be stored lowercased without a trailing dot")
        expect(
            routingError([hostRule("google.com"), containsRule("docs.google.com/a/example.com")]) == nil,
            "a parent of a sign-in host and ordinary contains text should be accepted")
        expect(
            routingError([hostRule("example.com"), containsRule("example*")])
                == LinkRoutingError(.invalidText, ruleIndex: 1),
            "contains text with a request-filter pattern should be rejected with its rule position")
        expect(
            routingError([hostRule("accounts.google.com")])?.reason == .signInHost
                && routingError([hostRule("acme.okta.com")])?.reason == .signInHost
                && routingError([containsRule("login.microsoftonline.com/")])?.reason == .signInHost,
            "rules for sign-in hosts should be rejected")
        expect(routingError([hostRule("exa mple.com")])?.reason == .invalidHost, "an invalid host should be rejected")
        expect(
            routingError([containsRule("café")])?.reason == .invalidText,
            "contains text must be ASCII because Chrome's request filters reject other characters")
        expect(
            routingError([hostRule("github.com", path: "acme")])?.reason == .invalidPath,
            "a path prefix must start with a slash")
        expect(
            routingError([hostRule("github.com", path: "/" + String(repeating: "a", count: 256))])?.reason
                == .invalidPath,
            "a path prefix must stay short enough for Chrome to compile its pattern")
        expect(
            routingError([hostRule("example.com", profile: "../Default")])?.reason == .invalidProfile,
            "a rule must name a valid profile directory")
        expect(
            routingError(Array(repeating: hostRule("example.com"), count: 501))?.reason == .tooManyRules,
            "the rule count should be limited")
        expect(
            (try? LinkRoutingSettings(rules: [], fallbackProfileDirectory: "../Default").validated()) == nil
                && (try? LinkRoutingSettings(rules: [], fallbackProfileDirectory: "Profile 2").validated()) != nil,
            "the fallback for unmatched links must be a valid profile directory")
        // An older helper rejects version 2, so it never routes a link to a profile directory named ask.
        expect(
            (try? LinkRoutingSettings(
                rules: [hostRule("example.com", profile: LinkRoutingSettings.askDestination)]
            ).validated())?.version == 2
                && (try? LinkRoutingSettings(
                    rules: [], fallbackProfileDirectory: LinkRoutingSettings.askDestination
                ).validated())?.version == 2
                && (try? LinkRoutingSettings(version: 2, rules: [hostRule("example.com")]).validated())?.version == 1,
            "settings that ask are saved as version 2, and others stay version 1")
        struct RoutingCases: Decodable {
            struct Group: Decodable {
                struct Case: Decodable {
                    let url: String
                    let rule: String?
                }
                let name: String
                let rules: [LinkRule]
                let cases: [Case]
            }
            let groups: [Group]
        }
        let casesURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../extension/test/routing-cases.json")
        let routingCases = try! JSONDecoder().decode(RoutingCases.self, from: Data(contentsOf: casesURL))
        for group in routingCases.groups {
            let settings = LinkRoutingSettings(rules: group.rules)
            for item in group.cases {
                expect(
                    settings.winningRule(for: item.url)?.id == item.rule,
                    "\(group.name): \(item.url) should match \(item.rule ?? "no rule"), as in the extension")
            }
        }
        expect(
            routingError([], version: 3)?.reason == .unsupportedVersion,
            "settings from a newer ProfileBar should not be changed")

        let routingFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("profilebar-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: routingFolder) }
        let routingFile = routingFolder.appendingPathComponent("link-routing.json")
        expect(try! LinkRoutingStore.load(from: routingFile) == LinkRoutingSettings(), "no file means no rules")
        try! LinkRoutingStore.save(LinkRoutingSettings(rules: [hostRule("Example.com")]), to: routingFile)
        expect(
            try! LinkRoutingStore.load(from: routingFile).rules.map(\.host) == ["example.com"],
            "saved rules should load in their validated form")
        expect(
            (try? LinkRoutingStore.save(LinkRoutingSettings(rules: [hostRule("bad host")]), to: routingFile)) == nil
                && (try! LinkRoutingStore.load(from: routingFile)).rules.count == 1,
            "an invalid save must leave the saved rules unchanged")

        let validSave = bridge.handle([
            "type": "saveLinkRouting",
            "settings": try! LinkRoutingSettings(rules: [hostRule("example.com")]).jsonObject(),
        ])
        expect(
            validSave["ok"] as? Bool == true && savedLinkRouting?.rules.count == 1,
            "the helper should save valid rules")
        let rejectedSave = bridge.handle([
            "type": "saveLinkRouting",
            "settings": try! LinkRoutingSettings(rules: [hostRule("accounts.google.com")]).jsonObject(),
        ])
        expect(
            rejectedSave["error"] as? String == "sign_in_host" && rejectedSave["ruleIndex"] as? Int == 0
                && (rejectedSave["message"] as? String)?.isEmpty == false,
            "a rejected rule should be reported with its position and a message")
        expect(
            bridge.handle(["type": "saveLinkRouting", "settings": ["rules": "none"]])["error"] as? String
                == "invalid_request",
            "malformed settings should be rejected")
        expect(
            bridge.handle(["type": "identifyProfiles"])["error"] as? String == "invalid_request",
            "a caller without an extension origin cannot identify profiles")
        let identified = bridge.handle(
            ["type": "identifyProfiles"], callerExtensionID: NativeHostRegistration.storeExtensionID)
        expect(
            (identified["identified"] as? [String]) == ["Profile 2"]
                && identifiedCaller == NativeHostRegistration.storeExtensionID,
            "identification should run for the calling extension")

        // Unusual directory names keep these sockets apart from any running helper.
        let relayDirectory = "Profile 9001"
        let replacedListener = try! ProfileRelayListener(profileDirectory: relayDirectory) { _ in ["ok": false] }
        let currentListener = try! ProfileRelayListener(profileDirectory: relayDirectory) { request in
            ["ok": (request["urls"] as? [String]) == ["https://example.com/"]]
        }
        replacedListener.close()
        expect(
            ProfileRelay.requestOpen([URL(string: "https://example.com/")!], inProfileDirectory: relayDirectory)
                == .opened,
            "the newest helper for a profile should keep receiving its tabs after an older one exits")
        currentListener.close()
        expect(
            ProfileRelay.requestOpen([URL(string: "https://example.com/")!], inProfileDirectory: relayDirectory)
                == .declined,
            "a profile with no helper listening can open the tabs another way")
        for (reply, expected) in [
            (["ok": false, "started": false], ProfileRelay.Delivery.declined),
            (["ok": false, "started": true], .uncertain), (["ok": false], .uncertain),
        ] {
            let listener = try! ProfileRelayListener(profileDirectory: relayDirectory) { _ in reply }
            expect(
                ProfileRelay.requestOpen([URL(string: "https://example.com/")!], inProfileDirectory: relayDirectory)
                    == expected,
                "a failed arrival that may have opened tabs must not be opened again: \(reply)")
            listener.close()
        }
        expect(
            !ProfileRelay.isListening(profileDirectory: relayDirectory), "a closed helper should stop receiving tabs")

        let sessionLock = NSLock()
        var sessionMessages: [[String: Any]] = []
        let sessionMessage = DispatchSemaphore(value: 0)
        func nextSessionMessage() -> [String: Any]? {
            guard sessionMessage.wait(timeout: .now() + 3) == .success else { return nil }
            return sessionLock.withLock { sessionMessages.removeFirst() }
        }
        let session = RoutingSession(settingsURL: routingFile) { message in
            sessionLock.withLock { sessionMessages.append(message) }
            sessionMessage.signal()
        }
        session.handle(["type": "hello", "profileDirectory": "Profile 9002"])
        let helloSettings = nextSessionMessage()
        expect(
            helloSettings?["type"] as? String == "settings"
                && ((helloSettings?["settings"] as? [String: Any])?["rules"] as? [Any])?.count == 1,
            "a connected extension copy should receive the shared rules")

        let peerResult = NSLock()
        var peerOpened = false
        let peerFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let opened =
                ProfileRelay.requestOpen(
                    [URL(string: "https://example.com/arrival")!, URL(string: "https://example.com/beside")!],
                    splits: TabSplits(pairs: [[0, 1]]), inProfileDirectory: "Profile 9002") == .opened
            peerResult.withLock { peerOpened = opened }
            peerFinished.signal()
        }
        let arrival = nextSessionMessage()
        expect(
            arrival?["type"] as? String == "open"
                && (arrival?["urls"] as? [String]) == ["https://example.com/arrival", "https://example.com/beside"]
                && (arrival?["splits"] as? [[Int]]) == [[0, 1]],
            "another helper's tabs and split views should be opened by this profile's extension copy")
        session.handle(["type": "opened", "requestId": arrival?["requestId"] ?? "", "ok": true, "started": true])
        expect(
            peerFinished.wait(timeout: .now() + 3) == .success && peerResult.withLock { peerOpened },
            "the routing helper should learn that the destination opened the tab")

        let destinationRequests = NSLock()
        var destinationURLs: [String] = []
        let destination = try! ProfileRelayListener(profileDirectory: "Profile 9003") { request in
            destinationRequests.withLock { destinationURLs += request["urls"] as? [String] ?? [] }
            return ["ok": true]
        }
        session.handle([
            "type": "route", "requestId": 7, "url": "https://example.com/routed", "profileDirectory": "Profile 9003",
        ])
        let routed = nextSessionMessage()
        expect(
            routed?["type"] as? String == "routed" && routed?["requestId"] as? Int == 7
                && routed?["ok"] as? Bool == true
                && destinationRequests.withLock({ destinationURLs }) == ["https://example.com/routed"],
            "a routed URL should reach a connected destination through its helper")
        destination.close()

        // A listener answers instead of Chrome if the check fails, so the test never creates a profile.
        let askListener = try! ProfileRelayListener(profileDirectory: LinkRoutingSettings.askDestination) { _ in
            ["ok": true]
        }
        session.handle([
            "type": "route", "requestId": 8, "url": "https://example.com/ask",
            "profileDirectory": LinkRoutingSettings.askDestination,
        ])
        expect(
            nextSessionMessage()?["ok"] as? Bool == false,
            "an older extension's route to ask must not open a profile with that name")
        askListener.close()

        try! LinkRoutingStore.save(LinkRoutingSettings(rules: []), to: routingFile)
        let changedSettings = nextSessionMessage()
        expect(
            ((changedSettings?["settings"] as? [String: Any])?["rules"] as? [Any])?.isEmpty == true,
            "a saved rule change should reach connected extension copies")
        session.stop()

        let manifest = try! NativeHostRegistration.manifest(
            hostName: NativeHostRegistration.productionHostName,
            extensionID: NativeHostRegistration.storeExtensionID,
            helperPath: "/Applications/ProfileBar.app/Contents/MacOS/ProfileBarNativeHost"
        )
        let manifestObject = try! JSONSerialization.jsonObject(with: manifest) as! [String: Any]
        expect(
            (manifestObject["allowed_origins"] as? [String]) == [
                "chrome-extension://pkibfaoenoibogibnlkkpmgagjckjijh/"
            ],
            "only the published extension should reach the production helper"
        )

        let hotKey = ProfileHotKey(
            keyCode: 18,
            modifiers: UInt32(controlKey | optionKey),
            keyLabel: "1"
        )
        expect(hotKey.displayName == "⌃⌥1", "a shortcut should use standard macOS modifier symbols")
        let shiftedNumber = ProfileHotKey(
            keyCode: 25,
            modifiers: UInt32(controlKey | optionKey | shiftKey),
            keyLabel: "9"
        )
        expect(
            shiftedNumber.displayName == "⌃⌥⇧9",
            "a shifted shortcut should show the physical key"
        )

        let suiteName = "ProfileBarTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = ProfileShortcutPreferences(defaults: defaults)
        expect(preferences.isProfileVisible("Default"), "profile icons should be visible by default")
        defaults.set(false, forKey: "showProfileIcons")
        expect(!preferences.isProfileVisible("Default"), "the old visibility setting should remain the default")
        preferences.setProfileVisible(true, for: "Profile 1")
        preferences.setShortcut(hotKey, for: "Profile 1")
        expect(preferences.isProfileVisible("Profile 1"), "profile visibility should persist by directory")
        expect(!preferences.isProfileVisible("Profile 2"), "an unset profile should keep the old default")
        expect(preferences.shortcuts["Profile 1"] == hotKey, "shortcuts should persist by profile directory")
        preferences.setShortcut(nil, for: "Profile 1")
        expect(preferences.shortcuts["Profile 1"] == nil, "clearing a shortcut should remove it")
        defaults.set(Data("not json".utf8), forKey: "profileShortcuts")
        expect(preferences.shortcuts.isEmpty, "corrupt shortcut data should fall back to no shortcuts")
        defaults.set(true, forKey: "showProfileIcons")
        preferences.setProfileVisible(false, for: "Profile 3")
        expect(!preferences.isProfileVisible("Profile 3"), "a profile setting should override the old global setting")

        let symbol = ProfileBarSymbol.image()
        expect(symbol.size == NSSize(width: 18, height: 18), "menu-bar symbol should use the native status-item size")
        expect(symbol.isTemplate, "menu-bar symbol should adapt to the menu-bar appearance")
        expect(symbol.tiffRepresentation != nil, "menu-bar symbol should render")
        let devSymbol = ProfileBarSymbol.image(isDevelopment: true)
        expect(devSymbol.size == symbol.size, "development symbol should keep the menu-bar size")
        expect(devSymbol.isTemplate, "development symbol should adapt to the menu-bar appearance")
        let regularPixels = NSBitmapImageRep(data: symbol.tiffRepresentation!)!
        let devPixels = NSBitmapImageRep(data: devSymbol.tiffRepresentation!)!
        let centerX = regularPixels.pixelsWide / 2
        let centerY = regularPixels.pixelsHigh / 2
        for x in [3, centerX, 15] {
            expect(
                regularPixels.colorAt(x: x, y: centerY)!.alphaComponent > 0.5,
                "regular symbol should fill all three panels"
            )
            expect(
                devPixels.colorAt(x: x, y: centerY)!.alphaComponent < 0.5,
                "development symbol should leave all three panels hollow"
            )
        }
        for x in [1, 6, 16] {
            expect(
                devPixels.colorAt(x: x, y: centerY)!.alphaComponent > 0.5,
                "development symbol should show all three outlines"
            )
        }

        expect(AppVersion("v1.10.0")! > AppVersion("1.9.9")!, "version comparison should use numeric parts")
        expect(AppVersion("1.0")! == AppVersion("1.0.0")!, "missing version parts should equal zero")
        expect(AppVersion("1.0-beta") == nil, "non-numeric release versions should be rejected")
        expect(AppVersion("1.-1.0") == nil, "negative release versions should be rejected")

        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        expect(
            UpdateCheckPolicy.delay(lastCheck: nil, now: now) == 10,
            "the first update check should wait briefly after launch"
        )
        expect(
            UpdateCheckPolicy.delay(lastCheck: now.addingTimeInterval(-25 * 60 * 60), now: now) == 10,
            "an overdue update check should wait briefly after launch"
        )
        expect(
            UpdateCheckPolicy.delay(lastCheck: now.addingTimeInterval(-23 * 60 * 60), now: now) == 60 * 60,
            "a recent update check should wait until the next day"
        )
        expect(
            UpdateCheckPolicy.delay(lastCheck: now.addingTimeInterval(60 * 60), now: now) == 24 * 60 * 60,
            "a future check date should not postpone updates for more than a day"
        )

        let release = try! JSONDecoder().decode(
            GitHubRelease.self,
            from: Data(
                #"{"tag_name":"v1.1.0","html_url":"https://github.com/afrojun/profilebar/releases/tag/v1.1.0"}"#.utf8)
        )
        expect(release.tagName == "v1.1.0", "the GitHub release tag should decode")
        expect(release.pageURL.host == "github.com", "the GitHub release page should decode")
        print("PASS: ProfileBar tests")
    }
}
