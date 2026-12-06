// swiftlint:disable file_length
//
//  WealthsimpleDownloaderTests.swift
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
final class WealthsimpleDownloaderTests: DownloaderTestCase { // swiftlint:disable:this type_body_length

    private let mockAccount = MockAccount(id: "account-123", accountType: .tfsa, currency: "CAD", number: "12345")

    private var downloader: WealthsimpleAPI!

    // MARK: - Helper Methods

    private func createDownloader(withAuthCallback callback: @escaping WealthsimpleAPI.AuthenticationCallback) -> WealthsimpleAPI {
        WealthsimpleAPI(authenticationCallback: callback, credentialStorage: mockCredentialStorage, dependencies: dependencies)
    }

    private func authenticateDownloader() {
        let expectation = DispatchSemaphore(value: 0)

        mockHTTPClient.tokenValidationRequestHandler = { url, _ in
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"identity_canonical_id":"identity-example"}"#.utf8))
        }

        // Set valid token in credential storage
        mockCredentialStorage.storage["accessToken"] = "valid_access_token"
        mockCredentialStorage.storage["refreshToken"] = "valid_refresh_token"
        mockCredentialStorage.storage["expiry"] = String(Date().addingTimeInterval(3_600).timeIntervalSince1970)

        downloader = createDownloader { _ in
            Issue.record("Auth callback should not be called when credential storage has valid token")
        }

        // Authenticate first to get token into downloader
        downloader.authenticate { error in
            #expect(error == nil)
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
    }

    // MARK: - Constructor Tests

    @Test
    func initialization() {
        _ = createDownloader { _ in
            Issue.record("Auth callback should not be called")
        }
    }

    // MARK: - Authenticate Tests

    @Test
    func authenticateWithExistingTokenSuccess() {
        authenticateDownloader()
    }

