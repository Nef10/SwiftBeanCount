//
//  Transaction.swift
//
//
//  Created by Steffen Kötte on 2020-07-12.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct WealthsimpleTransaction: Transaction { // swiftlint:disable:this type_body_length

    typealias TransactionsCompletion = (Result<[Transaction], TransactionError>) -> Void
    typealias DownloadCompletion = (Result<TransactionDownload, TransactionError>) -> Void

    private final class TransactionsResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<TransactionDownload, TransactionError>?

        func set(_ result: Result<TransactionDownload, TransactionError>) {
            lock.lock()
            self.result = result
            lock.unlock()
        }

        func value() -> Result<TransactionDownload, TransactionError>? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    private static let graphQLQuery = """
        query FetchActivityFeedItems($cursor: Cursor, $condition: ActivityCondition) { \
          activityFeedItems(after: $cursor condition: $condition orderBy: OCCURRED_AT_DESC) { \
            edges { node { amount amountSign currency externalCanonicalId occurredAt spendMerchant status subType accountId } } \
            pageInfo { hasNextPage endCursor } \
          } \
        }
        """
    private static let graphQLOperation = "FetchActivityFeedItems"

    private static let graphQLQueryDetailsFragment = "fragment Activity on CreditCardActivity { originalAmount originalCurrency isForeign foreignExchangeRate settledAt }"
    private static let graphQLOperationDetails = "CreditCardActivity"

    private static var dateFormatterGraphQLRequest: ISO8601DateFormatter = {
        ISO8601DateFormatter()
    }()

    private static var dateFormatterGraphQLResult: DateFormatter = {
        var dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXX"
        return dateFormatter
    }()

    private static var dateFormatterGraphQLResult2: DateFormatter = {
        var dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss z"
        return dateFormatter
    }()

    let id, accountId, description: String
    let transactionType: TransactionType
    let quantity, symbol: String
    let marketPriceAmount, marketPriceCurrency: String
    let marketValueAmount, marketValueCurrency: String
    let netCashAmount, netCashCurrency: String
    let fxRate: String
    let processDate, effectiveDate: Date

    private init(graphQL json: [String: Any]) throws { // swiftlint:disable:this function_body_length
        guard let quantity = json["amount"] as? String, let amountSign = json["amountSign"] as? String, let originalAmount = json["originalAmount"] as? String,
              let currency = json["currency"] as? String, let originalCurrency = json["originalCurrency"] as? String, let id = json["externalCanonicalId"] as? String,
              let occurredAt = json["occurredAt"] as? String, let status = json["status"] as? String, let subType = json["subType"] as? String,
              let accountId = json["accountId"] as? String, let isForeign = json["isForeign"] as? Bool
        else {
            throw TransactionError.missingResultParameter(json: json)
        }
        guard let processDate = Self.dateFormatterGraphQLResult.date(from: occurredAt), let type = TransactionType(rawValue: subType.lowercased().camelCase) else {
            throw TransactionError.invalidResultParameter(json: json)
        }
        var effectiveDate = processDate
        if status == "settled" {
            guard let settledAt = json["settledAt"] as? String else {
                throw TransactionError.missingResultParameter(json: json)
            }
            guard let settlementDate = Self.dateFormatterGraphQLResult2.date(from: settledAt) else {
                throw TransactionError.invalidResultParameter(json: json)
            }
            effectiveDate = settlementDate
        }

        var foreignExchangeRate = "1.0"
        if let fxRate = json["foreignExchangeRate"] as? String {
            foreignExchangeRate = fxRate
        } else if isForeign {
            throw TransactionError.missingResultParameter(json: json)
        }

        self.id = id
        self.accountId = accountId
        self.description = json["spendMerchant"] as? String ?? ""
        self.transactionType = type
        self.symbol = originalCurrency
        self.quantity = originalAmount
        self.marketPriceAmount = "1.00"
        self.marketPriceCurrency = currency
        self.marketValueAmount = quantity
        self.marketValueCurrency = currency
        self.netCashAmount = amountSign == "negative" ? "-\(quantity)" : quantity
        self.netCashCurrency = currency
        self.fxRate = foreignExchangeRate
        self.effectiveDate = effectiveDate
        self.processDate = processDate
    }

    static func getTransactions(token: Token, account: Account, startDate: Date, dependencies: DownloaderDependencies = .live, completion: @escaping TransactionsCompletion) {
        downloadTransactions(token: token, account: account, startDate: startDate, dependencies: dependencies) {
            completion($0.map(\.transactions))
        }
    }

    static func downloadTransactions(
        token: Token,
        account: Account,
        startDate: Date,
        dependencies: DownloaderDependencies,
        completion: @escaping DownloadCompletion
    ) {
        if account.accountType == .creditCard {
            getCreditCardTransactions(token: token, account: account, startDate: startDate, dependencies: dependencies, completion: completion)
            return
        }
        Task {
            do {
                let downloader = WealthsimpleActivityDownloader(token: token, dependencies: dependencies)
                completion(.success(try await downloader.download(account: account, startDate: startDate)))
            } catch let error as TransactionError {
                completion(.failure(error))
            } catch {
                completion(.failure(.httpError(error: error.localizedDescription)))
            }
        }
    }

    private static func getCreditCardTransactions(
        token: Token,
        account: Account,
        startDate: Date,
        dependencies: DownloaderDependencies,
        cursor: String? = nil,
        completion: @escaping DownloadCompletion
    ) {
        let endDate = Date().addingTimeInterval(7 * 86_400)
        do {
            let request = try getTransactionsGraphQLRequest(
                accountID: account.id, startDate: startDate, endDate: endDate, cursor: cursor, dependencies: dependencies
            )
            token.authenticateRequest(request) { request in
                dependencies.httpClient.send(request, body: request.httpBody) { data, response, error in
                    handleResponse(data: data, response: response, error: error) {
                        switch $0 {
                        case .success(let data):
                            processGraphQLTransactions(data: data, token: token, account: account, startDate: startDate, dependencies: dependencies, completion: completion)
                        case .failure(let error):
                            completion(.failure(error))
                        }
                    }
                }
            }
        } catch let error as TransactionError {
            completion(.failure(error))
        } catch {
            completion(.failure(.httpError(error: error.localizedDescription)))
        }
    }

    private static func fxRequest(json: [[String: Any]], dependencies: DownloaderDependencies) throws -> URLRequest {
        var queryPart1 = "query CreditCardActivity(", queryPart2 = "", variables = ""
        var index = 0
        for result in json {
            guard let id = result["externalCanonicalId"] as? String else {
                throw TransactionError.missingResultParameter(json: result)
            }
            queryPart1 += "$id\(index): ID!, "
            queryPart2 += "a\(index): creditCardActivity(id: $id\(index)) { ...Activity } "
            variables += #" "id\#(index)": "\#(id)", "#
            index += 1
        }
        // remove trailing comma and space
        queryPart1.removeLast(2)
        variables.removeLast(2)
        let query = queryPart1 + ") { " + queryPart2 + "} " + Self.graphQLQueryDetailsFragment
        let requestData: String = #"{"query": "\#(query)", "operationName": "\#(Self.graphQLOperationDetails)", "variables": { \#(variables) } }"#
        guard var request = dependencies.configuration.graphQLURLRequest() else {
            throw TransactionError.httpError(error: "Invalid URL")
        }
        request.httpBody = Data(requestData.utf8)
        return request
    }

    private static func enrichWithFXInfo(edges: [[String: Any]], token: Token, dependencies: DownloaderDependencies) throws -> [[String: Any]] {
        var results = [[String: Any]]() // Invididual JSON Objects, without node wrapper
        for result in edges {
            guard let node = result["node"] as? [String: Any] else {
                throw TransactionError.invalidResultParameter(json: result)
            }
            results.append(node)
        }

        let request = try fxRequest(json: results, dependencies: dependencies)
        var resultError: Error?, resultData: Data?

        let group = DispatchGroup()
        group.enter()
        token.authenticateRequest(request) { request in
            dependencies.httpClient.send(request, body: request.httpBody) { data, response, error in
                handleResponse(data: data, response: response, error: error) { result in
                    switch result {
                    case .failure(let failure):
                        resultError = failure
                    case .success(let data):
                        resultData = data
                    }
                    group.leave()
                }
            }
        }
        group.wait()

        results = try processAndMergeFXInfo(results: results, resultError: resultError, resultData: resultData)

        return results
    }

    private static func processAndMergeFXInfo(results: [[String: Any]], resultError: Error?, resultData: Data?) throws -> [[String: Any]] {
        var result = results
        guard resultError == nil else {
            throw resultError!
        }
        guard let data = resultData else {
            throw TransactionError.noDataReceived
        }
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw TransactionError.invalidJson(json: data)
        }
        guard let fxResult = json["data"] as? [String: [String: Any]] else {
            throw TransactionError.missingResultParameter(json: json)
        }

        for (key, values) in fxResult {
            guard let index = Int(key.dropFirst()), result.indices.contains(index) else {
                throw TransactionError.invalidResultParameter(json: fxResult)
            }
            result[index] = result[index].merging(values) { current, _ in current }
        }
        return result
    }

    private static func loadNextPage(cursor: String, token: Token, account: Account, startDate: Date, dependencies: DownloaderDependencies) throws -> TransactionDownload {
        let resultBox = TransactionsResultBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            getCreditCardTransactions(token: token, account: account, startDate: startDate, dependencies: dependencies, cursor: cursor) {
                resultBox.set($0)
                group.leave()
            }
        }
        group.wait()
        switch resultBox.value() {
        case .success(let nextTransactions):
            return nextTransactions
        case .failure(let error):
            throw error
        case .none:
            throw TransactionError.noDataReceived
        }
    }

    // swiftlint:disable:next function_parameter_count
    private static func processGraphQLTransactions(
        data: Data,
        token: Token,
        account: Account,
        startDate: Date,
        dependencies: DownloaderDependencies,
        completion: DownloadCompletion
     ) {
        do {
            let json = try parseGraphQL(data: data)
            guard let page = json["pageInfo"] as? [String: Any], let edges = json["edges"] as? [[String: Any]],
                  let hasNextPage = page["hasNextPage"] as? Bool else {
                throw TransactionError.invalidResultParameter(json: json)
            }
            let (supported, skipped) = try creditCardEdges(edges)
            var skippedCounts = skipped
            let transactionInfo = supported.isEmpty ? [] : try enrichWithFXInfo(edges: supported, token: token, dependencies: dependencies)
            var transactions: [Transaction] = try transactionInfo.map { try Self(graphQL: $0) }
            if hasNextPage {
                guard let cursor = page["endCursor"] as? String, !cursor.isEmpty else {
                    throw TransactionError.invalidResultParameter(json: json)
                }
                let next = try loadNextPage(cursor: cursor, token: token, account: account, startDate: startDate, dependencies: dependencies)
                transactions.append(contentsOf: next.transactions)
                skippedCounts.merge(next.skippedActivities, uniquingKeysWith: +)
            }
            completion(.success(TransactionDownload(transactions: transactions, skippedActivities: skippedCounts)))
        } catch let error as TransactionError {
            completion(.failure(error))
        } catch {
            completion(.failure(.httpError(error: error.localizedDescription)))
        }
    }

    private static func creditCardEdges(_ edges: [[String: Any]]) throws -> ([[String: Any]], [String: Int]) {
        var supported = [[String: Any]]()
        var skipped = [String: Int]()
        for edge in edges {
            guard let node = edge["node"] as? [String: Any] else {
                throw TransactionError.invalidResultParameter(json: edge)
            }
            let subType = node["subType"] as? String
            if let subType, ["purchase", "payment", "refund"].contains(subType.lowercased()) {
                supported.append(edge)
            } else {
                let label = subType.map { "CREDIT_CARD / \($0)" } ?? "CREDIT_CARD"
                skipped["\(label) (unsupported activity)", default: 0] += 1
            }
        }
        return (supported, skipped)
    }

    private static func getTransactionsGraphQLRequest(
        accountID: String,
        startDate: Date,
        endDate: Date,
        cursor: String?,
        dependencies: DownloaderDependencies
    ) throws -> URLRequest {
        guard var request = dependencies.configuration.graphQLURLRequest() else {
            throw TransactionError.httpError(error: "Invalid URL")
        }
        let startDateString = dateFormatterGraphQLRequest.string(from: startDate)
        let endDateString = dateFormatterGraphQLRequest.string(from: endDate)
        let condition = #""startDate": "\#(startDateString)", "endDate": "\#(endDateString)", "accountIds": ["\#(accountID)"]"#
        let variables = #"\#(cursor != nil ? #""cursor": "\#(cursor!)","# : "") "condition": { \#(condition) }"#
        let requestData = #"{"query": "\#(Self.graphQLQuery)", "operationName": "\#(Self.graphQLOperation)", "variables": { \#(variables) } }"#
        request.httpBody = Data(requestData.utf8)
        return request
    }

    private static func handleResponse(data: Data?, response: URLResponse?, error: Error?, completion: @escaping (Result<Data, TransactionError>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data else {
                if let error {
                    completion(.failure(TransactionError.httpError(error: error.localizedDescription)))
                } else {
                    completion(.failure(TransactionError.noDataReceived))
                }
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                completion(.failure(TransactionError.httpError(error: "No HTTPURLResponse")))
                return
            }
            guard httpResponse.statusCode == 200 else {
                completion(.failure(TransactionError.httpError(error: "Status code \(httpResponse.statusCode)")))
                return
            }
            completion(.success(data))
        }
    }

    private static func parseGraphQL(data: Data) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw TransactionError.invalidJson(json: data)
        }
        guard let data = json["data"] as? [String: Any], let results = data["activityFeedItems"] as? [String: Any] else {
            throw TransactionError.missingResultParameter(json: json)
        }
        return results
    }

}
