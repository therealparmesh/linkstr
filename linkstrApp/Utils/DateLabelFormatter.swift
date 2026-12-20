import Foundation

enum DateLabelFormatter {
  private static let timeFormatter = formatter("h:mm a")
  private static let weekdayFormatter = formatter("EEE")
  private static let weekdayTimeFormatter = formatter("EEE h:mm a")
  private static let monthDayFormatter = formatter("MMM d")
  private static let monthDayTimeFormatter = formatter("MMM d h:mm a")
  private static let shortDateFormatter = shortDate(time: .none)
  private static let shortDateTimeFormatter = shortDate(time: .short)

  private static func formatter(_ template: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = .autoupdatingCurrent
    formatter.setLocalizedDateFormatFromTemplate(template)
    return formatter
  }

  private static func shortDate(time: DateFormatter.Style) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = .autoupdatingCurrent
    formatter.dateStyle = .short
    formatter.timeStyle = time
    return formatter
  }

  static func listTimestamp(for date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
    timestamp(for: date, now: now, calendar: calendar, includeTime: false)
  }

  static func messageTimestamp(for date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
    timestamp(for: date, now: now, calendar: calendar, includeTime: true)
  }

  private static func timestamp(for date: Date, now: Date, calendar: Calendar, includeTime: Bool) -> String {
    if calendar.isDate(date, inSameDayAs: now) {
      return timeFormatter.string(from: date)
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
      calendar.isDate(date, inSameDayAs: yesterday)
    {
      return includeTime ? "yesterday, \(timeFormatter.string(from: date))" : "yesterday"
    }
    if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) {
      return (includeTime ? weekdayTimeFormatter : weekdayFormatter).string(from: date)
    }
    if calendar.isDate(date, equalTo: now, toGranularity: .year) {
      return (includeTime ? monthDayTimeFormatter : monthDayFormatter).string(from: date)
    }
    return (includeTime ? shortDateTimeFormatter : shortDateFormatter).string(from: date)
  }
}

extension Date {
  var linkstrListTimestampLabel: String {
    DateLabelFormatter.listTimestamp(for: self)
  }

  var linkstrActivityTimestampLabel: String {
    let age = Date.now.timeIntervalSince(self)
    if age >= 0 && Calendar.current.isDateInToday(self) {
      if age < 60 { return "now" }
      if age < 3_600 { return "\(Int(age / 60))m" }
      return "\(Int(age / 3_600))h"
    }
    return linkstrListTimestampLabel
  }

  var linkstrMessageTimestampLabel: String {
    DateLabelFormatter.messageTimestamp(for: self)
  }
}
