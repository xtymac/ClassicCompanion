import CompanionCore

extension TabList {
    /// 标签页的测试按 4 个上限写（上限原来是 4，用户 11-27 加到 8 个，12-01 加到 12 个）：到上限、⌘1–⌘4 这些步骤照 4 个算。
    /// 默认的上限见 TabListTests.testDefaultCapacityIsTwelve。
    static let testCapacity = 4
}
