import XCTest
@testable import AISessionRemote

final class HostProvisioningTests: XCTestCase {
    func testHubTokenComesFromTheEnvironmentWhenNoArgumentIsGiven() {
        XCTAssertEqual(HostProvisioning.hubToken(in: ["--hub-url", "http://h:8080"], environment: ["TODO_API_TOKEN": "env-tok"]), "env-tok")
    }

    func testTheArgumentStillWinsOverTheEnvironment() {
        XCTAssertEqual(HostProvisioning.hubToken(in: ["--hub-token", "arg-tok"], environment: ["TODO_API_TOKEN": "env-tok"]), "arg-tok")
    }

    func testNoTokenAnywhereAndAnEmptyVariableGiveNil() {
        XCTAssertNil(HostProvisioning.hubToken(in: ["--hub-url", "http://h:8080"], environment: [:]))
        XCTAssertNil(HostProvisioning.hubToken(in: [], environment: ["TODO_API_TOKEN": ""]))
    }
}
