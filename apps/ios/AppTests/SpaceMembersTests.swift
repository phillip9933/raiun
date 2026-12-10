#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class SpaceMembersTests: XCTestCase {
    func testOnlyExplicitProjectSelectionOffersContextAndSampleNeverAuthorizes() async throws {
      let h = MembersHarness()
      for hint in [nil, false] as [Bool?] {
        h.replace(space: h.makeSpace(project: hint))
        XCTAssertNil(h.store.spaceMembersContext())
      }
      h.replace(space: h.space, sample: true)
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      do {
        _ = try await h.store.checkedSpaceMembers(
          context: context, sceneIsActive: { true },
          authorization: {
            XCTFail("Sample account acquired a credential")
            return .bearer("synthetic")
          },
          list: { _ in
            XCTFail("Sample account entered network")
            throw CloudError.network
          })
        XCTFail("Sample account admitted")
      } catch { XCTAssertEqual(error as? SpaceMembersError, .sampleAccount) }
      XCTAssertThrowsError(
        try h.store.spaceMembersServices(context: context, sceneIsActive: { true }))
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertNil(AppStore().spaceMembersContext())
    }

    func testInactiveEpochAndByteDifferentSpaceOrAccountNeverAuthorize() async throws {
      let h = MembersHarness()
      let original = try XCTUnwrap(h.store.spaceMembersContext())
      let contexts = [
        SpaceMembersContext(
          session: AccountSearchContext(account: h.account, generation: UUID()), space: h.space),
        SpaceMembersContext(session: original.session, space: h.makeSpace(name: "Cafe\u{0301}")),
        SpaceMembersContext(session: original.session, space: h.makeSpace(rootID: "different")),
        SpaceMembersContext(
          session: original.session,
          space: h.makeSpace(root: URL(string: "https://members.example.test/dav/spaces/other")!)),
        SpaceMembersContext(
          session: AccountSearchContext(
            account: SavedAccount(
              id: "cafe\u{0301}", server: h.account.server,
              username: h.account.username, displayName: h.account.displayName),
            generation: original.session.generation), space: h.space),
      ]
      for context in contexts {
        XCTAssertFalse(h.store.spaceMembersContextIsCurrent(context))
        try await assertRefused(h, context: context)
      }
      h.active = false
      try await assertRefused(h, context: original)
      h.active = true
      h.replace(space: h.makeSpace(rootID: "new-root"))
      XCTAssertFalse(h.store.spaceMembersContextIsCurrent(original))
      try await assertRefused(h, context: original)
    }

    func testSuspendedAuthorizationRechecksSceneAndScopeBeforeNetwork() async throws {
      for changeScope in [false, true] {
        let h = MembersHarness()
        let context = try XCTUnwrap(h.store.spaceMembersContext())
        let gate = MembersGate<AccessCredential>()
        addTeardownBlock { await gate.release(.bearer("synthetic")) }
        let work = Task {
          try await h.store.checkedSpaceMembers(
            context: context, sceneIsActive: { h.active },
            authorization: { await gate.value() },
            list: { _ in
              XCTFail("Retired authorization entered network")
              throw CloudError.network
            })
        }
        try await membersWait { await gate.entered() }
        if changeScope {
          h.replace(space: h.makeSpace(rootID: "new-root"))
        } else {
          h.active = false
        }
        await gate.release(.bearer("synthetic"))
        do {
          _ = try await work.value
          XCTFail("Retired authorization returned")
        } catch {
          if changeScope {
            XCTAssertEqual(error as? SpaceMembersError, .unavailable)
          } else {
            XCTAssertTrue(error is CancellationError)
          }
        }
      }
    }

    func testLateNetworkSuccessAndErrorCannotReturnAfterScopeOrSceneRetires() async throws {
      for changeScope in [false, true] {
        let h = MembersHarness()
        let context = try XCTUnwrap(h.store.spaceMembersContext())
        let gate = MembersGate<SpaceMembersListing>()
        let rows = h.listing()
        addTeardownBlock { await gate.release(rows) }
        let work = Task {
          try await h.store.checkedSpaceMembers(
            context: context, sceneIsActive: { h.active }, authorization: { .bearer("synthetic") },
            list: { _ in
              let result = await gate.value()
              if changeScope { throw CloudError.http(403) }
              return result
            })
        }
        try await membersWait { await gate.entered() }
        if changeScope {
          h.replace(space: h.makeSpace(rootID: "new-root"))
        } else {
          h.active = false
        }
        await gate.release(rows)
        do {
          _ = try await work.value
          XCTFail("Retired metadata returned")
        } catch {
          if changeScope {
            XCTAssertEqual(error as? SpaceMembersError, .unavailable)
          } else {
            XCTAssertTrue(error is CancellationError)
          }
        }
      }
    }

    func testPreCancelledReadNeverAcquiresCredential() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let work = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await h.store.checkedSpaceMembers(
          context: context, sceneIsActive: { true },
          authorization: {
            XCTFail("Cancelled read acquired credential")
            return .bearer("synthetic")
          },
          list: { _ in
            XCTFail("Cancelled read entered network")
            throw CloudError.network
          })
      }
      do {
        _ = try await work.value
        XCTFail("Cancelled read returned metadata")
      } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testReturnedAccountAndEverySpaceScopeFieldMustMatchBeforePublication() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let wrong = [
        h.listing(accountID: "different"), h.listing(space: h.makeSpace(id: "different")),
        h.listing(space: h.makeSpace(name: "Cafe\u{0301}")),
        h.listing(space: h.makeSpace(rootID: "different")),
        h.listing(
          space: h.makeSpace(root: URL(string: "https://foreign.invalid/dav/spaces/root")!)),
      ]
      for rows in wrong {
        do {
          _ = try await h.store.checkedSpaceMembers(
            context: context, sceneIsActive: { true }, authorization: { .bearer("synthetic") },
            list: { _ in rows })
          XCTFail("Foreign listing returned")
        } catch { XCTAssertEqual(error as? SpaceMembersError, .unavailable) }
        let model = SpaceMembersController()
        model.enterActiveScene()
        await model.load(context: context, using: h.services { rows })?.value
        XCTAssertEqual(model.phase, .unavailable)
        XCTAssertNil(model.listing)
      }
      // The real client returns a freshly checked Space without a cached UI discovery hint.
      let fresh = h.listing(space: h.makeSpace(project: nil))
      XCTAssertTrue(context.accepts(fresh))
    }

    func testLoadingCancelRefreshEmptyAndSafeFailureAreDistinct() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let model = SpaceMembersController()
      model.enterActiveScene()
      await model.load(context: context, using: h.services { h.listing() })?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertEqual(model.listing?.members.count, 1)
      let gate = MembersGate<SpaceMembersListing>()
      let oldRows = h.listing()
      addTeardownBlock { await gate.release(oldRows) }
      let old = model.load(context: context, using: h.services { await gate.value() })
      XCTAssertEqual(model.phase, .loading)
      XCTAssertNil(model.listing)
      try await membersWait { await gate.entered() }
      XCTAssertNil(model.load(context: context, using: h.services { h.listing() }))
      model.cancel()
      XCTAssertEqual(model.phase, .cancelled)
      await model.load(context: context, using: h.services { h.listing(empty: true) })?.value
      await gate.release(oldRows)
      await old?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(try XCTUnwrap(model.listing).members.isEmpty)
      await model.load(
        context: context,
        using: h.services {
          throw NSError(
            domain: "PrivateSynthetic", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Do not expose response details"])
        })?.value
      XCTAssertEqual(model.phase, .failed)
      XCTAssertNil(model.listing)
      XCTAssertEqual(
        model.failure,
        "Space members could not be checked. Check your connection and account, then refresh.")
    }

    func testStorePublicationAndReentrantInvalidationClearLoadedAndLoadingMetadata() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let model = SpaceMembersController()
      model.enterActiveScene()
      let real = try h.store.spaceMembersServices(context: context, sceneIsActive: { h.active })
      await model.load(
        context: context,
        using: SpaceMembersServices(
          current: real.current, invalidations: real.invalidations, list: { h.listing() }))?.value
      XCTAssertNotNil(model.listing)
      h.replace(space: h.space)
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.listing)
      XCTAssertFalse(model.sceneIsActive)
      model.enterActiveScene()
      XCTAssertFalse(model.sceneIsActive)
      let reentrant = SpaceMembersController()
      reentrant.enterActiveScene()
      let observer = reentrant.objectWillChange.sink {
        if reentrant.phase == .loading { reentrant.invalidate() }
      }
      XCTAssertNil(
        reentrant.load(
          context: context,
          using: h.services {
            XCTFail("Synchronous closure during loading must prevent service work")
            return h.listing()
          }))
      XCTAssertEqual(reentrant.phase, .unavailable)
      observer.cancel()
    }

    func testControllerInvalidationRejectsUncooperativeLateResultAndLoadedReentry() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let model = SpaceMembersController()
      model.enterActiveScene()
      let gate = MembersGate<SpaceMembersListing>()
      let rows = h.listing()
      addTeardownBlock { await gate.release(rows) }
      let pending = model.load(context: context, using: h.services { await gate.value() })
      try await membersWait { await gate.entered() }
      model.invalidate()
      await gate.release(rows)
      await pending?.value
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.listing)
      let reentrant = SpaceMembersController()
      reentrant.enterActiveScene()
      let observer = reentrant.objectWillChange.sink {
        if reentrant.phase == .loaded { reentrant.invalidate() }
      }
      await reentrant.load(context: context, using: h.services { rows })?.value
      XCTAssertEqual(reentrant.phase, .unavailable)
      XCTAssertNil(reentrant.listing)
      observer.cancel()
    }

    func testMemberAndRoleFallbacksNeverPrintOpaqueIdentifiers() {
      let h = MembersHarness()
      let unnamed = SpaceMember(
        id: "entry", identityID: "opaque-member-id", name: "opaque-member-id",
        kind: .group, roles: ["opaque-role-id", "known-role"])
      let listing = SpaceMembersListing(
        accountID: h.account.id, space: h.space, members: [unnamed],
        allowedRoles: [SpaceMemberRole(id: "known-role", name: "Can view <plain>")],
        allowedActions: ["unused-mutation-annotation"])
      XCTAssertEqual(SpaceMemberLabels.name(unnamed), "Unnamed group")
      XCTAssertEqual(
        SpaceMemberLabels.roles(unnamed, in: listing),
        ["Role name unavailable", "Can view <plain>"])
      XCTAssertEqual(SpaceMemberLabels.name(h.member), "Name <literal>")
    }

    func testStaleInvitationConfirmCannotSubmitReplacementReview() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let listing = SpaceMembersListing(
        accountID: h.account.id, space: h.space, members: [],
        allowedRoles: [SpaceMemberRole(id: "reader", name: "Can view")],
        allowedActions: ["libre.graph/driveItem/permissions/create"], server: h.account.server,
        inviteRecipientCounts: [:])
      let directory = SpaceMemberInviteDirectoryClient(
        account: CloudAccount(id: h.account.id, server: h.account.server, displayName: "Synthetic"),
        transport: InvitationDirectoryFixture())
      var sent = [String]()
      let services = SpaceMembersServices(
        current: { true }, invalidations: h.changes.eraseToAnyPublisher(), list: { listing },
        invitation: SpaceMemberInvitationServices(
          search: { rows, query, kind in
            try await directory.search(
              query: query, kind: kind, in: rows, credential: .bearer("synthetic"),
              requireCurrent: {})
          },
          send: { plan in
            sent.append(plan.recipient.id)
            return listing
          }))
      let model = SpaceMembersController()
      model.enterActiveScene()
      await model.load(context: context, using: services)?.value
      model.openInvitation()
      model.editInvitation(query: "Everyone", kind: .group)
      model.searchInvitation(context: context, using: services)
      try await membersWait { model.draft?.results?.count == 2 }
      let firstDraft = try XCTUnwrap(model.draft)
      let results = try XCTUnwrap(firstDraft.results)
      let role = try XCTUnwrap(model.invitationRoles.first)
      model.selectInvitationRecipient(results[0], draftID: firstDraft.id)
      model.selectInvitationRole(role, draftID: firstDraft.id)
      XCTAssertNil(model.draft?.role)
      model.selectInvitationRole(role, draftID: try XCTUnwrap(model.draft?.id))
      model.reviewInvitation(draftID: try XCTUnwrap(model.draft?.id))
      let firstReview = try XCTUnwrap(model.draft?.review?.id)
      model.editInvitationReview(reviewID: firstReview)
      model.selectInvitationRecipient(results[1], draftID: try XCTUnwrap(model.draft?.id))
      model.selectInvitationRole(role, draftID: try XCTUnwrap(model.draft?.id))
      model.reviewInvitation(draftID: try XCTUnwrap(model.draft?.id))
      let secondReview = try XCTUnwrap(model.draft?.review?.id)
      XCTAssertNotEqual(firstReview, secondReview)

      model.sendInvitation(reviewID: firstReview, context: context, using: services)
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertEqual(model.draft?.review?.id, secondReview)
      XCTAssertTrue(sent.isEmpty)
      model.sendInvitation(reviewID: secondReview, context: context, using: services)
      try await membersWait { model.invitationSent }
      XCTAssertEqual(sent, [results[1].id])
    }

    func testRemovalReviewAndConfirmationSendOnlyOneGrant() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let listing = h.removalListing()
      let member = try XCTUnwrap(listing.members.first)
      var grants = [Data]()
      let services = SpaceMembersServices(
        current: { h.active }, invalidations: h.changes.eraseToAnyPublisher(), list: { listing },
        removeMember: { reviewed in
          grants.append(reviewed.member.key)
          return h.removalListing(empty: true)
        })
      let model = SpaceMembersController()
      model.enterActiveScene()
      await model.load(context: context, using: services)?.value

      let review = try XCTUnwrap(model.prepareRemoval(member: member))
      XCTAssertTrue(grants.isEmpty)
      let submitted = try XCTUnwrap(model.removeMember(review, context: context, using: services))
      XCTAssertEqual(model.phase, .removing)
      XCTAssertTrue(model.isMutating)
      XCTAssertNil(model.removeMember(review, context: context, using: services))
      await submitted.value

      XCTAssertEqual(grants, [member.key])
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.memberRemoved)
      XCTAssertTrue(model.listing?.members.isEmpty == true)
      XCTAssertNil(model.prepareRemoval(member: member))
    }

    func testUnavailableRemovalAndUncertainRemovalCannotSendAgainUntilRefresh() async throws {
      let h = MembersHarness()
      let context = try XCTUnwrap(h.store.spaceMembersContext())
      let listing = h.removalListing()
      let member = try XCTUnwrap(listing.members.first)
      var sends = 0
      let services = SpaceMembersServices(
        current: { h.active }, invalidations: h.changes.eraseToAnyPublisher(),
        list: { h.removalListing(canRemove: h.hasRemovalPermission) },
        removeMember: { _ in
          sends += 1
          throw SpaceMemberRemovalError.outcomeUncertain
        })
      let model = SpaceMembersController()
      model.enterActiveScene()
      await model.load(context: context, using: services)?.value
      XCTAssertNil(model.prepareRemoval(member: member))
      XCTAssertEqual(sends, 0)

      h.hasRemovalPermission = true
      await model.load(context: context, using: services)?.value
      let review = try XCTUnwrap(model.prepareRemoval(member: member))
      let submitted = try XCTUnwrap(model.removeMember(review, context: context, using: services))
      await submitted.value
      XCTAssertEqual(model.phase, .failed)
      XCTAssertFalse(model.memberRemoved)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.removeMember(review, context: context, using: services))
      XCTAssertEqual(sends, 1)
    }

    private func assertRefused(_ h: MembersHarness, context: SpaceMembersContext) async throws {
      do {
        _ = try await h.store.checkedSpaceMembers(
          context: context, sceneIsActive: { h.active },
          authorization: {
            XCTFail("Invalid scope acquired a credential")
            return .bearer("synthetic")
          },
          list: { _ in
            XCTFail("Invalid scope entered network")
            throw CloudError.network
          })
        XCTFail("Invalid scope admitted")
      } catch { XCTAssertTrue(error is SpaceMembersError || error is CancellationError) }
    }
  }

  @MainActor
  private final class MembersHarness {
    let store = AppStore()
    let account = SavedAccount(
      id: "caf\u{e9}", server: URL(string: "https://members.example.test")!,
      username: "synthetic", displayName: "Synthetic account")
    var active = true
    var hasRemovalPermission = false
    let changes = PassthroughSubject<Void, Never>()
    var space: CloudSpace { makeSpace() }
    var member: SpaceMember {
      SpaceMember(
        id: "entry", identityID: "member", name: "Name <literal>", kind: .user, roles: ["reader"])
    }
    init() { replace(space: space) }
    func makeSpace(
      id: String = "project", name: String = "Caf\u{e9}", rootID: String = "root",
      root: URL = URL(string: "https://members.example.test/dav/spaces/root")!,
      project: Bool? = true
    ) -> CloudSpace {
      CloudSpace(id: id, name: name, davRoot: root, rootItemID: rootID, isProject: project)
    }
    func replace(space: CloudSpace, sample: Bool = false) {
      store.adoptUITest(account: account, space: space, items: [], sampleMode: sample)
    }
    func listing(
      accountID: String? = nil, space: CloudSpace? = nil, empty: Bool = false
    ) -> SpaceMembersListing {
      SpaceMembersListing(
        accountID: accountID ?? account.id, space: space ?? self.space,
        members: empty ? [] : [member],
        allowedRoles: [SpaceMemberRole(id: "reader", name: "Can view")], allowedActions: nil)
    }
    func removalListing(canRemove: Bool = true, empty: Bool = false) -> SpaceMembersListing {
      let viewerID = "a8d5fe5e-96e3-418d-825b-534dbdf22b99"
      let member = SpaceMember(
        id: "grant-101", identityID: "member-101", name: "Sam Jones", kind: .user,
        roles: [viewerID], hasDirectOrdinaryIdentity: true, hasUnambiguousRemovalIdentity: true)
      return SpaceMembersListing(
        accountID: account.id, space: space, members: empty ? [] : [member],
        allowedRoles: [SpaceMemberRole(id: viewerID, name: "Can view")],
        allowedActions: canRemove ? ["libre.graph/driveItem/permissions/delete"] : [],
        server: account.server,
        inviteRecipientCounts: empty ? [:] : [Data(member.identityID.utf8): 1],
        permissionKeys: empty ? [] : [member.key])
    }

    func services(
      _ list: @escaping @MainActor () async throws -> SpaceMembersListing
    ) -> SpaceMembersServices {
      SpaceMembersServices(
        current: { self.active }, invalidations: changes.eraseToAnyPublisher(), list: list)
    }
  }

  private struct InvitationDirectoryFixture: HTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      let body = Data(
        #"{"value":[{"id":"first","displayName":"First group"},{"id":"second","displayName":"Second group"}]}"#
          .utf8)
      return HTTPResponse(status: 200, body: body, url: request.url)
    }
  }

  private actor MembersGate<Value: Sendable> {
    private var didEnter = false
    private var continuation: CheckedContinuation<Value, Never>?
    func value() async -> Value {
      didEnter = true
      return await withCheckedContinuation { continuation = $0 }
    }
    func entered() -> Bool { didEnter }
    func release(_ value: Value) {
      continuation?.resume(returning: value)
      continuation = nil
    }
  }

  @MainActor
  private func membersWait(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await ready()) {
      guard ContinuousClock.now < deadline else { throw MembersWaitError.timeout }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  private enum MembersWaitError: Error { case timeout }
#endif
