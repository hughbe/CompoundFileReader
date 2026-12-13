import XCTest

#if !canImport(ObjectiveC)
public func allTests() -> [XCTestCaseEntry] {
    return [
        testCase(CompoundFileTests.allTests),
        testCase(DumpFileTests.allTests),
        testCase(RobustnessTests.allTests),
        testCase(APITests.allTests),
    ]
}
#endif
