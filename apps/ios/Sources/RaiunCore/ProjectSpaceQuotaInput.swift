import Foundation

/// Converts a project Space quota entered in GiB to an exact whole-byte value.
public enum ProjectSpaceQuotaInput {
  private static let bytesPerGiB: Int64 = 1_073_741_824
  private static let maximumInputLength = 128

  /// Parses a positive GiB amount, allowing a decimal point or decimal comma.
  /// Exponents follow decimal notation. Values that do not resolve to whole bytes are rejected.
  public static func bytes(from input: String) -> Int64? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= maximumInputLength else { return nil }

    let normalized: String
    if trimmed.contains(",") {
      guard !trimmed.contains("."), trimmed.filter({ $0 == "," }).count == 1 else { return nil }
      normalized = trimmed.replacingOccurrences(of: ",", with: ".")
    } else {
      normalized = trimmed
    }

    guard let parts = decimalParts(normalized), parts.significand.first != "-" else { return nil }
    let significandDigits = parts.significand.dropFirst(parts.significand.first == "+" ? 1 : 0)
    let components = significandDigits.split(separator: ".", omittingEmptySubsequences: false)
    guard components.count <= 2 else { return nil }
    let wholeDigits = String(components[0])
    let fractionDigits = components.count == 2 ? String(components[1]) : ""
    let digits = wholeDigits + fractionDigits
    guard digits.utf8.allSatisfy({ (48...57).contains($0) }), !digits.isEmpty
    else { return nil }

    let decimalPosition = wholeDigits.count + parts.exponent
    var whole: String
    var fraction: String
    if decimalPosition <= 0 {
      guard decimalPosition >= -30 else { return nil }
      whole = "0"
      fraction = String(repeating: "0", count: -decimalPosition) + digits
    } else if decimalPosition >= digits.count {
      guard decimalPosition - digits.count <= 19 else { return nil }
      whole = digits + String(repeating: "0", count: decimalPosition - digits.count)
      fraction = ""
    } else {
      whole = String(digits.prefix(decimalPosition))
      fraction = String(digits.suffix(digits.count - decimalPosition))
    }

    while fraction.last == "0" { fraction.removeLast() }
    guard fraction.count <= 30,
      let wholeUnits = UInt64(whole.isEmpty ? "0" : whole),
      wholeUnits <= UInt64(Int64.max / bytesPerGiB)
    else { return nil }

    let (wholeBytes, overflow) = Int64(wholeUnits).multipliedReportingOverflow(by: bytesPerGiB)
    guard !overflow else { return nil }

    let fractionalBytes: Int64
    if fraction.isEmpty {
      fractionalBytes = 0
    } else {
      guard let amount = Decimal(string: "0." + fraction, locale: Locale(identifier: "en_US_POSIX"))
      else { return nil }
      var product = Decimal()
      var amountValue = amount
      var unitValue = Decimal(bytesPerGiB)
      guard NSDecimalMultiply(&product, &amountValue, &unitValue, .plain) == .noError else {
        return nil
      }
      var integral = Decimal()
      NSDecimalRound(&integral, &product, 0, .down)
      guard integral == product else { return nil }
      fractionalBytes = NSDecimalNumber(decimal: integral).int64Value
    }

    let (result, resultOverflow) = wholeBytes.addingReportingOverflow(fractionalBytes)
    guard !resultOverflow, result > 0 else { return nil }
    return result
  }

  /// Formats bytes as an exact, locale-independent GiB value suitable for prefill.
  public static func gibibytes(for bytes: Int64) -> String {
    guard bytes > 0 else { return "0" }
    let whole = bytes / bytesPerGiB
    var remainder = bytes % bytesPerGiB
    guard remainder != 0 else { return String(whole) }

    var fraction = ""
    for _ in 0..<30 {
      remainder *= 10
      fraction.append(String(remainder / bytesPerGiB))
      remainder %= bytesPerGiB
      if remainder == 0 { break }
    }
    while fraction.last == "0" { fraction.removeLast() }
    return "\(whole).\(fraction)"
  }

  private static func decimalParts(_ value: String) -> (significand: String, exponent: Int)? {
    let exponentParts = value.lowercased().split(separator: "e", omittingEmptySubsequences: false)
    guard exponentParts.count <= 2 else { return nil }
    let exponent: Int
    if exponentParts.count == 2 {
      guard let parsed = Int(exponentParts[1]), (-128...128).contains(parsed) else { return nil }
      exponent = parsed
    } else {
      exponent = 0
    }
    return (String(exponentParts[0]), exponent)
  }
}
