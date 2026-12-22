import XCTest

@testable import linkstr

final class DateLabelFormatterTests: XCTestCase {
  func testYesterdayAndSameDayTimestampsRespectCalendarTimeZone() throws {
    var chicago = Calendar(identifier: .gregorian)
    chicago.locale = Locale(identifier: "en_US")
    chicago.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Chicago"))
    let day = try XCTUnwrap(chicago.date(from: DateComponents(year: 2023, month: 3, day: 12, hour: 1)))
    let now = try XCTUnwrap(chicago.date(from: DateComponents(year: 2023, month: 3, day: 13, minute: 5)))
    XCTAssertEqual(DateLabelFormatter.listTimestamp(for: day, now: now, calendar: chicago), "yesterday")
    let yesterdayMessage = DateLabelFormatter.messageTimestamp(for: day, now: now, calendar: chicago)
    XCTAssertTrue(yesterdayMessage.hasPrefix("yesterday, "), yesterdayMessage)
    XCTAssertTrue(yesterdayMessage.contains("1:00"), yesterdayMessage)

    var tokyo = Calendar(identifier: .gregorian)
    tokyo.locale = Locale(identifier: "en_US")
    tokyo.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
    let sameDayChicago = DateLabelFormatter.listTimestamp(for: now, now: now, calendar: chicago)
    let sameDayTokyo = DateLabelFormatter.listTimestamp(for: now, now: now, calendar: tokyo)
    XCTAssertTrue(sameDayChicago.contains("12:05"), sameDayChicago)
    XCTAssertTrue(sameDayTokyo.contains("2:05"), sameDayTokyo)
  }
}
