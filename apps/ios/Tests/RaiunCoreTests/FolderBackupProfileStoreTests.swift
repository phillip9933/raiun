import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class FolderBackupProfileStoreTests: XCTestCase {
  func testNewFilesBaselineSurvivesEditsAndRejectsReplacement() throws {
    let (_, store) = try fixture()
    let owner = account()
    let original = try profile(for: owner)
    XCTAssertEqual(original.initialBackup, .allFiles)
    let old = FolderBackupFile(relativePath: ["old.txt"], size: 1, lastModified: nil)
    let new = FolderBackupFile(relativePath: ["new.txt"], size: 1, lastModified: nil)
    let inventory = FolderBackupInventory(
      files: [old], excludedEntries: 0, skippedSpecialEntries: 0)
    let baseline = try FolderBackupProfile.baseline(for: inventory)
    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
    object["initialBackup"] = InitialBackup.newFilesOnly.rawValue
    object["initialBackupBaseline"] = baseline.map { $0.base64EncodedString() }
    let prepared = try JSONDecoder().decode(
      FolderBackupProfile.self, from: JSONSerialization.data(withJSONObject: object))
    let saved = try store.write([prepared], for: owner, expectedRevision: nil)
    let edited = try prepared.withExclusions("other/").withDateOrganization("NONE")
      .withMediaType(.allFiles).withPaused(false).confirmingDestination(itemID: "folder")
      .withUnmeteredOnly(true)
    XCTAssertEqual(try edited.initialBackupPaths(), Set(baseline))
    let updated = try store.write([edited], for: owner, expectedRevision: saved.revision)
    let plan = try FolderBackupPreparation.plan(
      .init(files: [old, new], excludedEntries: 0, skippedSpecialEntries: 0),
      profile: edited, account: owner)
    XCTAssertEqual(plan.candidates.map(\.source.relativePath), [["new.txt"]])
    XCTAssertThrowsError(
      try store.write([original], for: owner, expectedRevision: updated.revision)
    ) {
      // Replacing the same profile without its baseline would silently broaden it.
      // A deliberate mode change must use the preparation API.
      XCTAssertEqual($0 as? FolderBackupProfileError, .changed)
    }
    object.removeValue(forKey: "initialBackupBaseline")
    XCTAssertThrowsError(
      try JSONDecoder().decode(
        FolderBackupProfile.self, from: JSONSerialization.data(withJSONObject: object)))
  }

  func testRestrictedBackupModesRequireAnAwareReaderAndExplicitModeChange() throws {
    let (library, store) = try fixture()
    let owner = account()
    var selected = try profile(for: owner, paused: true)
    var revision: UUID?
    for mode in [InitialBackup.missingOnly, .skipIdentical, .allFiles] {
      selected = try selected.preparingInitialBackup(mode, account: owner)
      revision = try store.write([selected], for: owner, expectedRevision: revision).revision
      let saved = try XCTUnwrap(store.read(for: owner).profiles.first)
      XCTAssertEqual(saved.initialBackup, mode)
      XCTAssertTrue(saved.paused)
      XCTAssertTrue(saved.needsReview)
      let leaf = try XCTUnwrap(
        FileManager.default.contentsOfDirectory(
          at: library.appendingPathComponent("FolderBackups"), includingPropertiesForKeys: nil
        ).first(where: { $0.pathExtension == "json" }))
      let data = try Data(contentsOf: leaf)
      var record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      XCTAssertEqual(record["version"] as? Int, mode == .allFiles ? 2 : 3)
      if mode != .allFiles {
        record["version"] = 2
        try JSONSerialization.data(withJSONObject: record).write(to: leaf, options: .atomic)
        XCTAssertThrowsError(try store.read(for: owner))
        try data.write(to: leaf, options: .atomic)
      }
      selected = saved
    }
  }

  func testUnmeteredPreferenceUpdateIsRevisionCheckedAndRequiresReview() throws {
    let (_, store) = try fixture()
    let owner = account()
    let selected = try profile(for: owner, paused: true).confirmingDestination(
      itemID: "fixed-folder")
    let saved = try store.write([selected], for: owner, expectedRevision: nil)
    let revision = try XCTUnwrap(saved.revision)

    let enabled = try store.updateUnmeteredOnly(
      true, profileID: selected.id, for: owner, expectedRevision: revision)
    let updated = try XCTUnwrap(enabled.profiles.first)
    XCTAssertTrue(updated.unmeteredOnly)
    XCTAssertTrue(updated.needsReview)
    XCTAssertTrue(updated.paused)
    XCTAssertEqual(updated.destinationItemID, "fixed-folder")
    XCTAssertNotEqual(enabled.revision, revision)

    let unchanged = try store.updateUnmeteredOnly(
      true, profileID: selected.id, for: owner,
      expectedRevision: try XCTUnwrap(enabled.revision))
    XCTAssertEqual(unchanged.revision, enabled.revision)
    XCTAssertThrowsError(
      try store.updateUnmeteredOnly(
        false, profileID: selected.id, for: owner, expectedRevision: revision)
    ) { XCTAssertEqual($0 as? FolderBackupProfileError, .changed) }

    let disabled = try store.updateUnmeteredOnly(
      false, profileID: selected.id, for: owner,
      expectedRevision: try XCTUnwrap(enabled.revision))
    let final = try XCTUnwrap(disabled.profiles.first)
    XCTAssertFalse(final.unmeteredOnly)
    XCTAssertTrue(final.needsReview)
    XCTAssertTrue(final.paused)
  }

  func testAtomicEditsAreVersionedAndAccountCleanupIsIsolated() throws {
    let (library, store) = try fixture()
    let first = account()
    let second = account()
    let starting = try store.read(for: first)
    XCTAssertNil(starting.revision)
    let firstProfile = try profile(for: first)
    let initial = try store.write([firstProfile], for: first, expectedRevision: nil)
    _ = try store.write([profile(for: second)], for: second, expectedRevision: nil)
    let updated = try store.write(
      [profile(for: first, id: firstProfile.id, paused: true)], for: first,
      expectedRevision: initial.revision)
    XCTAssertNotEqual(initial.revision, updated.revision)
    XCTAssertThrowsError(try store.write([], for: first, expectedRevision: initial.revision)) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .changed)
    }
    XCTAssertEqual(try store.read(for: first).profiles.map(\.paused), [true])
    XCTAssertTrue(
      try library.appendingPathComponent("FolderBackups", isDirectory: true)
        .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    try store.removeAccount(first.id)
    try store.removeAccount(first.id)
    XCTAssertTrue(try store.read(for: first).profiles.isEmpty)
    XCTAssertEqual(try store.read(for: second).profiles.count, 1)
  }

  func testSavedCameraRangeReopensOnlyForExactDestinationAndSurvivesFolderEdits() throws {
    let (library, store) = try fixture()
    let first = account()
    let other = account()
    let selected = try profile(for: first)
    let initial = try store.write([selected], for: first, expectedRevision: nil)
    let space = selected.space
    let folder = space.davRoot.appendingPathComponent("Camera")
    let setup = PhotoBackupSetup(
      from: Date(timeIntervalSince1970: 1_767_225_600),
      through: Date(timeIntervalSince1970: 1_767_312_000), timeZoneIdentifier: "UTC",
      dateOrganization: "NONE", mediaType: .photos, unmeteredOnly: true,
      initialBackup: .newFilesOnly,
      baseline: try PhotoBackupBaseline(identifiers: ["synthetic-camera-id"], mediaType: .photos))

    try store.setPhotoBackupSetup(setup, for: first, space: space, folder: folder, itemID: "A")
    let reopened = FolderBackupProfileStore(library: library)
    let updated = try reopened.write(
      [selected.withPaused(true)], for: first, expectedRevision: initial.revision)
    XCTAssertEqual(updated.profiles.map(\.paused), [true])
    XCTAssertEqual(
      try reopened.photoBackupSetup(for: first, space: space, folder: folder, itemID: "A"), setup)
    XCTAssertNil(
      try reopened.photoBackupSetup(for: other, space: space, folder: folder, itemID: "A"))
    XCTAssertNil(
      try reopened.photoBackupSetup(for: first, space: space, folder: folder, itemID: "B"))
    XCTAssertNil(
      try reopened.photoBackupSetup(
        for: first, space: space, folder: space.davRoot.appendingPathComponent("Other"), itemID: "A"
      ))
    let replacedSpace = CloudSpace(
      id: space.id, name: space.name, davRoot: space.davRoot, rootItemID: "replacement-root")
    XCTAssertNil(
      try reopened.photoBackupSetup(
        for: first, space: replacedSpace, folder: folder, itemID: "A"))
    let wrongServer = CloudAccount(
      id: first.id, server: URL(string: "https://other.example.test")!, displayName: "Same ID")
    XCTAssertThrowsError(
      try reopened.photoBackupSetup(for: wrongServer, space: space, folder: folder, itemID: "A"))

    try reopened.setPhotoBackupSetup(nil, for: first, space: space, folder: folder, itemID: "B")
    XCTAssertEqual(
      try reopened.photoBackupSetup(for: first, space: space, folder: folder, itemID: "A"), setup)
    try reopened.setPhotoBackupSetup(nil, for: first, space: space, folder: folder, itemID: "A")
    XCTAssertNil(
      try reopened.photoBackupSetup(for: first, space: space, folder: folder, itemID: "A"))
    XCTAssertEqual(try reopened.read(for: first).profiles.map(\.paused), [true])

    try reopened.setPhotoBackupSetup(setup, for: first, space: space, folder: folder, itemID: "A")
    try reopened.removeAccount(first.id)
    XCTAssertNil(
      try reopened.photoBackupSetup(for: first, space: space, folder: folder, itemID: "A"))
  }

  func testSavedCameraRangeWithoutNetworkPolicyDefaultsToStandard() throws {
    let setup = PhotoBackupSetup(
      from: Date(timeIntervalSince1970: 1_767_225_600),
      through: Date(timeIntervalSince1970: 1_767_312_000), timeZoneIdentifier: "UTC")
    XCTAssertFalse(setup.unmeteredOnly)
    XCTAssertEqual(setup.mediaType, .allFiles)
    XCTAssertEqual(setup.dateOrganization, "YEAR_MONTH")

    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
    object.removeValue(forKey: "initialBackup")
    object.removeValue(forKey: "unmeteredOnly")
    object.removeValue(forKey: "mediaType")
    object.removeValue(forKey: "dateOrganization")
    let legacyData = try JSONSerialization.data(withJSONObject: object)
    let decoded = try JSONDecoder().decode(PhotoBackupSetup.self, from: legacyData)
    XCTAssertEqual(decoded.initialBackup, .allFiles)
    XCTAssertNil(decoded.baseline)
    XCTAssertFalse(decoded.unmeteredOnly)
    XCTAssertEqual(decoded.mediaType, .allFiles)
    XCTAssertEqual(decoded.dateOrganization, "YEAR_MONTH")

    object["unmeteredOnly"] = NSNull()
    let malformedData = try JSONSerialization.data(withJSONObject: object)
    XCTAssertThrowsError(try JSONDecoder().decode(PhotoBackupSetup.self, from: malformedData))

    object.removeValue(forKey: "unmeteredOnly")
    object["mediaType"] = "AUDIO"
    let malformedMediaType = try JSONSerialization.data(withJSONObject: object)
    XCTAssertThrowsError(try JSONDecoder().decode(PhotoBackupSetup.self, from: malformedMediaType))

    object["mediaType"] = NSNull()
    let nullMediaType = try JSONSerialization.data(withJSONObject: object)
    XCTAssertThrowsError(try JSONDecoder().decode(PhotoBackupSetup.self, from: nullMediaType))

    object.removeValue(forKey: "mediaType")
    object["dateOrganization"] = "[UNSUPPORTED]"
    let malformedDateOrganization = try JSONSerialization.data(withJSONObject: object)
    XCTAssertThrowsError(
      try JSONDecoder().decode(PhotoBackupSetup.self, from: malformedDateOrganization))
  }

  func testAProfileCannotMigrateItsBookmarkOrServerWhenTheFolderWasUnchanged() throws {
    let (_, store) = try fixture()
    let first = account()
    let second = account()
    let captured = try profile(for: first)
    XCTAssertThrowsError(try store.write([captured], for: second, expectedRevision: nil)) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .invalidProfile)
    }
    let differentServer = CloudAccount(
      id: first.id, server: URL(string: "https://another.example.test")!, displayName: "Synthetic")
    XCTAssertThrowsError(try store.write([captured], for: differentServer, expectedRevision: nil)) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .invalidProfile)
    }
    XCTAssertNil(try store.read(for: first).revision)
  }

  func testDiscardingUnsafeOrDuplicateProfilesLeavesLastGoodSettingsAvailable() throws {
    let (_, store) = try fixture()
    let account = account()
    let valid = try profile(for: account)
    let saved = try store.write([valid], for: account, expectedRevision: nil)
    let invalidTemplate = try profile(for: account, dateOrganization: "[SECONDS]")
    let outside = try profile(
      for: account, destination: account.server.appendingPathComponent("dav/spaces/other"))
    for replacements in [[valid, valid], [invalidTemplate], [outside]] {
      XCTAssertThrowsError(
        try store.write(replacements, for: account, expectedRevision: saved.revision)
      ) { XCTAssertEqual($0 as? FolderBackupProfileError, .invalidProfile) }
    }
    XCTAssertEqual(try store.read(for: account).profiles.map(\.id), [valid.id])
  }

  func testBackupPlanKeepsProviderRelativeNamesAndUsesUndatedForMissingTimestamps() throws {
    let account = account()
    let folder = SearchFixtures.space.davRoot.appendingPathComponent("Backup files")
    let profile = try profile(for: account, destination: folder)
    let inventory = FolderBackupInventory(
      files: [
        FolderBackupFile(
          relativePath: ["Camera", "夏.jpg"], size: 7,
          lastModified: Date(timeIntervalSince1970: 1_767_225_600)),
        FolderBackupFile(relativePath: ["notes.txt"], size: 0, lastModified: nil),
      ], excludedEntries: 3, skippedSpecialEntries: 1)
    let preparation = try FolderBackupPreparation.plan(
      inventory, profile: profile, account: account)
    XCTAssertEqual(preparation.profileID, profile.id)
    XCTAssertEqual(preparation.excludedEntries, 3)
    XCTAssertEqual(preparation.skippedSpecialEntries, 1)
    XCTAssertEqual(
      preparation.candidates.map(\.destination.path),
      [
        folder.path + "/2026/01/Camera/夏.jpg", folder.path + "/Undated/notes.txt",
      ])
    XCTAssertEqual(preparation.candidates.map(\.usesUndatedFolder), [false, true])
  }

  func testBackupPlanRefusesFolderAndFileCollisionsInEitherOrder() throws {
    let account = account()
    let profile = try profile(for: account, dateOrganization: "NONE")
    let plain = FolderBackupFile(relativePath: ["archive"], size: 1, lastModified: nil)
    let nested = FolderBackupFile(
      relativePath: ["archive", "file.txt"], size: 1, lastModified: nil)
    for items in [[plain, nested], [nested, plain], [plain, plain]] {
      let input = FolderBackupInventory(files: items, excludedEntries: 0, skippedSpecialEntries: 0)
      XCTAssertThrowsError(
        try FolderBackupPreparation.plan(input, profile: profile, account: account)
      ) {
        XCTAssertEqual($0 as? FolderBackupPreparationError, .destinationConflict)
      }
    }
  }

  func testPausedBackupStopsBeforeResolvingProviderPermission() throws {
    let account = account()
    let profile = try profile(for: account, paused: true)
    XCTAssertThrowsError(try FolderBackupPreparation.inspect(profile, account: account)) {
      XCTAssertEqual($0 as? FolderBackupPreparationError, .paused)
    }
  }

  func testAReviewReminderSurvivesRelaunchAndAStaleReviewCannotClearIt() throws {
    let (library, store) = try fixture()
    let first = account()
    let second = account()
    let selected = try profile(for: first).confirmingDestination(itemID: "destination")
    let other = try profile(for: first).confirmingDestination(itemID: "other-destination")
    let saved = try store.write([selected, other], for: first, expectedRevision: nil)
    try store.write([profile(for: second)], for: second, expectedRevision: nil)

    let relaunched = FolderBackupProfileStore(library: library)
    XCTAssertEqual(try relaunched.read(for: first).profiles.map(\.needsReview), [false, false])
    let pending = try store.setReviewRequired(
      true, profileID: selected.id, for: first, expectedRevision: XCTUnwrap(saved.revision))
    XCTAssertEqual(try relaunched.read(for: first).profiles.map(\.needsReview), [true, false])
    XCTAssertEqual(try relaunched.read(for: second).profiles.map(\.needsReview), [false])

    let oldReview = try XCTUnwrap(pending.revision)
    let restarted = try relaunched.setReviewRequired(
      true, profileID: selected.id, for: first, expectedRevision: oldReview)
    XCTAssertNotEqual(restarted.revision, oldReview)
    XCTAssertThrowsError(
      try store.setReviewRequired(
        false, profileID: selected.id, for: first, expectedRevision: oldReview)
    ) { XCTAssertEqual($0 as? FolderBackupProfileError, .changed) }

    try relaunched.setReviewRequired(
      false, profileID: selected.id, for: first, expectedRevision: XCTUnwrap(restarted.revision))
    XCTAssertEqual(try store.read(for: first).profiles.map(\.needsReview), [false, false])
  }

  func testDateOrganizationEditPreservesBindingAndRequiresFreshReview() throws {
    let (_, store) = try fixture()
    let account = account()
    let original = try profile(for: account).confirmingDestination(itemID: "bound-destination")
    let saved = try store.write([original], for: account, expectedRevision: nil)
    let revision = try XCTUnwrap(saved.revision)

    let updated = try store.updateDateOrganization(
      "[YYYY]-[MM]-[DD]", profileID: original.id, for: account, expectedRevision: revision)
    let changed = try XCTUnwrap(updated.profiles.first)
    XCTAssertEqual(changed.dateOrganization, "[YYYY]-[MM]-[DD]")
    XCTAssertTrue(changed.needsReview)
    XCTAssertEqual(changed.id, original.id)
    let sourceEncoder = JSONEncoder()
    sourceEncoder.outputFormatting = [.sortedKeys]
    XCTAssertEqual(
      try sourceEncoder.encode(changed.source), try sourceEncoder.encode(original.source))
    XCTAssertEqual(changed.space, original.space)
    XCTAssertEqual(changed.destination, original.destination)
    XCTAssertEqual(changed.destinationItemID, original.destinationItemID)
    XCTAssertEqual(changed.exclusions, original.exclusions)
    XCTAssertEqual(changed.mediaType, original.mediaType)

    let updatedRevision = try XCTUnwrap(updated.revision)
    XCTAssertThrowsError(
      try store.updateDateOrganization(
        "[SECONDS]", profileID: original.id, for: account, expectedRevision: updatedRevision)
    ) {
      XCTAssertEqual($0 as? BackupPlanningError, .invalidDateTemplate)
    }
    XCTAssertThrowsError(
      try store.updateDateOrganization(
        "[YYYY]/[MM]", profileID: original.id, for: account, expectedRevision: revision)
    ) { XCTAssertEqual($0 as? FolderBackupProfileError, .changed) }
    XCTAssertEqual(
      try store.read(for: account).profiles.first?.dateOrganization, "[YYYY]-[MM]-[DD]")
    XCTAssertTrue(try store.read(for: account).profiles.first?.needsReview == true)
  }

  func testReviewReminderPreservesPauseAndRequiresAConfirmedDestination() throws {
    let (_, store) = try fixture()
    let account = account()
    let legacy = try profile(for: account)
    let saved = try store.write([legacy], for: account, expectedRevision: nil)
    XCTAssertThrowsError(
      try store.setReviewRequired(
        true, profileID: legacy.id, for: account, expectedRevision: XCTUnwrap(saved.revision))
    ) { XCTAssertEqual($0 as? FolderBackupProfileError, .destinationNeedsConfirmation) }

    let confirmed = legacy.confirmingDestination(itemID: "destination")
    let bound = try store.write([confirmed], for: account, expectedRevision: saved.revision)
    let pending = try store.setReviewRequired(
      true, profileID: legacy.id, for: account, expectedRevision: XCTUnwrap(bound.revision))
    let awaitingReview = try XCTUnwrap(pending.profiles.first)
    let paused = try store.write(
      [awaitingReview.withPaused(true)], for: account, expectedRevision: pending.revision)
    let reloaded = try XCTUnwrap(store.read(for: account).profiles.first)
    XCTAssertTrue(reloaded.paused)
    XCTAssertTrue(reloaded.needsReview)
    XCTAssertThrowsError(
      try store.setReviewRequired(
        true, profileID: legacy.id, for: account, expectedRevision: XCTUnwrap(paused.revision))
    ) { XCTAssertEqual($0 as? FolderBackupPreparationError, .paused) }

    let resumed = try store.write(
      [reloaded.withPaused(false)], for: account, expectedRevision: paused.revision)
    let restored = try XCTUnwrap(resumed.profiles.first)
    XCTAssertFalse(restored.paused)
    XCTAssertTrue(restored.needsReview)
    XCTAssertEqual(restored.destinationItemID, confirmed.destinationItemID)
  }

  func testLegacyDestinationCanBeConfirmedWithoutLosingBackupSettings() throws {
    let (_, store) = try fixture()
    let account = account()
    let legacy = try profile(for: account)
    let old = try store.write([legacy], for: account, expectedRevision: nil)
    let restored = try XCTUnwrap(store.read(for: account).profiles.first)
    XCTAssertNil(restored.destinationItemID)
    XCTAssertThrowsError(try FolderBackupPreparation.inspect(restored, account: account)) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .destinationNeedsConfirmation)
    }
    let confirmed = restored.confirmingDestination(itemID: "confirmed-folder").withPaused(true)
    let saved = try store.write([confirmed], for: account, expectedRevision: old.revision)
    let updated = try XCTUnwrap(saved.profiles.first)
    XCTAssertEqual(updated.destinationItemID, "confirmed-folder")
    XCTAssertEqual(updated.destination, restored.destination)
    XCTAssertEqual(updated.id, restored.id)
    XCTAssertEqual(updated.exclusions, restored.exclusions)
    XCTAssertTrue(updated.paused)
    XCTAssertThrowsError(
      try store.write(
        [updated.confirmingDestination(itemID: "")], for: account, expectedRevision: saved.revision)
    ) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .invalidProfile)
    }
    XCTAssertEqual(try store.read(for: account).revision, saved.revision)
  }

  func testExclusionsEditRoundTripsWithoutRebindingAndRequiresFreshReview() throws {
    let (library, store) = try fixture()
    let account = account()
    let selected = try profile(for: account, paused: true)
      .confirmingDestination(itemID: "fixed-folder")
    let other = try profile(for: account)
    let saved = try store.write([selected, other], for: account, expectedRevision: nil)
    let revision = try XCTUnwrap(saved.revision)
    let updated = try store.updateExclusions(
      "*.tmp\nCache/", profileID: selected.id, for: account, expectedRevision: revision)
    let reopened = try FolderBackupProfileStore(library: library).read(for: account)
    let edited = try XCTUnwrap(reopened.profiles.first)
    XCTAssertEqual(edited.exclusions, "*.tmp\nCache/")
    XCTAssertTrue(edited.needsReview)
    XCTAssertEqual(edited.id, selected.id)
    XCTAssertEqual(edited.name, selected.name)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    XCTAssertEqual(try encoder.encode(edited.source), try encoder.encode(selected.source))
    XCTAssertEqual(edited.space, selected.space)
    XCTAssertEqual(edited.destination, selected.destination)
    XCTAssertEqual(edited.destinationItemID, selected.destinationItemID)
    XCTAssertEqual(edited.dateOrganization, selected.dateOrganization)
    XCTAssertEqual(edited.timeZoneIdentifier, selected.timeZoneIdentifier)
    XCTAssertEqual(edited.paused, selected.paused)
    XCTAssertEqual(reopened.profiles[1].id, other.id)
    XCTAssertEqual(reopened.profiles[1].exclusions, other.exclusions)
    XCTAssertEqual(reopened.revision, updated.revision)
    XCTAssertNotEqual(reopened.revision, revision)
    XCTAssertThrowsError(
      try store.updateExclusions(
        "old-editor/", profileID: selected.id, for: account, expectedRevision: revision)
    ) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .changed)
    }
    XCTAssertEqual(try store.read(for: account).revision, updated.revision)
  }

  func testExclusionsEditRejectsInvalidRulesWrongAccountAndMissingProfile() throws {
    let (_, store) = try fixture()
    let account = account()
    let selected = try profile(for: account).confirmingDestination(itemID: "fixed-folder")
    let saved = try store.write([selected], for: account, expectedRevision: nil)
    let revision = try XCTUnwrap(saved.revision)
    XCTAssertThrowsError(
      try store.updateExclusions(
        "../outside", profileID: selected.id, for: account, expectedRevision: revision)
    ) {
      XCTAssertEqual($0 as? BackupPlanningError, .invalidRules)
    }
    for id in [UUID(), selected.id] {
      let destinationAccount = id == selected.id ? self.account() : account
      XCTAssertThrowsError(
        try store.updateExclusions(
          "*.tmp", profileID: id, for: destinationAccount, expectedRevision: revision)
      ) {
        XCTAssertEqual($0 as? FolderBackupProfileError, .changed)
      }
    }
    let unchanged = try XCTUnwrap(store.read(for: account).profiles.first)
    XCTAssertEqual(unchanged.exclusions, selected.exclusions)
    XCTAssertFalse(unchanged.needsReview)
    XCTAssertEqual(try store.read(for: account).revision, revision)
    let unchangedSave = try store.updateExclusions(
      selected.exclusions, profileID: selected.id, for: account, expectedRevision: revision)
    XCTAssertEqual(unchangedSave.revision, revision)
    XCTAssertFalse(try XCTUnwrap(unchangedSave.profiles.first).needsReview)
  }

  func testLegacyRecordReadsWithoutRewriteAndFilterEditUpgradesAtomically() throws {
    let (library, store) = try fixture()
    let owner = account()
    let selected = try profile(for: owner, paused: true).confirmingDestination(
      itemID: "fixed-folder")
    let saved = try store.write([selected], for: owner, expectedRevision: nil)
    let directory = library.appendingPathComponent("FolderBackups", isDirectory: true)
    let leaf = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .first(where: { $0.pathExtension == "json" }))
    var record = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: leaf)) as? [String: Any])
    record["version"] = 1
    var profiles = try XCTUnwrap(record["profiles"] as? [[String: Any]])
    profiles[0].removeValue(forKey: "mediaType")
    record["profiles"] = profiles
    let legacyBytes = try JSONSerialization.data(withJSONObject: record)
    try legacyBytes.write(to: leaf, options: .atomic)
    let legacy = try store.read(for: owner)
    XCTAssertEqual(legacy.profiles.first?.mediaType, .allFiles)
    XCTAssertEqual(try Data(contentsOf: leaf), legacyBytes)
    let revision = try XCTUnwrap(legacy.revision)
    let changed = try store.updateMediaType(
      .photos, profileID: selected.id, for: owner, expectedRevision: revision)
    XCTAssertNotEqual(changed.revision, revision)
    let reloaded = try XCTUnwrap(store.read(for: owner).profiles.first)
    XCTAssertEqual(reloaded.mediaType, .photos)
    XCTAssertTrue(reloaded.paused)
    XCTAssertTrue(reloaded.needsReview)
    XCTAssertEqual(reloaded.destinationItemID, "fixed-folder")
    XCTAssertEqual(reloaded.exclusions, selected.exclusions)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    XCTAssertEqual(try encoder.encode(reloaded.source), try encoder.encode(selected.source))
    let upgraded = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: leaf)) as? [String: Any])
    XCTAssertEqual(upgraded["version"] as? Int, 2)
    XCTAssertThrowsError(
      try store.updateMediaType(
        .videos, profileID: selected.id, for: owner, expectedRevision: revision))
    let unchanged = try store.updateMediaType(
      .photos, profileID: selected.id, for: owner, expectedRevision: XCTUnwrap(changed.revision))
    XCTAssertEqual(unchanged.revision, changed.revision)
    XCTAssertNotNil(saved.revision)
  }

  func testRecordsRejectMissingFilterUnknownVersionAndFilteredLegacyVersion() throws {
    let (library, store) = try fixture()
    let owner = account()
    _ = try store.write([profile(for: owner)], for: owner, expectedRevision: nil)
    let leaf = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(
        at: library.appendingPathComponent("FolderBackups"), includingPropertiesForKeys: nil
      ).first(where: { $0.pathExtension == "json" }))
    let initial = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: leaf)) as? [String: Any])
    for version in [1, 2, 3, 4] {
      var record = initial
      record["version"] = version
      if version == 1 {
        var profiles = try XCTUnwrap(record["profiles"] as? [[String: Any]])
        profiles[0]["mediaType"] = "IMAGE"
        record["profiles"] = profiles
      } else if version == 2 {
        var profiles = try XCTUnwrap(record["profiles"] as? [[String: Any]])
        profiles[0].removeValue(forKey: "mediaType")
        record["profiles"] = profiles
      }
      try JSONSerialization.data(withJSONObject: record).write(to: leaf, options: .atomic)
      XCTAssertThrowsError(try store.read(for: owner)) {
        XCTAssertEqual($0 as? FolderBackupProfileError, .invalidProfile)
      }
    }
  }

  private func account() -> CloudAccount {
    CloudAccount(
      id: UUID().uuidString, server: SearchFixtures.server, displayName: "Synthetic")
  }

  private func fixture() throws -> (URL, FolderBackupProfileStore) {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: library) }
    return (library, FolderBackupProfileStore(library: library))
  }

  private func profile(
    for account: CloudAccount, id: UUID = UUID(), paused: Bool = false,
    dateOrganization: String = "YEAR_MONTH", destination: URL? = nil
  ) throws -> FolderBackupProfile {
    struct SyntheticBookmark: Encodable {
      let version = 1
      let accountID: String
      let server: URL
      let bookmark = Data([1])
    }
    let bytes = try JSONEncoder().encode(
      SyntheticBookmark(accountID: account.id, server: account.server))
    let source = try JSONDecoder().decode(FolderBackupSource.self, from: bytes)
    return FolderBackupProfile(
      id: id, name: "Synthetic folder", source: source, space: SearchFixtures.space,
      destination: destination ?? SearchFixtures.space.davRoot,
      exclusions: "private/", dateOrganization: dateOrganization, timeZoneIdentifier: "Etc/UTC",
      paused: paused)
  }
}
