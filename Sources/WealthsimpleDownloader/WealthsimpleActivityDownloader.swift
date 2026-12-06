import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct WealthsimpleActivityDownloader {
    private struct Edge: Decodable {
        let node: WealthsimpleActivity
    }

    private struct PageInfo: Decodable {
        let hasNextPage: Bool
        let endCursor: String?
    }

    private struct Page: Decodable {
        let edges: [Edge]
        let pageInfo: PageInfo
    }

    enum Mapping {
        case transactions([Transaction])
        case skipped(String)
    }

    private static let feedQuery = """
        query FetchActivityFeedItems($first: Int, $cursor: Cursor, $condition: ActivityCondition) {
            activityFeedItems(first: $first, after: $cursor, condition: $condition, orderBy: OCCURRED_AT_DESC, accountScope: OWN) {
                edges { node {
                    canonicalId externalCanonicalId accountId type subType unifiedStatus occurredAt amount amountSign currency
                    assetQuantity assetSymbol groupId opposingAccountId transferType recordDate aftOriginatorName eTransferName
                    withholdingTaxAmount grossDividendRate
                } }
                pageInfo { hasNextPage endCursor }
            }
        }
        """

    private static let transferQuery = """
        query FetchInternalTransfer($id: ID!) {
            internalTransfer: internal_transfer(id: $id) {
                amount currency fxAdjustedAmount: fx_adjusted_amount fxRate: fx_rate
            }
        }
        """

    private static let accountQuery = """
        query FetchAccounts($ids: [String!]!) {
            accounts(ids: $ids) { id branch }
        }
        """

    let token: Token
    let dependencies: DownloaderDependencies

    private static func response(data: Data?, response: URLResponse?, error: Error?) -> Result<Data, TransactionError> {
        guard let data else {
            if let error {
                return .failure(.httpError(error: error.localizedDescription))
            }
            return .failure(.noDataReceived)
        }
        guard let response = response as? HTTPURLResponse else {
            return .failure(.httpError(error: "No HTTPURLResponse"))
        }
        guard response.statusCode == 200 else {
            return .failure(.httpError(error: "Status code \(response.statusCode)"))
        }
        return .success(data)
    }

    func download(account: Account, startDate: Date) async throws -> TransactionDownload {
        let activities = try await fetchActivities(accountID: account.id, startDate: startDate)
        let branch = try await orderBranch(for: account, activities: activities)
        var transactions = [Transaction]()
        var skipped = [String: Int]()
        // Credit card payments are imported from the card account.
        for activity in activities where activity.type != "CREDIT_CARD_PAYMENT" {
            switch try await map(activity, branch: branch) {
            case .transactions(let values):
                transactions.append(contentsOf: values)
            case .skipped(let reason):
                skipped["\(skippedActivityLabel(activity)) (\(reason))", default: 0] += 1
            }
        }
        return TransactionDownload(transactions: transactions, skippedActivities: skipped)
    }

    private func skippedActivityLabel(_ activity: WealthsimpleActivity) -> String {
        guard activity.tradeType != nil else {
            return activity.name
        }
        let date = activity.processDate == nil ? "unknown date" : String(activity.occurredAt.prefix(10))
        let symbol = activity.assetSymbol.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown symbol"
        return "\(activity.name) \(date) \(symbol)"
    }

    private func fetchActivities(accountID: String, startDate: Date) async throws -> [WealthsimpleActivity] {
        let formatter = ISO8601DateFormatter()
        let condition: [String: Any] = [
            "accountIds": [accountID],
            "startDate": formatter.string(from: startDate),
            "endDate": formatter.string(from: Date().addingTimeInterval(7 * 86_400))
        ]
        var variables: [String: Any] = ["first": 50, "condition": condition]
        var cursors = Set<String>()
        var ids = Set<String>()
        var activities = [WealthsimpleActivity]()
        while true {
            let data = try await request("FetchActivityFeedItems", query: Self.feedQuery, variables: variables)
            guard let connection = data["activityFeedItems"] as? [String: Any],
                  let encoded = try? JSONSerialization.data(withJSONObject: connection),
                  let page = try? JSONDecoder().decode(Page.self, from: encoded) else {
                throw TransactionError.missingResultParameter(json: ["operation": "FetchActivityFeedItems"])
            }
            for edge in page.edges where edge.node.accountId == accountID {
                if edge.node.unifiedStatus == "COMPLETED", ids.insert(edge.node.canonicalId).inserted {
                    activities.append(edge.node)
                }
            }
            guard page.pageInfo.hasNextPage else {
                return activities
            }
            guard let cursor = page.pageInfo.endCursor, !cursor.isEmpty, cursors.insert(cursor).inserted else {
                throw TransactionError.invalidResultParameter(json: ["reason": "Missing or repeated activity cursor"])
            }
            variables["cursor"] = cursor
        }
    }

    private func orderBranch(for account: Account, activities: [WealthsimpleActivity]) async throws -> String? {
        guard activities.contains(where: { $0.tradeType != nil && $0.type.hasPrefix("DIY_") }) else {
            return nil
        }
        if let account = account as? WealthsimpleAccount {
            return account.branch
        }
        let data = try await request("FetchAccounts", query: Self.accountQuery, variables: ["ids": [account.id]])
        let accounts = data["accounts"] as? [[String: Any]] ?? []
        return accounts.first { $0["id"] as? String == account.id }?["branch"] as? String
    }

    private func map(_ activity: WealthsimpleActivity, branch: String?) async throws -> Mapping {
        guard !activity.canonicalId.isEmpty else {
            return .skipped("missing activity ID")
        }
        guard let date = activity.processDate else {
            return .skipped("missing or invalid booking date")
        }
        guard let currency = activity.currency, !currency.isEmpty else {
            return .skipped("missing activity currency")
        }
        if let type = activity.tradeType {
            return try await mapTrade(activity, type: type, date: date, currency: currency, branch: branch)
        }
        if activity.type == "FUNDS_CONVERSION" {
            return try await mapConversion(activity, date: date, targetCurrency: currency)
        }
        guard let type = activity.cashType else {
            return .skipped("unsupported activity")
        }
        return mapCash(activity, type: type, date: date, currency: currency)
    }

    private func mapCash(_ activity: WealthsimpleActivity, type: TransactionType, date: Date, currency: String) -> Mapping {
        guard let amount = activity.signedAmount else {
            return .skipped("cash amount or direction unavailable")
        }
        let cash = WealthsimpleActivity.Money(amount: amount, currency: currency)
        switch type {
        case .dividend, .manufacturedDividend:
            return mapDividend(activity, type: type, date: date, cash: cash)
        case .nonResidentWithholdingTax:
            guard let symbol = activity.assetSymbol, !symbol.isEmpty else {
                return .skipped("security symbol unavailable")
            }
            let transaction = WealthsimpleActivityTransaction(activity: activity, type: type, date: date, cash: cash, asset: (symbol, ""))
            return .transactions([transaction])
        default:
            return .transactions([WealthsimpleActivityTransaction(activity: activity, type: type, date: date, cash: cash)])
        }
    }

    private func mapDividend(_ activity: WealthsimpleActivity, type: TransactionType, date: Date, cash: WealthsimpleActivity.Money) -> Mapping {
        guard let symbol = activity.assetSymbol, !symbol.isEmpty else {
            return .skipped("security symbol unavailable")
        }
        var tax: Decimal?
        if let taxAmount = activity.withholdingTaxAmount {
            guard let withholding = WealthsimpleActivity.decimal(taxAmount) else {
                return .skipped("withholding tax amount unavailable")
            }
            if withholding != .zero {
                guard let units = WealthsimpleActivity.decimal(activity.assetQuantity),
                      let rate = WealthsimpleActivity.decimal(activity.grossDividendRate),
                      abs(rate * units - abs(withholding) - cash.amount) <= Decimal(1) / 100 else {
                    return .skipped("withholding could not be reconciled with the cash dividend")
                }
                tax = abs(withholding)
            }
        }
        return .transactions([
            WealthsimpleActivityTransaction(
                activity: activity, type: type, date: date, cash: cash, asset: (symbol, activity.assetQuantity ?? ""), embeddedTax: tax
            )
        ])
    }

    func request(_ operation: String, query: String, variables: [String: Any]) async throws -> [String: Any] {
        guard let request = dependencies.configuration.graphQLURLRequest(operation: operation, query: query, variables: variables) else {
            throw TransactionError.httpError(error: "Could not build \(operation) request")
        }
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            token.authenticateRequest(request) { signed in
                dependencies.httpClient.send(signed, body: signed.httpBody) { data, response, error in
                    continuation.resume(with: Self.response(data: data, response: response, error: error))
                }
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TransactionError.invalidJson(json: data)
        }
        if let errors = json["errors"] as? [Any], !errors.isEmpty {
            throw TransactionError.httpError(error: "GraphQL returned errors for \(operation)")
        }
        guard let payload = json["data"] as? [String: Any] else {
            throw TransactionError.missingResultParameter(json: ["operation": operation])
        }
        return payload
    }

}

