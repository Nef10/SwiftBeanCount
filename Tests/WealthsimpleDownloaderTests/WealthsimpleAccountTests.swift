//
//  WealthsimpleAccountTests.swift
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
final class WealthsimpleAccountTests: DownloaderTestCase {
    private let accountNode: [String: Any] = [
        "id": "account-example",
        "type": "tfsa",
        "currency": "CAD",
        "branch": "primary",
        "custodianAccounts": [
            ["id": "SAMPLE2", "branch": "secondary"],
            ["id": "SAMPLE1", "branch": "primary"]
        ]
    ]

    private func loadAccounts(identityBody: Data = Data(#"{"identity_canonical_id":"identity-example"}"#.utf8)) throws -> Result<[Account], AccountError> {
        mockHTTPClient.tokenValidationRequestHandler = { url, _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, identityBody)
        }
        mockCredentialStorage.storage["accessToken"] = "example-access-token"
        mockCredentialStorage.storage["refreshToken"] = "example-refresh-token"
        mockCredentialStorage.storage["expiry"] = String(Date().addingTimeInterval(3_600).timeIntervalSince1970)

        var savedToken: Token?
        Token.getToken(from: mockCredentialStorage, dependencies: dependencies) { savedToken = $0 }
        var result: Result<[Account], AccountError>?
        WealthsimpleAccount.getAccounts(token: try #require(savedToken), dependencies: dependencies) { result = $0 }
        return try #require(result)
    }

    private func page(_ nodes: [[String: Any]], cursor: String? = nil) -> [String: Any] {
        let pageInfo: [String: Any] = ["hasNextPage": cursor != nil, "endCursor": cursor as Any? ?? NSNull()]
        let connection: [String: Any] = ["edges": nodes.map { ["node": $0] }, "pageInfo": pageInfo]
        return ["data": ["identity": ["accounts": connection]]]
    }

    @Test
    func getAccountsAcrossPages() throws {
        mockHTTPClient.graphQLRequestHandler = { url, request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer example-access-token")
            let body = try self.graphQLBody(request)
            #expect(body["operationName"] as? String == "FetchAllAccounts")
            let variables = try #require(body["variables"] as? [String: Any])
            #expect(variables["identityId"] as? String == "identity-example")

            let payload: [String: Any]
            if let cursor = variables["cursor"] as? String {
                #expect(cursor == "example-cursor")
                let card: [String: Any] = [
                    "id": "account-card", "type": "ca_credit_card", "currency": "CAD", "branch": "card-branch",
                    "custodianAccounts": [["id": "SAMPLECARD", "branch": "card-custodian"]]
                ]
                payload = self.page([card])
            } else {
                payload = self.page([self.accountNode], cursor: "example-cursor")
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: payload))
        }
        let accounts = try loadAccounts().get()
        #expect(accounts.map(\.id) == ["account-example", "account-card"])
        #expect(accounts.map(\.accountType) == [.tfsa, .creditCard])
        #expect(accounts.map(\.currency) == ["CAD", "CAD"])
        #expect(accounts.map(\.number) == ["SAMPLE1", "SAMPLECARD"])
    }

    @Test
    func emptyAccounts() throws {
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: self.page([])))
        }
        #expect(try loadAccounts().get().isEmpty)
    }

    @Test
    func repeatedCursorFails() throws {
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             try JSONSerialization.data(withJSONObject: self.page([], cursor: "repeated-cursor")))
        }
        #expect(throws: AccountError.invalidResultParamenter(json: "Missing or repeated account page cursor")) {
            try loadAccounts().get()
        }
    }

    @Test
    func missingIdentityFailsBeforeQuery() throws {
        #expect(throws: AccountError.tokenError(.missingResultParamenter(json: "identity_canonical_id"))) {
            try loadAccounts(identityBody: Data("{}".utf8)).get()
        }
    }

    @Test
    func getAccountsWithFreshToken() throws {
        mockHTTPClient.newTokenRequestHandler = { url, _ in
            let json: [String: Any] = [
                "access_token": "fresh-example-token", "refresh_token": "example-refresh-token",
                "created_at": Int(Date().timeIntervalSince1970), "expires_in": 3_600
            ]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: json))
        }
        mockHTTPClient.tokenValidationRequestHandler = { url, request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-example-token")
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"identity_canonical_id":"fresh-example-identity"}"#.utf8))
        }
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            #expect((body["variables"] as? [String: Any])?["identityId"] as? String == "fresh-example-identity")
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    try JSONSerialization.data(withJSONObject: self.page([])))
        }
        let downloader = WealthsimpleAPI(
            authenticationCallback: { $0("example-user", "example-password", "000000") },
            credentialStorage: mockCredentialStorage,
            dependencies: dependencies
        )
        downloader.authenticate { #expect($0 == nil) }
        var result: Result<[Account], AccountError>?
        downloader.getAccounts { result = $0 }
        #expect(try #require(result).get().isEmpty)
    }

    @Test
    func graphQLErrorsRejectPartialResponse() throws {
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            var payload = self.page([self.accountNode])
            payload["errors"] = [["message": "Synthetic GraphQL error"]]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: payload))
        }
        #expect(throws: AccountError.httpError(error: "GraphQL returned errors while loading accounts")) {
            try loadAccounts().get()
        }
    }

    @Test
    func ambiguousCustodianFails() throws {
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            var node = self.accountNode
            node["custodianAccounts"] = [["id": "SAMPLE1", "branch": "primary"], ["id": "SAMPLE2", "branch": "primary"]]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: self.page([node])))
        }
        #expect(throws: AccountError.invalidResultParamenter(json: "No unique custodian account for the account branch")) {
            try loadAccounts().get()
        }
    }

    @Test
    func invalidJSONFails() throws {
        let body = Data("invalid JSON".utf8)
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        #expect(throws: AccountError.invalidJson(json: body)) { try loadAccounts().get() }
    }
}
