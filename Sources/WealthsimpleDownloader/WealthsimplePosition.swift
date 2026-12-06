//
//  Position.swift
//
//
//  Created by Steffen Kötte on 2020-07-12.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Errors which can happen when retrieving a Position
public enum PositionError: Error, Equatable {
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
    /// An error with the assets occured
    case assetError(_ error: AssetError)
    /// An error with the token occured
    case tokenError(_ error: TokenError)
}

/// A Position, like certain amount of a stock or a currency held in an account
public protocol Position {
    /// Wealthsimple identifier of the account in which this position is held
    var accountId: String { get }
    /// Asset which is held
    var asset: Asset { get }
    /// Number of units of the asset held
    var quantity: String { get }
    /// Price per pice of the asset on `priceDate`
    var priceAmount: String { get }
    /// Currency of the price
    var priceCurrency: String { get }
    /// Date of the positon
    var positionDate: Date { get }
}

struct WealthsimplePosition: Position {

    private static let creditCardGraphQLQuery = """
        query FetchCreditCardAccountSummary($id: ID!) { \
            creditCardAccount(id: $id) { \
                ...CreditCardAccountSummary \
                __typename \
            } \
        } \
        fragment CreditCardAccountSummary on CreditCardAccount { \
            id \
            balance { \
                current \
                __typename \
            } \
            __typename \
        }
        """

    let accountId: String
    let asset: Asset
    let quantity: String
    let priceAmount: String
    let priceCurrency: String
    let positionDate: Date

    private init(creditCardJson json: [String: Any], account: Account) throws {
        guard let data = json["data"] as? [String: Any],
              let creditCardAccount = data["creditCardAccount"] as? [String: Any],
              let balance = creditCardAccount["balance"] as? [String: Any],
              let current = balance["current"] as? String else {
            throw PositionError.missingResultParamenter(json: String(data: try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), encoding: .utf8) ?? "")
        }
        self.accountId = account.id
        self.quantity = "-\(current)"
        self.priceAmount = "1"
        self.priceCurrency = account.currency
        self.positionDate = Date()
        self.asset = WealthsimpleAsset(currency: account.currency)
    }

    static func getPositions(
        token: Token,
        account: Account,
        dependencies: DownloaderDependencies = .live,
        completion: @escaping (Result<[Position], PositionError>) -> Void
    ) {
        if account.accountType == .creditCard {
            getCreditCardPosition(token: token, account: account, dependencies: dependencies, completion: completion)
        } else {
            getCurrentPositions(token: token, account: account, dependencies: dependencies, completion: completion)
        }
    }

    private static func getCreditCardPosition(
        token: Token,
        account: Account,
        dependencies: DownloaderDependencies,
        completion: @escaping (Result<[Position], PositionError>) -> Void
    ) {
        guard var request = dependencies.configuration.graphQLURLRequest() else {
            completion(.failure(PositionError.httpError(error: "Invalid GraphQL URL")))
            return
        }
        let body: [String: Any] = [
            "operationName": "FetchCreditCardAccountSummary",
            "variables": ["id": account.id],
            "query": creditCardGraphQLQuery
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            completion(.failure(PositionError.httpError(error: "Failed to serialize GraphQL request")))
            return
        }
        request.httpBody = jsonData
        token.authenticateRequest(request) { request in
            dependencies.httpClient.send(request, body: request.httpBody) { data, response, error in
                handleCreditCardResponse(data: data, response: response, error: error, account: account, completion: completion)
            }
        }
    }

    static func handleResponse(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        parse: (Data) -> Result<[Position], PositionError>,
        completion: (Result<[Position], PositionError>) -> Void
    ) {
        guard let data else {
            if let error {
                completion(.failure(PositionError.httpError(error: error.localizedDescription)))
            } else {
                completion(.failure(PositionError.noDataReceived))
            }
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            completion(.failure(PositionError.httpError(error: "No HTTPURLResponse")))
            return
        }
        guard httpResponse.statusCode == 200 else {
            completion(.failure(PositionError.httpError(error: "Status code \(httpResponse.statusCode)")))
            return
        }
        completion(parse(data))
    }

    private static func handleCreditCardResponse(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        account: Account,
        completion: (Result<[Position], PositionError>) -> Void
    ) {
        guard let data else {
            if let error {
                completion(.failure(PositionError.httpError(error: error.localizedDescription)))
            } else {
                completion(.failure(PositionError.noDataReceived))
            }
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            completion(.failure(PositionError.httpError(error: "No HTTPURLResponse")))
            return
        }
        guard httpResponse.statusCode == 200 else {
            completion(.failure(PositionError.httpError(error: "Status code \(httpResponse.statusCode)")))
            return
        }
        completion(parseCreditCard(data: data, account: account))
    }

    private static func parseCreditCard(data: Data, account: Account) -> Result<[Position], PositionError> {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return .failure(PositionError.invalidJson(json: data))
        }
        do {
            let position = try Self(creditCardJson: json, account: account)
            return .success([position])
        } catch {
            return .failure(error as! PositionError) // swiftlint:disable:this force_cast
        }
    }

}
