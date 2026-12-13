import XCTest

import CompoundFileReaderTests

var tests = [XCTestCaseEntry]()
tests += CompoundFileTests.allTests()
tests += DumpFileTests.allTests()
tests += RobustnessTests.allTests()
tests += APITests.allTests()
XCTMain(tests)
