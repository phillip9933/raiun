#if DEBUG
  import Foundation
  import RaiunCore

  extension AppStore {
    // DEV-LIMIT(IOS-001): Synthetic data for opt-in Debug UI tests only. No network or Keychain use.
    func installUITestFixtures() {
      let server = URL(string: "https://cloud.example.invalid")!
      let root = server.appendingPathComponent("dav/spaces/personal/", isDirectory: true)
      let account = SavedAccount(
        id: "11111111-1111-4111-8111-111111111111",
        server: server, username: "alex", displayName: "Alex Morgan")
      let space = CloudSpace(id: "personal", name: "Personal", davRoot: root, rootItemID: "root")
      let fixtureItems = [
        CloudItem(
          id: "documents", name: "Documents", url: root.appendingPathComponent("Documents/"),
          isFolder: true,
          size: nil, modifiedAt: nil, etag: nil),
        CloudItem(
          id: "photos", name: "Photos", url: root.appendingPathComponent("Photos/"), isFolder: true,
          size: nil, modifiedAt: nil, etag: nil),
        CloudItem(
          id: "project-plan", name: "Project plan.pdf",
          url: root.appendingPathComponent("Project plan.pdf"), isFolder: false,
          size: 2_400_000, modifiedAt: nil, etag: "\"fixture-1\""),
        CloudItem(
          id: "travel-photo", name: "Autumn in Kyoto.jpg",
          url: root.appendingPathComponent("Autumn in Kyoto.jpg"), isFolder: false,
          size: 5_100_000, modifiedAt: nil, etag: "\"fixture-2\""),
        CloudItem(
          id: "notes", name: "Meeting notes – November.txt",
          url: root.appendingPathComponent("Meeting notes.txt"), isFolder: false,
          size: 8_600, modifiedAt: nil, etag: "\"fixture-3\""),
      ]
      adoptUITest(account: account, space: space, items: fixtureItems)
    }
  }
#endif
