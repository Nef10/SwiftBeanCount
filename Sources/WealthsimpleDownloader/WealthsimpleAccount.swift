//
//  Account.swift
//
//
//  Created by Steffen Kötte on 2020-07-12.
//

import Foundation
 #if canImport(FoundationNetworking)
 import FoundationNetworking
 #endif

/// Errors which can happen when retrieving an Account
public enum AccountError: Error, Equatable {
    /// When no data is received from the HTTP request
    case noDataReceived
    /// When an HTTP error occurs
    case httpError(error: String)
    /// When the received data is not valid JSON
    case invalidJson(json: Data)
    /// When the received JSON does not have all expected values
    case missingResultParamenter(json: String)
    /// When the received JSON does have an unexpected value
    case invalidResultParamenter(json: String)
    /// An error with the token occured
    case tokenError(_ error: TokenError)
}

/// Type of the account
///
/// Note: Currently only Canadian Accounts are supported
public enum AccountType: String {
    /// Tax free savings account (CA)
    case tfsa = "ca_tfsa"
    /// Cash (chequing) account (CA)
    case chequing = "ca_cash_msb"
    /// Saving (CA)
    case saving = "ca_cash"
    /// Registered Retirement Savings Plan (CA)
    case rrsp = "ca_rrsp"
    /// Non-registered account (CA)
    case nonRegistered = "ca_non_registered"
    /// Non-registered crypto currency account (CA)
    case nonRegisteredCrypto = "ca_non_registered_crypto"
    /// Locked-in retirement account (CA)
    case lira = "ca_lira"
    /// Joint account (CA)
    case joint = "ca_joint"
    /// Registered Retirement Income Fund (CA)
    case rrif = "ca_rrif"
    /// Life Income Fund (CA)
    case lif = "ca_lif"
    /// Credit Card (CA)
    case creditCard = "ca_credit_card"
}

/// An Account at Wealthsimple
public protocol Account {

    /// Type of the account
    var accountType: AccountType { get }
    /// Operating currency of the account
    var currency: String { get }
    /// Wealthsimple id for the account
    var id: String { get }
    /// Number of the account
    var number: String { get }

}

struct WealthsimpleAccount: Account {

    private struct PageResponse: Decodable {
        let identity: Identity
    }

    private struct Identity: Decodable {
        let accounts: Page
    }

    private struct Page: Decodable {
        let edges: [Edge]
        let pageInfo: PageInfo
    }

    private struct Edge: Decodable {
        let node: Node
    }

    private struct Node: Decodable {
        let id: String
        let type: String
        let currency: String
        let branch: String
        let custodianAccounts: [CustodianAccount]
    }

    private struct CustodianAccount: Decodable {
        let id: String
        let branch: String
    }

    private struct PageInfo: Decodable {
        let hasNextPage: Bool
        let endCursor: String?
    }

    private static let operation = "FetchAllAccounts"
    private static let query = """
        query FetchAllAccounts($identityId: ID!, $filter: AccountsFilter = {}, $pageSize: Int = 25, $cursor: String) {
            identity(id: $identityId) {
                accounts(filter: $filter, first: $pageSize, after: $cursor) {
                    pageInfo { hasNextPage endCursor }
                    edges { node { id type currency branch custodianAccounts { id branch } } }
                }
            }
        }
        """

    let accountType: AccountType
    let currency: String
    let id: String
    let number: String
    let branch: String

    private init(node: Node) throws(AccountError) {
        guard let type = AccountType(rawValue: node.type) ?? AccountType(rawValue: "ca_\(node.type)") else {
            throw .invalidResultParamenter(json: "Unknown account type: \(node.type)")
        }
        let custodians = node.custodianAccounts.count == 1
            ? node.custodianAccounts
            : node.custodianAccounts.filter { $0.branch == node.branch }
        guard let custodian = custodians.first, custodians.count == 1, !custodian.id.isEmpty else {
            throw .invalidResultParamenter(json: "No unique custodian account for the account branch")
        }
        self.id = node.id
        self.branch = node.branch
        self.accountType = type
        self.currency = node.currency
        self.number = custodian.id
    }

    static func getAccounts(token: Token, dependencies: DownloaderDependencies = .live, completion: @escaping (Result<[Account], AccountError>) -> Void) {
        token.getIdentityID { result in
            switch result {
            case .success(let identityID):
                getAccounts(token: token, identityID: identityID, dependencies: dependencies, completion: completion)
            case .failure(let error):
                completion(.failure(.tokenError(error)))
            }
        }
    }

    private static func getAccounts(
        token: Token,
        identityID: String,
        dependencies: DownloaderDependencies,
        accounts: [Account] = [],
        cursors: [String] = [],
        completion: @escaping (Result<[Account], AccountError>) -> Void
    ) {
        var variables: [String: Any] = ["identityId": identityID, "pageSize": 100]
        variables["cursor"] = cursors.last
        guard let request = dependencies.configuration.graphQLURLRequest(operation: operation, query: query, variables: variables) else {
            completion(.failure(.httpError(error: "Could not build GraphQL request")))
            return
        }
        token.authenticateRequest(request) { request in
            dependencies.httpClient.send(request, body: request.httpBody) { data, response, error in
                do throws(AccountError) {
                    let page = try parsePage(data: data, response: response, error: error)
                    var allAccounts = accounts
                    for edge in page.edges {
                        allAccounts.append(try Self(node: edge.node))
                    }
                    guard page.pageInfo.hasNextPage else {
                        completion(.success(allAccounts))
                        return
                    }
                    guard let cursor = page.pageInfo.endCursor, !cursor.isEmpty, !cursors.contains(cursor) else {
                        completion(.failure(.invalidResultParamenter(json: "Missing or repeated account page cursor")))
                        return
                    }
                    getAccounts(token: token, identityID: identityID, dependencies: dependencies, accounts: allAccounts, cursors: cursors + [cursor], completion: completion)
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    private static func parsePage(data: Data?, response: URLResponse?, error: Error?) throws(AccountError) -> Page {
        guard let data else {
            if let error {
                throw .httpError(error: error.localizedDescription)
            }
            throw .noDataReceived
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw .httpError(error: "No HTTPURLResponse")
        }
        guard httpResponse.statusCode == 200 else {
            throw .httpError(error: "Status code \(httpResponse.statusCode)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw .invalidJson(json: data)
        }
        if let errors = json["errors"] as? [Any], !errors.isEmpty {
            throw .httpError(error: "GraphQL returned errors while loading accounts")
        }
        guard let data = json["data"] as? [String: Any],
              let payload = try? JSONSerialization.data(withJSONObject: data),
              let result = try? JSONDecoder().decode(PageResponse.self, from: payload) else {
            throw .missingResultParamenter(json: "Expected an identity with account edges and page information")
        }
        return result.identity.accounts
    }
}
