import XCTest
@testable import CompanionCore

/// 备用的新对话页：预先领的标识（TabList.reserveID / append(reserved:) / dropReserved）和能不能用（NewTabSpare.staleness）。
final class NewTabSpareTests: XCTestCase {
    private let home = URL(string: "https://chatgpt.com/")!

    /// 预先领的标识不在列表里、不算上限、不选中；放进来时在最右、选中项不变；之后发的标识接着往上数。
    func testAReservedIDStaysOutOfTheListUntilAppended() {
        var list = TabList(capacity: 2)
        let reserved = list.reserveID()
        XCTAssertEqual(reserved.rawValue, 2)
        XCTAssertEqual(list.tabs.map(\.rawValue), [1])
        XCTAssertFalse(list.isFull)
        XCTAssertTrue(list.isReserved(reserved))
        XCTAssertEqual(list.append(reserved: reserved), .added(reserved))
        XCTAssertEqual(list.tabs.map(\.rawValue), [1, 2])
        XCTAssertEqual(list.selected.rawValue, 1)
        XCTAssertFalse(list.isReserved(reserved))
        XCTAssertTrue(list.isFull)
    }

    /// 到上限时不放进来，还是预先领着的；腾出位置后能放。
    func testAReservedIDWaitsAtCapacity() {
        var list = TabList(capacity: 2)
        guard case .added(let second) = list.append(select: false) else { return XCTFail() }
        let reserved = list.reserveID()
        XCTAssertEqual(list.append(reserved: reserved), .atCapacity)
        XCTAssertTrue(list.isReserved(reserved))
        _ = list.close(second, url: nil)
        XCTAssertEqual(list.append(reserved: reserved), .added(reserved))
        XCTAssertEqual(list.tabs.map(\.rawValue), [1, 3])
    }

    /// 作废的标识不复用：之后新增的拿下一个序号。
    func testADroppedReservationIsNotReused() {
        var list = TabList(capacity: TabList.testCapacity)
        let reserved = list.reserveID()
        list.dropReserved(reserved)
        XCTAssertFalse(list.isReserved(reserved))
        XCTAssertEqual(list.append(select: false), .added(TabID(rawValue: 3)))
    }

    func testFreshSpareOnTheNewChatPageIsUsable() {
        XCTAssertNil(NewTabSpare.staleness(age: 0, url: home))
        XCTAssertNil(NewTabSpare.staleness(age: NewTabSpare.maxAge, url: URL(string: "https://chatgpt.com/?model=x")!))
    }

    func testOldSpareIsStale() {
        XCTAssertEqual(NewTabSpare.staleness(age: NewTabSpare.maxAge + 1, url: home), .tooOld)
        XCTAssertEqual(NewTabSpare.staleness(age: 11, url: home, maxAge: 10), .tooOld)
    }

    /// 不在新对话页：登录页、对话、没有地址（加载失败退回 nil）。
    func testSpareOffTheNewChatPageIsStale() {
        for url in [URL(string: "https://auth.openai.com/log-in")!, URL(string: "https://chatgpt.com/c/abc")!,
                    URL(string: "https://chatgpt.com/auth/login")!] {
            XCTAssertEqual(NewTabSpare.staleness(age: 1, url: url), .notNewChatPage, url.absoluteString)
        }
        XCTAssertEqual(NewTabSpare.staleness(age: 1, url: nil), .notNewChatPage)
    }
}
