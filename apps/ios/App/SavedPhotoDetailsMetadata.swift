import CoreFoundation
import Foundation
import ImageIO

struct SavedPhotoDetailsMetadata: Equatable, Sendable {
  let pixelWidth: Int
  let pixelHeight: Int
  let cameraMake: String?
  let cameraModel: String?
  let cameraDate: String?

  static let maximumBytes = 32 * 1_024 * 1_024

  private static let allowedSourceTypes: Set<String> = [
    "public.jpeg", "public.png", "public.heic", "public.heif", "public.tiff",
  ]

  /// Reads metadata only. The caller must supply bytes from an already admitted local copy.
  static func read(from data: Data) -> Self? {
    guard !data.isEmpty, data.count <= maximumBytes,
      let source = CGImageSourceCreateWithData(
        data as CFData,
        [
          kCGImageSourceShouldCache: false,
          kCGImageSourceShouldCacheImmediately: false,
        ] as CFDictionary),
      CGImageSourceGetCount(source) == 1,
      let sourceType = CGImageSourceGetType(source) as String?,
      allowedSourceTypes.contains(sourceType),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = pixelDimension(properties[kCGImagePropertyPixelWidth]),
      let height = pixelDimension(properties[kCGImagePropertyPixelHeight])
    else { return nil }

    let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
    let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
    return Self(
      pixelWidth: width, pixelHeight: height,
      cameraMake: sanitized(tiff?[kCGImagePropertyTIFFMake]),
      cameraModel: sanitized(tiff?[kCGImagePropertyTIFFModel]),
      cameraDate: validatedCameraDate(exif?[kCGImagePropertyExifDateTimeOriginal]))
  }

  private static func pixelDimension(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(),
      number.doubleValue.rounded(.towardZero) == number.doubleValue,
      (1...100_000).contains(number.doubleValue)
    else { return nil }
    return number.intValue
  }

  private static func sanitized(_ value: Any?) -> String? {
    guard let raw = value as? String, raw.utf8.count <= 512 else { return nil }
    let result = raw.unicodeScalars
      .filter { !CharacterSet.controlCharacters.contains($0) }
      .reduce(into: "") { $0.unicodeScalars.append($1) }
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !result.isEmpty, result.unicodeScalars.count <= 80 else { return nil }
    return result
  }

  private static func validatedCameraDate(_ value: Any?) -> String? {
    guard let raw = value as? String, raw.utf8.count == 19 else { return nil }
    let bytes = Array(raw.utf8)
    guard bytes[4] == 58, bytes[7] == 58, bytes[10] == 32, bytes[13] == 58, bytes[16] == 58,
      bytes.enumerated().allSatisfy({
        [4, 7, 10, 13, 16].contains($0.offset) || (48...57).contains($0.element)
      })
    else { return nil }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let year = integer(bytes[0...3])
    let month = integer(bytes[5...6])
    let day = integer(bytes[8...9])
    let hour = integer(bytes[11...12])
    let minute = integer(bytes[14...15])
    let second = integer(bytes[17...18])
    guard year > 0,
      let date = calendar.date(
        from: DateComponents(
          year: year, month: month, day: day, hour: hour, minute: minute, second: second)),
      componentsMatch(
        calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date),
        year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    else { return nil }
    return raw
  }

  private static func integer(_ bytes: ArraySlice<UInt8>) -> Int {
    bytes.reduce(into: 0) { value, byte in value = value * 10 + Int(byte - 48) }
  }

  private static func componentsMatch(
    _ components: DateComponents, year: Int, month: Int, day: Int,
    hour: Int, minute: Int, second: Int
  ) -> Bool {
    components.year == year && components.month == month && components.day == day
      && components.hour == hour && components.minute == minute && components.second == second
  }
}
