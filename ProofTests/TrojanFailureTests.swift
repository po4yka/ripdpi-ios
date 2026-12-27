import RipdpiIosProof
import RipdpiIosProofFFI
import XCTest

final class TrojanFailureTests: XCTestCase {
    private func session(name: String? = nil, password: String? = nil) throws -> TrojanSession {
        let env = ProcessInfo.processInfo.environment
        let certificate = try XCTUnwrap(env["RIPDPI_PROOF_CERTIFICATE_PEM_PATH"])
        return try TrojanSession(
            serverHost: "127.0.0.1",
            serverPort: XCTUnwrap(env["RIPDPI_PROOF_PORT"].flatMap(UInt16.init)),
            serverName: XCTUnwrap(name ?? env["RIPDPI_PROOF_SERVER_NAME"]),
            password: XCTUnwrap(password ?? env["RIPDPI_PROOF_PASSWORD"]),
            rootCertificatePEM: String(contentsOfFile: certificate, encoding: .utf8),
            targetHost: "127.0.0.1",
            targetPort: XCTUnwrap(env["RIPDPI_PROOF_TARGET_PORT"].flatMap(UInt16.init)),
            timeoutMilliseconds: 5000)
    }

    func testWrongNameFailsEvenWithTrustedCertificate() throws {
        XCTAssertThrowsError(try session(name: "other.example.invalid")) { error in
            XCTAssertEqual((error as? RipdpiError)?.code, RIPDPI_CONNECT_FAILED)
        }
    }

    func testWrongPasswordCannotEchoAndASeparateSessionRecovers() throws {
        // A completed TLS handshake alone does not prove that the relay accepted the password.
        let payload = Array("probe".utf8)
        do {
            let invalid = try session(password: UUID().uuidString)
            try invalid.write(payload)
            _ = try invalid.readExact(payload.count)
            XCTFail("The relay returned data for the wrong password")
        } catch let error as RipdpiError {
            XCTAssertTrue([RIPDPI_CONNECT_FAILED, RIPDPI_IO_FAILED].contains(error.code))
        }
        let valid = try session()
        try valid.write(payload)
        XCTAssertEqual(try valid.readExact(payload.count), payload)
    }

    func testIndependentOpenSessionsDoNotMixPayloads() throws {
        let connections = try (0..<8).map { _ in try session() }
        for (index, connection) in connections.enumerated() {
            try connection.write([UInt8(index), 13, 10])
        }
        for (index, connection) in connections.enumerated().reversed() {
            XCTAssertEqual(try connection.readExact(3), [UInt8(index), 13, 10])
        }
    }
}