extension WealthsimpleActivityDownloader {
    private func mapConversion(_ activity: WealthsimpleActivity, date: Date, targetCurrency: String) async throws -> Mapping {
        guard let transferID = activity.externalCanonicalId, !transferID.isEmpty, let target = activity.signedAmount, target > .zero else {
            return .skipped("conversion details unavailable")
        }
        let data = try await request("FetchInternalTransfer", query: Self.transferQuery, variables: ["id": transferID])
        guard let detail = data["internalTransfer"] as? [String: Any],
              let sourceCurrency = detail["currency"] as? String, sourceCurrency != targetCurrency,
              let source = WealthsimpleActivity.decimal(detail["amount"] as? String), source > .zero,
              let adjusted = WealthsimpleActivity.decimal(detail["fxAdjustedAmount"] as? String), adjusted == target,
              let rate = WealthsimpleActivity.decimal(detail["fxRate"] as? String), rate > .zero else {
            return .skipped("conversion legs could not be reconciled")
        }
        let cash = WealthsimpleActivity.Money(amount: -source, currency: sourceCurrency)
        return .transactions([
            WealthsimpleActivityTransaction(
                activity: activity, type: .currencyConversionSell, date: date, cash: cash, asset: (sourceCurrency, (-source).description), rate: rate
            ),
            WealthsimpleActivityTransaction(
                activity: activity, type: .currencyConversionBuy, date: date, cash: cash, asset: (targetCurrency, target.description), rate: rate
            )
        ])
    }
}
