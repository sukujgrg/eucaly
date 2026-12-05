import XCTest
@testable import eucaly

@MainActor
final class WorkspaceMigrationTests: XCTestCase {
    func testVersionSixUpgradePreservesEveryAssignmentAndOriginalBytesWithoutStartingOutputs() throws {
        let suite = "OMTMigration.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let originalStore = OutputProfileStore()
        let online = try XCTUnwrap(originalStore.addWorkspace(name: "Online"))
        var row = OutputDestinationConfiguration(name: "Saved source", profileID: OutputProfile.audienceID,
            monitor: nil, workspaceID: online)
        row.ndi = .init(sourceName: "Worship")
        originalStore.edit {
            $0.destinations.append(row)
            $0.backgroundAudioDestinationID = row.id
            $0.workspaces[1].monitorAudioLocally = false
        }
        originalStore.editDestinationProfile(row.id) { $0.typography.size = 103; $0.background.colour = .chromaGreen }
        var expected = originalStore.document
        expected.profileTargets = [
            OutputWorkspaceRecord.primaryID: expected.destinations[0].id,
            online: row.id
        ]
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(expected)) as? [String: Any])
        root.removeValue(forKey: "profileTargets")
        root["defaultDestinationID"] = expected.destinations[0].id.uuidString
        root["version"] = 6
        let original = try JSONSerialization.data(withJSONObject: root)
        let earlierBackup = Data("preserved pre-v6 backup".utf8)
        defaults.set(earlierBackup, forKey: "outputProfilesWorkspaceMigrationBackup")
        defaults.set(2, forKey: "outputProfileDefaultsRevision")
        defaults.set(original, forKey: OutputProfileStore.key)

        let restored = OutputProfileStore(defaults: defaults)
        restored.flush()
        XCTAssertNil(restored.recoveryNotice)
        XCTAssertEqual(restored.document, expected)
        XCTAssertEqual(defaults.data(forKey: "outputProfilesOMTMigrationBackup"), original)
        XCTAssertEqual(defaults.data(forKey: "outputProfilesWorkspaceMigrationBackup"), earlierBackup)
        XCTAssertTrue(restored.document.destinations.allSatisfy { $0.omt == nil }, "Migration does not create OMT outputs.")
        let transport = RecordingNetworkOutput()
        let outputs = OutputCoordinator(profiles: restored, displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true, network: transport)
        defer { outputs.stopAllOutputs() }
        XCTAssertTrue(transport.starts.isEmpty)
        XCTAssertFalse(outputs.isRunning)
        XCTAssertNil(outputs.preparedSession(workspace: online))
        XCTAssertEqual(OutputProfileStore(defaults: defaults).document, expected)
        XCTAssertEqual(defaults.data(forKey: "outputProfilesOMTMigrationBackup"), original)
    }

    func testOMTRoundTripRetainsProtocolIdentityAppearanceWorkspaceAndExclusiveMusicRoute() throws {
        let store = OutputProfileStore()
        let owner = try XCTUnwrap(store.addWorkspace(name: "Stream"))
        var ndi = OutputDestinationConfiguration(name: "NDI", profileID: OutputProfile.audienceID, monitor: nil)
        ndi.ndi = .init(sourceName: "eucaly")
        var omt = OutputDestinationConfiguration(name: "OMT", profileID: OutputProfile.audienceID,
            monitor: nil, workspaceID: owner)
        omt.omt = .init(sourceName: "eucaly")
        store.edit { $0.destinations = [ndi, omt]; $0.backgroundAudioDestinationID = omt.id }
        store.editDestinationProfile(omt.id) { $0.position = "bottom"; $0.background.colour = .chromaGreen }
        let saved = store.document
        let restored = try OutputLegacyMigration.decode(JSONEncoder().encode(saved))
        XCTAssertEqual(restored, saved)
        XCTAssertEqual(restored.destinations.map(\.networkTechnology), [.ndi, .omt])
        XCTAssertEqual(restored.destinations.compactMap(\.networkSettings).map(\.sourceID), [ndi.ndi!.sourceID, omt.omt!.sourceID])
        XCTAssertEqual(restored.backgroundAudioDestinationID, omt.id)
        XCTAssertNil(restored.destinations[1].ndi)
        XCTAssertFalse(restored.destinations[1].isMonitorDestination)
        XCTAssertTrue(restored.isValid)
        XCTAssertTrue(store.conflictingDestinationIDs.isEmpty, "The protocols have separate discovery namespaces.")
    }

    func testFailedOrFutureOMTMigrationRetainsOriginalSavedDataUntilExplicitRecovery() throws {
        for version in [6, 7, 99] {
            let suite = "OMTRecovery.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = OutputProfileStore()
            var row = OutputDestinationConfiguration(name: "OMT", profileID: OutputProfile.audienceID, monitor: nil)
            row.omt = .init(sourceName: "Saved OMT")
            if version != 99 { row.omt?.width = 3840 }
            var document = store.document
            document.version = version
            document.destinations = [row]
            let original = try JSONEncoder().encode(document)
            defaults.set(original, forKey: OutputProfileStore.key)
            let restored = OutputProfileStore(defaults: defaults)
            XCTAssertNotNil(restored.recoveryNotice)
            restored.edit { $0.destinations.removeAll() }
            restored.flush()
            XCTAssertEqual(defaults.data(forKey: OutputProfileStore.key), original)
            XCTAssertNil(defaults.data(forKey: "outputProfilesOMTMigrationBackup"), "Failed migrations do not replace a migration backup.")
            XCTAssertTrue(restored.document.destinations.allSatisfy { !$0.enabled })
        }
    }

    func testWorkspaceMigrationPreservesOperatorNamesAndRemovesRetiredLaunchPreference() throws {
        let store = OutputProfileStore()
        let other = try XCTUnwrap(store.addWorkspace(name: "Online"))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(store.document)) as? [String: Any])
        root["workspaces"] = [["id": OutputWorkspaceRecord.primaryID.uuidString, "name": "Workspace 1"],
                              ["id": other.uuidString, "name": "Online"]]
        let home = try OutputLegacyMigration.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(home.workspaces.first?.name, "Home")
        XCTAssertEqual(home.destinations, store.document.destinations)
        root["workspaces"] = [["id": OutputWorkspaceRecord.primaryID.uuidString, "name": "Morning Service"],
                              ["id": other.uuidString, "name": "Online"]]
        let named = try OutputLegacyMigration.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(named.workspaces.first?.name, "Morning Service")
        root["defaultWorkspaceID"] = other.uuidString
        let migrated = try OutputLegacyMigration.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(migrated, named)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(migrated)) as? [String: Any])
        XCTAssertNil(encoded["defaultWorkspaceID"])
        XCTAssertEqual(migrated.destinations, store.document.destinations)
        XCTAssertEqual(migrated.profiles, store.document.profiles)
        // A primary workspace named while the preference existed is operator
        // data, including an explicit reuse of the old built-in name.
        root["workspaces"] = [["id": OutputWorkspaceRecord.primaryID.uuidString, "name": "Workspace 1"]]
        let operatorNamed = try OutputLegacyMigration.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(operatorNamed.workspaces.first?.name, "Workspace 1")
        XCTAssertEqual(try OutputLegacyMigration.decode(JSONEncoder().encode(operatorNamed)), operatorNamed)
        root["workspaces"] = [["id": other.uuidString, "name": "Online"]]
        root["destinations"] = []
        root["profileTargets"] = [:] as [String: String]
        root["defaultDestinationID"] = NSNull()
        root["defaultWorkspaceID"] = UUID().uuidString
        let recovered = try OutputLegacyMigration.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(recovered.workspaces, [.init(id: other, name: "Online")])
        XCTAssertTrue(recovered.isValid)
    }

    func testLegacyPairRetainsBothIdentitiesAppearancesNamesAndMusicChoice() throws {
        let store = OutputProfileStore()
        var lyrics = OutputDestinationConfiguration(name: "Worship Key", profileID: OutputProfile.audienceID, monitor: nil)
        lyrics.ndi = .init(sourceName: "Custom Worship")
        var media = OutputDestinationConfiguration(name: "Online Media", profileID: OutputProfile.audienceID, monitor: nil)
        media.ndi = .init(sourceName: "Custom Online")
        store.edit { $0.destinations += [lyrics, media]; $0.backgroundAudioDestinationID = media.id; $0.profileTargets[OutputWorkspaceRecord.primaryID] = lyrics.id }
        store.editDestinationProfile(lyrics.id) { $0.typography.size = 112; $0.background.colour = .chromaGreen }
        let original = store.document
        let migrated = try OutputLegacyMigration.decode(legacy(original))
        XCTAssertEqual(migrated.version, 9)
        XCTAssertEqual(migrated.workspaces, [.primary])
        XCTAssertEqual(migrated.destinations, original.destinations)
        XCTAssertEqual(migrated.profiles, original.profiles)
        XCTAssertEqual(migrated.profileTargets[OutputWorkspaceRecord.primaryID], lyrics.id)
        XCTAssertEqual(migrated.backgroundAudioDestinationID, media.id)
        XCTAssertEqual(migrated.destinations.compactMap(\.ndi).map(\.sourceID), [lyrics.ndi!.sourceID, media.ndi!.sourceID])
        XCTAssertTrue(migrated.destinations.allSatisfy { $0.workspaceID == OutputWorkspaceRecord.primaryID })
        XCTAssertEqual(try OutputLegacyMigration.decode(JSONEncoder().encode(migrated)), migrated)
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(migrated), encoding: .utf8))
        XCTAssertFalse(encoded.contains("\"role\""), "Legacy media roles are not a hidden mode in the new model")
    }
    func testDuplicateEnabledLegacyNamesAreDisabledInSavedOrderWithoutRenamingOrMerging() throws {
        var a = OutputDestinationConfiguration(name: "A", profileID: OutputProfile.audienceID, monitor: nil)
        a.ndi = .init(sourceName: "Worship")
        var b = OutputDestinationConfiguration(name: "B", profileID: OutputProfile.audienceID, monitor: nil)
        b.ndi = .init(sourceName: "worship")
        let document = OutputProfileDocument(profiles: OutputProfile.builtIns, destinations: [a, b])
        let migrated = try OutputLegacyMigration.decode(legacy(document))
        XCTAssertEqual(migrated.destinations.map(\.id), [a.id, b.id])
        XCTAssertTrue(migrated.destinations[0].enabled); XCTAssertFalse(migrated.destinations[1].enabled)
        XCTAssertEqual(migrated.destinations[1].ndi, b.ndi)
        XCTAssertTrue(migrated.isValid)
    }
    func testWorkspaceAndNativeMonitorAssignmentsRoundTripWithoutFocusFallback() throws {
        let store = OutputProfileStore()
        let other = try XCTUnwrap(store.addWorkspace(name: "Online"))
        let target = ProjectionMonitorTarget(identity: UUID().uuidString, name: "Saved monitor")
        let firstID = store.document.destinations[0].id
        store.edit { $0.destinations[0].monitor = target; $0.destinations[0].workspaceID = other }
        var unassigned = OutputDestinationConfiguration(name: "Unassigned", profileID: OutputProfile.audienceID, monitor: nil, enabled: false, workspaceID: nil)
        unassigned.ndi = .init(sourceName: "Unassigned")
        store.edit { $0.destinations.append(unassigned) }
        let saved = try OutputLegacyMigration.decode(JSONEncoder().encode(store.document))
        XCTAssertEqual(saved, store.document)
        XCTAssertEqual(saved.destinations.first { $0.id == firstID }?.workspaceID, other)
        XCTAssertEqual(saved.destinations.first { $0.id == firstID }?.monitor, target)
        XCTAssertNil(saved.destinations.last?.workspaceID)
    }
    func testOrphanedWorkspaceIsRecoveredWithoutEnablingAnyOfItsDestinations() throws {
        var a = OutputDestinationConfiguration(name: "One", profileID: OutputProfile.audienceID, monitor: nil)
        a.ndi = .init(sourceName: "One")
        var b = OutputDestinationConfiguration(name: "Two", profileID: OutputProfile.audienceID, monitor: nil)
        b.ndi = .init(sourceName: "Two")
        var doc = OutputProfileDocument(profiles: OutputProfile.builtIns, destinations: [a, b])
        let missing = UUID()
        for i in doc.destinations.indices { doc.destinations[i].workspaceID = missing }
        let restored = try OutputLegacyMigration.decode(JSONEncoder().encode(doc))
        XCTAssertEqual(restored.workspaces.last?.id, missing)
        XCTAssertTrue(restored.workspaces.last?.name.hasPrefix("Recovered Workspace") == true)
        XCTAssertEqual(restored.destinations.compactMap(\.workspaceID), [missing, missing])
        XCTAssertTrue(restored.destinations.allSatisfy { !$0.enabled })
        XCTAssertEqual(restored.destinations.compactMap(\.ndi), [a.ndi!, b.ndi!])
    }
    func testVersionSevenPromotesExclusiveProfilesAndCopiesNetworkKeyColour() throws {
        let exclusiveID = UUID(), destinationID = UUID()
        var exclusive = OutputProfile(id: exclusiveID, name: "Online Custom", kind: .audience)
        exclusive.customizedForDestinationID = destinationID
        exclusive.background.colour = .init(red: 0.2, green: 0.4, blue: 0.6)
        var row = OutputDestinationConfiguration(id: destinationID, name: "Online", profileID: exclusiveID, monitor: nil)
        row.ndi = .init(sourceName: "Online")
        let document = OutputProfileDocument(version: 7, profiles: OutputProfile.builtIns + [exclusive], destinations: [row])
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? [String: Any])
        root["version"] = 7
        var destinations = try XCTUnwrap(root["destinations"] as? [[String: Any]])
        for index in destinations.indices {
            guard var payload = destinations[index]["destination"] as? [String: Any],
                  var ndi = payload["ndi"] as? [String: Any],
                  var settings = ndi["_0"] as? [String: Any] else { continue }
            settings.removeValue(forKey: "keyColour")
            ndi["_0"] = settings
            payload["ndi"] = ndi
            destinations[index]["destination"] = payload
        }
        root["destinations"] = destinations
        let migrated = try OutputLegacyMigration.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(migrated.version, 9)
        XCTAssertNil(migrated.profiles.first { $0.id == exclusiveID }?.customizedForDestinationID)
        XCTAssertEqual(migrated.destinations.first?.ndi?.keyColour, exclusive.background.colour)
    }

    func testRuntimeProgramPhaseIsAbsentFromSavedDocuments() throws {
        XCTAssertFalse(WorkspaceProgramPhase.stopped is any Encodable)
        XCTAssertFalse(WorkspaceProgramPhase.presenting(.live) is any Encodable)
        let suite = "RuntimePhase.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = OutputProfileStore(defaults: defaults)
        let saved = String(decoding: try JSONEncoder().encode(store.document), as: UTF8.self)
        XCTAssertFalse(saved.contains("backgroundOnly"))
        XCTAssertFalse(saved.contains("\"standby\""))
        XCTAssertTrue(saved.contains("\"version\""))
    }

    private func legacy(_ document: OutputProfileDocument) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? [String: Any])
        root.removeValue(forKey: "profileTargets")
        if let lyrics = document.profileTargets[OutputWorkspaceRecord.primaryID] {
            root["defaultDestinationID"] = lyrics.uuidString
        }
        root["version"] = 5; root.removeValue(forKey: "workspaces")
        root["destinations"] = try XCTUnwrap(root["destinations"] as? [[String: Any]]).enumerated().map { index, original in
            var row = original; row.removeValue(forKey: "workspaceID")
            if var destination = row["destination"] as? [String: Any], var ndi = destination["ndi"] as? [String: Any], var settings = ndi["_0"] as? [String: Any] {
                settings["role"] = index == 1 ? "lyrics" : "media"; ndi["_0"] = settings; destination["ndi"] = ndi; row["destination"] = destination
            }
            return row
        }
        return try JSONSerialization.data(withJSONObject: root)
    }
}
