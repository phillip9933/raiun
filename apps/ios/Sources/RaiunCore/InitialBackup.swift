public enum InitialBackup: String, Codable, CaseIterable, Sendable {
  case allFiles = "ALL_FILES"
  case newFilesOnly = "NEW_FILES_ONLY"
  case skipIdentical = "SKIP_IDENTICAL"
  case missingOnly = "MISSING_ONLY"
}
