import Foundation

enum DateLabelFormatter {
  static func listTimestamp(
    for date: Date,
    now: Date = .now,
    calendar: Calendar = .autoupdatingCurrent
  ) -> String {
    timestamp(for: date, now: now, calendar: calendar, includeTime: false)
  }

  static func messageTimestamp(
    for date: Date,
    now: Date = .now,
    calendar: Calendar = .autoupdatingCurrent
  ) -> String {
    timestamp(for: date, now: now, calendar: calendar, includeTime: true)
  }

  private static func timestamp(for date: Date, now: Date, calendar: Calendar, includeTime: Bool) -> String {
    let locale = calendar.locale ?? .autoupdatingCurrent
    let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    if calendar.isDate(date, inSameDayAs: now) {
      return date.formatted(style.hour().minute())
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
      calendar.isDate(date, inSameDayAs: yesterday)
    {
      return includeTime ? "yesterday, \(date.formatted(style.hour().minute()))" : "yesterday"
    }
    if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) {
      return date.formatted(
        includeTime ? style.weekday(.abbreviated).hour().minute() : style.weekday(.abbreviated))
    }
    if calendar.isDate(date, equalTo: now, toGranularity: .year) {
      return date.formatted(
        includeTime
          ? style.month(.abbreviated).day().hour().minute()
          : style.month(.abbreviated).day())
    }
    return date.formatted(
      Date.FormatStyle(
        date: .numeric,
        time: includeTime ? .shortened : .omitted,
        locale: locale,
        calendar: calendar,
        timeZone: calendar.timeZone
      )
    )
  }
}

extension Date {
  var linkstrListTimestampLabel: String {
    DateLabelFormatter.listTimestamp(for: self)
  }

  var linkstrActivityTimestampLabel: String {
    let age = Date.now.timeIntervalSince(self)
    if age >= 0 && Calendar.autoupdatingCurrent.isDateInToday(self) {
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
