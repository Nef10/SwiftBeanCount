//
//  WealthsimplePositionTests.swift
//
//
//  Created by Steffen Kötte on 2025-09-02.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import WealthsimpleDownloader

@Suite
final class WealthsimplePositionTests: DownloaderTestCase {

    private static let mockAccount = MockAccount(id: "account-123", accountType: .tfsa, currency: "CAD", number: "12345-67890")

    private func createValidToken() throws -> Token {
        let expectation = DispatchSemaphore(value: 0)
        var resultToken: Token?

        mockHTTPClient.tokenValidationRequestHandler = { url, _ in
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        mockCredentialStorage.storage["accessToken"] = "valid_access_token3"
        mockCredentialStorage.storage["refreshToken"] = "valid_refresh_token"
        mockCredentialStorage.storage["expiry"] = String(Date().addingTimeInterval(3_600).timeIntervalSince1970)

        Token.getToken(from: mockCredentialStorage, dependencies: dependencies) { token in
            resultToken = token
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
        return try #require(resultToken)
    }

    private func testPositionsFailure(
        response: @escaping (URL, URLRequest) throws -> (URLResponse, Data),
        expectedError: PositionError
    ) throws {
        let expectation = DispatchSemaphore(value: 0)

        mockHTTPClient.graphQLRequestHandler = response

        WealthsimplePosition.getPositions(token: try createValidToken(), account: Self.mockAccount, dependencies: dependencies) { result in
            switch result {
            case .success:
                Issue.record("Expected failure")
            case .failure(let error):
                #expect(error == expectedError)
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
    }

    private func testJSONParsingFailure(
        jsonData: Data,
        expectedError: PositionError
    ) throws {
        try testPositionsFailure(
            response: { url, _ in
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, jsonData)
            },
            expectedError: expectedError
        )
    }

    private func testJSONParsingFailure(
        jsonObject: [String: Any],
        expectedError: PositionError
    ) throws {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: jsonObject, options: []) else {
            Issue.record("Failed to create JSON data")
            return
        }
        try testJSONParsingFailure(jsonData: jsonData, expectedError: expectedError)
    }

    @Test
    func getCurrentCashPosition() throws {
        let account = MockAccount(id: "example-chequing", accountType: .chequing, currency: "CHF", number: "EXAMPLE-CASH")
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            #expect(body["operationName"] as? String == "FetchCashAccount")
            #expect((body["variables"] as? [String: String])?["accountId"] == account.id)
            let json = """
                {"data":{"accounts":[{"id":"example-chequing","currency":"CHF","custodianAccounts":[
                  {"financials":{"currentBalance":[{"quantity":"42.75","securityId":"sec-c-chf"}]}},
                  {"financials":{"currentBalance":[]}}
                ]}]}}
                """
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }

        var result: Result<[Position], PositionError>?
        WealthsimplePosition.getPositions(token: try createValidToken(), account: account, dependencies: dependencies) { result = $0 }
        let positions = try #require(result).get()
        #expect(positions.count == 1)
        #expect(positions.first?.accountId == account.id)
        #expect(positions.first?.quantity == "42.75")
        #expect(positions.first?.priceAmount == "1")
        #expect(positions.first?.priceCurrency == "CHF")
        #expect(positions.first?.asset.type == .currency)
    }

    // MARK: - Network Failure Tests

#if canImport(FoundationNetworking)
    @Test
    func getPositionsNetworkFailure() throws {
        try testPositionsFailure(
            response: { _, _ in
                throw URLError(.networkConnectionLost)
            }, expectedError: PositionError.httpError(error: "The operation could not be completed. (NSURLErrorDomain error -1005.)")
        )
    }
#else
    @Test
    func getPositionsNetworkFailure() throws {
        try testPositionsFailure(
            response: { _, _ in
                throw URLError(.networkConnectionLost)
            }, expectedError: PositionError.httpError(error: "The operation couldn’t be completed. (NSURLErrorDomain error -1005.)")
        )
    }
#endif

    @Test
    func getPositionsEmptyData() throws {
        try testPositionsFailure(response: { url, _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }, expectedError: PositionError.invalidJson(json: Data()))
    }

    @Test
    func getPositionsWrongResponseType() throws {
        try testPositionsFailure(response: { url, _ in
            (URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil), Data("test".utf8))
        }, expectedError: PositionError.httpError(error: "No HTTPURLResponse"))
    }

    @Test
    func getPositionsHTTPError() throws {
        try testPositionsFailure(response: { url, _ in
            (HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
        }, expectedError: PositionError.httpError(error: "Status code 401"))
    }

    // MARK: - JSON Parsing Error Tests

    @Test
    func getPositionsInvalidJSON() throws {
        let data = Data("NOT VALID JSON".utf8)
        try testJSONParsingFailure(jsonData: data, expectedError: PositionError.invalidJson(json: data))
    }

    @Test
    func getPositionsInvalidJSONType() throws {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: ["not", "a", "dictionary"], options: []) else {
            Issue.record("Failed to create test JSON data")
            return
        }
        try testJSONParsingFailure(
            jsonData: jsonData,
            expectedError: PositionError.invalidJson(json: jsonData)
        )
    }

    @Test
    func getPositionsMissingData() throws {
        try testJSONParsingFailure(jsonObject: [:], expectedError: .missingResultParamenter(json: "Expected GraphQL position data"))
    }

}