    @Test
    func authenticateTwice() {
        let expectation = DispatchSemaphore(value: 0)

        authenticateDownloader()

        downloader.authenticate { error in
            #expect(error == nil)
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func authenticateWithExistingTokenRefreshRequired() {
        let expectation = DispatchSemaphore(value: 0)

        downloader = createDownloader { _ in Issue.record("Should not request credentials for refresh") }
        mockHTTPClient.tokenValidationRequestHandler = { url, _ in
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        mockHTTPClient.newTokenRequestHandler = { url, request in
            #if canImport(FoundationNetworking)
            // body seems to be missing?
            #else
            let inputData = try Data(reading: request.httpBodyStream!), json = try JSONSerialization.jsonObject(with: inputData, options: []) as? [String: Any]
            #expect(json?["grant_type"] as? String == "refresh_token")
            #expect(json?["refresh_token"] as? String == "valid_refresh_token3")
            #endif
            let jsonResponse = [
                "access_token": "new_access_token",
                "refresh_token": "new_refresh_token",
                "expires_in": 3_600,
                "created_at": Int(Date().timeIntervalSince1970),
                "token_type": "Bearer"
            ]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: jsonResponse, options: []))
        }

        // Set expired token - this will trigger getNewToken since no valid token in storage
        mockCredentialStorage.storage["accessToken"] = "expired_access_token"
        mockCredentialStorage.storage["refreshToken"] = "valid_refresh_token3"
        mockCredentialStorage.storage["expiry"] = String(Date().addingTimeInterval(-3_600).timeIntervalSince1970)

        downloader.authenticate { error in
            #expect(error == nil)
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func authenticateWithoutToken() {
        let expectation = DispatchSemaphore(value: 0)
        let authExpectation = DispatchSemaphore(value: 0)

        downloader = createDownloader { completion in
            authExpectation.signal()
            completion("testuser", "testpass", "654321")
        }

        mockHTTPClient.newTokenRequestHandler = { url, request in
            #expect(request.value(forHTTPHeaderField: "x-wealthsimple-otp") == "654321")
            #if canImport(FoundationNetworking)
            // body seems to be missing?
            #else
            let inputData = try Data(reading: request.httpBodyStream!), json = try JSONSerialization.jsonObject(with: inputData, options: []) as? [String: Any]
            #expect(json?["grant_type"] as? String == "password")
            #expect(json?["username"] as? String == "testuser")
            #expect(json?["password"] as? String == "testpass")
            #endif
            let jsonResponse = [
                "access_token": "new_access_token7",
                "refresh_token": "new_refresh_token8",
                "expires_in": 3_600,
                "created_at": Int(Date().timeIntervalSince1970),
                "token_type": "Bearer"
            ]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: jsonResponse, options: []))
        }

        downloader.authenticate { error in
            #expect(error == nil)
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
        #expect(authExpectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func authenticateWithNewTokenFailure() {
        let expectation = DispatchSemaphore(value: 0)
        let authExpectation = DispatchSemaphore(value: 0)

        let authCallback: WealthsimpleAPI.AuthenticationCallback = { completion in
            authExpectation.signal()
            completion("testuser", "testpass", "123456")
        }

        downloader = createDownloader(withAuthCallback: authCallback)

        mockHTTPClient.newTokenRequestHandler = { _, _ in
            throw URLError(.networkConnectionLost)
        }

        downloader.authenticate { error in
            #expect(error != nil)
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
        #expect(authExpectation.wait(timeout: .now() + 10.0) == .success)
    }

    // MARK: - getAccounts Tests

    @Test
    func getAccountsWithoutToken() {
        let expectation = DispatchSemaphore(value: 0)

        downloader = createDownloader { _ in
            Issue.record("Auth callback should not be called without a call to authenticate")
        }

        downloader.getAccounts { result in
            switch result {
            case .success:
                Issue.record("Expected failure due to no token")
            case .failure(let error):
                if case .tokenError(let tokenError) = error {
                    #expect(tokenError == .noToken)
                } else {
                    Issue.record("Expected tokenError(.noToken)")
                }
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func getAccountsWithTokenSuccess() {
        let expectation = DispatchSemaphore(value: 0)
        let mockExpectation = DispatchSemaphore(value: 0)

        authenticateDownloader()

        // Setup mock for successful accounts response
        mockHTTPClient.graphQLRequestHandler = { url, request in
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer valid_access_token")

            let jsonResponse = """
                {"data":{"identity":{"accounts":{
                  "edges":[{"node":{"id":"account-123","type":"tfsa","currency":"CAD","branch":"example",
                                    "custodianAccounts":[{"id":"EXAMPLE-123","branch":"example"}]}}],
                  "pageInfo":{"hasNextPage":false,"endCursor":null}
                }}}}
                """
            mockExpectation.signal()
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(jsonResponse.utf8))
        }

        downloader.getAccounts { result in
            switch result {
            case .success(let accounts):
                #expect(accounts.count == 1)
                #expect(accounts[0].id == "account-123")
            case .failure:
                Issue.record("Expected success")
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
        #expect(mockExpectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func getAccountsWithHttpError() {
        let expectation = DispatchSemaphore(value: 0)
        let mockExpectation = DispatchSemaphore(value: 0)

        authenticateDownloader()

        // Setup mock to return HTTP error
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            mockExpectation.signal()
            return (HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
        }

        downloader.getAccounts { result in
            switch result {
            case .success:
                Issue.record("Expected failure")
            case .failure(let error):
                if case .httpError = error {
                    // This is expected
                } else {
                    Issue.record("Expected httpError but got \(error)")
                }
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
        #expect(mockExpectation.wait(timeout: .now() + 10.0) == .success)
    }

    // MARK: - getPositions Tests

    @Test
    func getPositionsWithoutToken() {
        let expectation = DispatchSemaphore(value: 0)

        downloader = createDownloader { _ in
            Issue.record("Auth callback should not be called without a call to authenticate")
        }

        downloader.getPositions(in: mockAccount) { result in
            switch result {
            case .success:
                Issue.record("Expected failure due to no token")
            case .failure(let error):
                if case .tokenError(let tokenError) = error {
                    #expect(tokenError == .noToken)
                } else {
                    Issue.record("Expected tokenError(.noToken)")
                }
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func getPositionsWithTokenSuccess() {
        let expectation = DispatchSemaphore(value: 0), mockExpectation = DispatchSemaphore(value: 0)

        authenticateDownloader()

        // Setup mock for successful positions response
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            #expect(body["operationName"] as? String == "FetchAccountCurrentFinancialPositions")
            let variables = try #require(body["variables"] as? [String: Any])
            #expect(variables["id"] as? String == self.mockAccount.id)
            let jsonResponse = """
                {"data":{"account":{"financials":{"current":{"positions":{"totalCount":1,"edges":[{"node":{
                  "quantity":"4.5","totalValue":{"amount":"56.25","currency":"CAD"},
                  "security":{"id":"security-example","securityType":"EXCHANGE_TRADED_FUND","currency":"CAD",
                              "stock":{"symbol":"TEST","name":"Example Fund"}}
                }}]}}}}}}
                """
            mockExpectation.signal()
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(jsonResponse.utf8))
        }

        downloader.getPositions(in: mockAccount) { result in
            if case .success(let positions) = result {
                #expect(positions.count == 1)
                #expect(positions.first?.priceAmount == "12.5")
                #expect(positions.first?.asset.symbol == "TEST")
            } else {
                Issue.record("Expected success")
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success && mockExpectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func incompleteCurrentPositionsFail() {
        authenticateDownloader()
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            let json = #"{"data":{"account":{"financials":{"current":{"positions":{"totalCount":1,"edges":[]}}}}}}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }

        var result: Result<[Position], PositionError>?
        downloader.getPositions(in: mockAccount) { result = $0 }
        #expect(throws: PositionError.invalidResultParamenter(json: "GraphQL returned 0 of 1 current positions")) {
            try #require(result).get()
        }
    }

    // MARK: - getTransactions Tests

    @Test
    func getTransactionsWithoutToken() {
        let expectation = DispatchSemaphore(value: 0)

        downloader = createDownloader { _ in
            Issue.record("Auth callback should not be called without a call to authenticate")
        }

        let defaultDate = Date(timeIntervalSince1970: 0)
        downloader.getTransactions(in: mockAccount, startDate: defaultDate) { result in
            switch result {
            case .success:
                Issue.record("Expected failure due to no token")
            case .failure(let error):
                if case .tokenError(let tokenError) = error {
                    #expect(tokenError == .noToken)
                } else {
                    Issue.record("Expected tokenError(.noToken)")
                }
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func getTransactionsWithTokenSuccess() throws { // swiftlint:disable:this function_body_length
        let expectation = DispatchSemaphore(value: 0)
        let mockExpectation = DispatchSemaphore(value: 0)

        authenticateDownloader()

        // Setup mock for successful transactions response
        mockHTTPClient.graphQLRequestHandler = { url, request in
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer valid_access_token")

            let node = [
                "canonicalId": "activity-example",
                "accountId": "account-123",
                "type": "INTEREST",
                "unifiedStatus": "COMPLETED",
                "occurredAt": "2024-01-01T06:15:00Z",
                "currency": "CAD",
                "amount": "12.34",
                "amountSign": "positive"
            ]
            let feed: [String: Any] = ["edges": [["node": node]], "pageInfo": ["hasNextPage": false]]
            let jsonResponse = ["data": ["activityFeedItems": feed]]
            mockExpectation.signal()
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: jsonResponse, options: []))
        }

        let defaultDate = Date(timeIntervalSince1970: 0)
        downloader.getTransactions(in: mockAccount, startDate: defaultDate) { result in
            switch result {
            case .success(let transactions):
                #expect(transactions.count == 1)
            case .failure:
                Issue.record("Expected success")
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
        #expect(mockExpectation.wait(timeout: .now() + 10.0) == .success)
    }

    @Test
    func getTransactionsWithNetworkError() throws {
        let expectation = DispatchSemaphore(value: 0)
        let mockExpectation = DispatchSemaphore(value: 0)

        authenticateDownloader()

        // Setup mock to throw network error
        mockHTTPClient.graphQLRequestHandler = { _, _ in
            mockExpectation.signal()
            throw URLError(.networkConnectionLost)
        }

        let defaultDate = Date(timeIntervalSince1970: 0)
        downloader.getTransactions(in: mockAccount, startDate: defaultDate) { result in
            switch result {
            case .success:
                Issue.record("Expected failure")
            case .failure(let error):
                if case .httpError = error {
                    // This is expected
                } else {
                    Issue.record("Expected httpError but got \(error)")
                }
            }
            expectation.signal()
        }

        #expect(expectation.wait(timeout: .now() + 10.0) == .success)
        #expect(mockExpectation.wait(timeout: .now() + 10.0) == .success)
    }

}
