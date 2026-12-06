//
//  WealthsimplePosition+GraphQL.swift
//  WealthsimpleDownloader
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension WealthsimplePosition {

    private static let currentPositionsQuery = """
        query FetchAccountCurrentFinancialPositions($id: ID!, $positionFilter: PositionFilter) {
            account(id: $id) {
                financials {
                    current {
                        positions(filter: $positionFilter) {
                            totalCount
                            edges {
                                node {
                                    quantity
                                    totalValue { amount currency }
                                    security {
                                        id
                                        currency
                                        securityType
                                        stock { name symbol }
                                        quoteV2(currency: null) { price currency }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        """

    private static let cashAccountQuery = """
        query FetchCashAccount($accountId: String!) {
            accounts(ids: [$accountId]) {
                id
                currency
                custodianAccounts {
                    financials {
                        ... on CustodianAccountFinancialsSo {
                            currentBalance: balance(type: CURRENT) { quantity securityId }
                        }
                    }
                }
            }
        }
        """

    private static let decimalLocale = Locale(identifier: "en_US_POSIX")

    private init(accountId: String, asset: Asset, quantity: String, priceAmount: String, priceCurrency: String, positionDate: Date) {
        self.accountId = accountId
        self.asset = asset
        self.quantity = quantity
        self.priceAmount = priceAmount
        self.priceCurrency = priceCurrency
        self.positionDate = positionDate
    }

    static func getCurrentPositions(
        token: Token,
        account: Account,
        dependencies: DownloaderDependencies,
        completion: @escaping (Result<[Position], PositionError>) -> Void
    ) {
        let request: URLRequest?
        if account.accountType == .chequing {
            request = dependencies.configuration.graphQLURLRequest(
                operation: "FetchCashAccount", query: cashAccountQuery, variables: ["accountId": account.id]
            )
        } else {
            request = dependencies.configuration.graphQLURLRequest(
                operation: "FetchAccountCurrentFinancialPositions",
                query: currentPositionsQuery,
                variables: ["id": account.id, "positionFilter": ["includeCash": true, "includeManaged": true]]
            )
        }
        guard let request else {
            completion(.failure(.httpError(error: "Could not build GraphQL request")))
            return
        }
        token.authenticateRequest(request) { request in
            dependencies.httpClient.send(request, body: request.httpBody) { data, response, error in
                handleResponse(data: data, response: response, error: error, parse: { parseCurrentPositions($0, account: account) }, completion: completion)
            }
        }
    }

    private static func parseCurrentPositions(_ data: Data, account: Account) -> Result<[Position], PositionError> {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(.invalidJson(json: data))
        }
        if let errors = json["errors"] as? [Any], !errors.isEmpty {
            return .failure(.httpError(error: "GraphQL returned errors while loading current positions"))
        }
        guard let payload = json["data"] as? [String: Any] else {
            return .failure(.missingResultParamenter(json: "Expected GraphQL position data"))
        }
        let date = Date()
        do throws(PositionError) {
            if account.accountType == .chequing {
                return .success(try parseCashPositions(payload, account: account, date: date))
            }
            return .success(try parseInvestmentPositions(payload, account: account, date: date))
        } catch {
            return .failure(error)
        }
    }

    private static func parseInvestmentPositions(_ payload: [String: Any], account: Account, date: Date) throws(PositionError) -> [Position] {
        guard let accountData = payload["account"] as? [String: Any],
              let financials = accountData["financials"] as? [String: Any],
              let current = financials["current"] as? [String: Any],
              let positions = current["positions"] as? [String: Any],
              let count = positions["totalCount"] as? Int,
              let edges = positions["edges"] as? [[String: Any]] else {
            throw .missingResultParamenter(json: "Expected a current positions connection")
        }
        guard count == edges.count else {
            throw .invalidResultParamenter(json: "GraphQL returned \(edges.count) of \(count) current positions")
        }
        var result: [Position] = []
        for edge in edges {
            guard let node = edge["node"] as? [String: Any] else {
                throw .missingResultParamenter(json: "Expected a position node")
            }
            result.append(try currentPosition(node, account: account, date: date))
        }
        return result
    }

    private static func currentPosition(_ node: [String: Any], account: Account, date: Date) throws(PositionError) -> Self {
        guard let units = node["quantity"] as? String, let quantity = Decimal(string: units, locale: decimalLocale),
              let security = node["security"] as? [String: Any],
              let typeName = security["securityType"] as? String,
              let stock = security["stock"] as? [String: Any],
              let symbol = stock["symbol"] as? String else {
            throw .missingResultParamenter(json: "Expected a position quantity and security")
        }
        guard let type = AssetType(rawValue: typeName.lowercased()) else {
            throw .assetError(.invalidResultParamenter(json: "Unknown security type: \(typeName)"))
        }
        if type == .currency {
            let asset = WealthsimpleAsset(currency: symbol)
            return Self(accountId: account.id, asset: asset, quantity: units, priceAmount: "1", priceCurrency: symbol, positionDate: date)
        }
        guard let id = security["id"] as? String, let name = stock["name"] as? String,
              let currency = security["currency"] as? String,
              let value = node["totalValue"] as? [String: Any],
              let amount = value["amount"] as? String, let total = Decimal(string: amount, locale: decimalLocale),
              let priceCurrency = value["currency"] as? String else {
            throw .missingResultParamenter(json: "Expected a security and its total market value")
        }
        let quote = security["quoteV2"] as? [String: Any] ?? [:]
        let price = try unitPrice(quote: quote, currency: priceCurrency, total: total, quantity: quantity)
        let asset = WealthsimpleAsset(id: id, symbol: symbol, name: name, currency: currency, type: type)
        return Self(accountId: account.id, asset: asset, quantity: units, priceAmount: price, priceCurrency: priceCurrency, positionDate: date)
    }

    private static func unitPrice(quote: [String: Any], currency: String, total: Decimal, quantity: Decimal) throws(PositionError) -> String {
        if quote["currency"] as? String == currency,
           let quotedPrice = quote["price"] as? String,
           Decimal(string: quotedPrice, locale: decimalLocale) != nil {
            return quotedPrice
        }
        guard quantity != .zero else {
            throw .missingResultParamenter(json: "Expected a market quote for the zero-quantity position")
        }
        return (abs(total) / abs(quantity)).description
    }

    private static func parseCashPositions(_ payload: [String: Any], account: Account, date: Date) throws(PositionError) -> [Position] {
        guard let accounts = payload["accounts"] as? [[String: Any]],
              let accountData = accounts.first(where: { $0["id"] as? String == account.id }),
              let currency = accountData["currency"] as? String,
              let custodians = accountData["custodianAccounts"] as? [[String: Any]], !custodians.isEmpty else {
            throw .missingResultParamenter(json: "Expected a cash account with custodian accounts")
        }
        var balance: Decimal = .zero
        var hasBalance = false
        for custodian in custodians {
            guard let financials = custodian["financials"] as? [String: Any],
                  let entries = financials["currentBalance"] as? [[String: Any]] else {
                throw .missingResultParamenter(json: "Expected a current cash balance")
            }
            for entry in entries {
                guard entry["securityId"] as? String == "sec-c-\(currency.lowercased())",
                      let amount = entry["quantity"] as? String, let quantity = Decimal(string: amount, locale: decimalLocale) else {
                    throw .invalidResultParamenter(json: "Expected a cash quantity in the account currency")
                }
                balance += quantity
                hasBalance = true
            }
        }
        guard hasBalance else {
            return []
        }
        let asset = WealthsimpleAsset(currency: currency)
        return [Self(accountId: account.id, asset: asset, quantity: balance.description, priceAmount: "1", priceCurrency: currency, positionDate: date)]
    }

}
