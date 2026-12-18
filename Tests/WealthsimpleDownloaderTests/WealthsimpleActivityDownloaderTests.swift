import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import WealthsimpleDownloader

@Suite
final class WealthsimpleActivityDownloaderTests: DownloaderTestCase {
    private let account = MockAccount(id: "example-investment", accountType: .nonRegistered, currency: "CAD", number: "EXAMPLE")

    private func createToken() async throws -> Token {
        mockCredentialStorage.storage["accessToken"] = "example-access"
        mockCredentialStorage.storage["refreshToken"] = "example-refresh"
        mockCredentialStorage.storage["expiry"] = String(Date().addingTimeInterval(3_600).timeIntervalSince1970)
        mockHTTPClient.tokenValidationRequestHandler = { url, _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let token: Token? = await withCheckedContinuation { continuation in
            Token.getToken(from: mockCredentialStorage, dependencies: dependencies) { continuation.resume(returning: $0) }
        }
        return try #require(token)
    }

    private func download(account: Account? = nil) async throws -> TransactionDownload {
        let token = try await createToken()
        return try await withCheckedThrowingContinuation { continuation in
            WealthsimpleTransaction.downloadTransactions(
                token: token, account: account ?? self.account, startDate: Date(timeIntervalSince1970: 0), dependencies: dependencies
            ) { continuation.resume(with: $0) }
        }
    }

    private func activity(id: String, type: String, fields: [String: String] = [:]) -> [String: String] {
        [
            "canonicalId": id, "accountId": account.id, "type": type, "unifiedStatus": "COMPLETED",
            "occurredAt": "2024-03-05T06:30:00Z", "currency": "CAD", "amount": "18.25", "amountSign": "positive"
        ].merging(fields) { _, override in override }
    }

    private func feed(_ nodes: [[String: String]], cursor: String? = nil) -> [String: Any] {
        let pageInfo: [String: Any] = ["hasNextPage": cursor != nil, "endCursor": cursor as Any? ?? NSNull()]
        let content: [String: Any] = ["edges": nodes.map { ["node": $0] }, "pageInfo": pageInfo]
        return ["activityFeedItems": content]
    }

    private func response(_ url: URL, _ payload: [String: Any]) throws -> (URLResponse, Data) {
        (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
         try JSONSerialization.data(withJSONObject: ["data": payload]))
    }

    @Test
    func keepsSupportedActivitiesAcrossPagesAndReportsSkippedRows() async throws {
        let deposit = activity(id: "example-deposit", type: "DEPOSIT", fields: ["subType": "AFT"])
        let refund = activity(id: "example-refund", type: "REFUND")
        let cardPayment = activity(id: "example-bank-payment", type: "CREDIT_CARD_PAYMENT", fields: ["amountSign": "negative"])
        let pending = activity(id: "example-pending", type: "DIVIDEND", fields: ["unifiedStatus": "PENDING"])
        let interest = activity(id: "example-interest", type: "INTEREST")
        let stockLending = activity(id: "example-lending", type: "INTEREST", fields: ["subType": "FPL_INTEREST"])
        var incompleteDividend = activity(id: "example-dividend", type: "DIVIDEND", fields: ["assetSymbol": "FUND"])
        incompleteDividend.removeValue(forKey: "amount")
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            #expect(body["operationName"] as? String == "FetchActivityFeedItems")
            let variables = try #require(body["variables"] as? [String: Any])
            let condition = variables["condition"] as? [String: Any]
            #expect(condition?["accountIds"] as? [String] == [self.account.id])
            if variables["cursor"] as? String == "next-example-page" {
                return try self.response(url, self.feed([deposit, interest, stockLending, incompleteDividend]))
            }
            return try self.response(url, self.feed([deposit, refund, pending, cardPayment], cursor: "next-example-page"))
        }

        let result = try await download()
        #expect(result.transactions.map(\.id) == ["example-deposit", "example-interest", "example-lending"])
        #expect(result.transactions.map(\.transactionType) == [.deposit, .interest, .stockLending])
        #expect(result.transactions.allSatisfy { $0.netCashAmount == "18.25" })
        #expect(result.skippedActivities == ["REFUND (unsupported activity)": 1, "DIVIDEND (cash amount or direction unavailable)": 1])
    }

    @Test
    func keepsNetDividendPayoutAndValidatesEmbeddedTax() async throws {
        let dividend = activity(id: "example-dividend", type: "DIVIDEND", fields: [
            "subType": "CASH_DIVIDEND", "assetSymbol": "FUND", "assetQuantity": "10",
            "grossDividendRate": "2.25", "withholdingTaxAmount": "4.25",
        ])
        let unreconciled = dividend.merging(["canonicalId": "example-unreconciled", "withholdingTaxAmount": "4.20"]) { _, new in new }
        mockHTTPClient.graphQLRequestHandler = { url, _ in
            try self.response(url, self.feed([dividend, unreconciled]))
        }
        let result = try await download()
        #expect(result.transactions.count == 1)
        #expect(result.transactions.first?.netCashAmount == "18.25")
        #expect(result.transactions.first?.embeddedWithholdingTaxAmount == "4.25")
        #expect(result.skippedActivities == ["DIVIDEND / CASH_DIVIDEND (withholding could not be reconciled with the cash dividend)": 1])
    }

    @Test
    func downloadsCurrencyConversionWithBothAmountsAndOneActivityID() async throws {
        let conversion = activity(
            id: "example-conversion", type: "FUNDS_CONVERSION", fields: ["externalCanonicalId": "conversion-detail", "currency": "USD", "amount": "30"]
        )
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            if body["operationName"] as? String == "FetchActivityFeedItems" {
                return try self.response(url, self.feed([conversion]))
            }
            #expect(body["operationName"] as? String == "FetchInternalTransfer")
            #expect((body["variables"] as? [String: String])?["id"] == "conversion-detail")
            return try self.response(url, ["internalTransfer": ["amount": "40", "currency": "CAD", "fxAdjustedAmount": "30", "fxRate": "0.75"]])
        }
        let result = try await download()
        #expect(result.transactions.map(\.transactionType) == [.currencyConversionSell, .currencyConversionBuy])
        #expect(result.transactions.map(\.id) == ["example-conversion", "example-conversion"])
        #expect(result.transactions.map(\.symbol) == ["CAD", "USD"])
        #expect(result.transactions.map(\.quantity) == ["-40", "30"])
        #expect(result.skippedActivities.isEmpty)
    }

    @Test
    func downloadsDomesticTradeAndWarnsForCrossCurrencyFill() async throws {
        let trades = ["domestic-order", "cross-currency-order"].map {
            activity(id: "activity-\($0)", type: "DIY_BUY", fields: [
                "subType": "FRACTIONAL_ORDER", "externalCanonicalId": $0, "assetQuantity": "2.5", "assetSymbol": "FUND", "amount": "75"
            ])
        }
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            switch body["operationName"] as? String {
            case "FetchActivityFeedItems":
                return try self.response(url, self.feed(trades))
            case "FetchAccounts":
                return try self.response(url, ["accounts": [["id": self.account.id, "branch": "example-branch"]]])
            default:
                #expect(body["operationName"] as? String == "FetchOrderServiceExtendedOrderActivityDetails")
                let variables = try #require(body["variables"] as? [String: String])
                #expect(variables["branchId"] == "example-branch")
                let fill = [
                    "canonicalAccountId": self.account.id, "side": "buy", "fillQuantity": "2.5", "averageFillPrice": "30",
                    "filledValue": "75", "filledNetValue": "75", "filledTotalFee": "0", "orderCurrency": "CAD",
                    "securityCurrency": variables["externalId"] == "domestic-order" ? "CAD" : "USD"
                ]
                return try self.response(url, ["orderServiceExtendedOrderByExternalId": fill])
            }
        }
        let result = try await download()
        #expect(result.transactions.map(\.id) == ["activity-domestic-order"])
        #expect(result.transactions.first?.netCashAmount == "-75")
        #expect(result.transactions.first?.marketPriceAmount == "30")
        #expect(result.skippedActivities == ["DIY_BUY / FRACTIONAL_ORDER 2024-03-05 FUND (security currency USD differs from activity currency CAD)": 1])
    }

    @Test
    func managedTradeErrorsIncludeDateSymbolAndFailedCheck() async throws {
        let buy = activity(id: "example-managed-buy", type: "MANAGED_BUY", fields: [
            "externalCanonicalId": "example-buy-order", "assetQuantity": "2.5", "assetSymbol": "GROWTH", "amount": "75",
        ])
        let sell = activity(id: "example-managed-sell", type: "MANAGED_SELL", fields: [
            "externalCanonicalId": "example-sell-order", "assetQuantity": "2.5", "assetSymbol": "VALUE", "amount": "76",
            "occurredAt": "2024-03-06T06:30:00Z",
        ])
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            if body["operationName"] as? String == "FetchActivityFeedItems" {
                return try self.response(url, self.feed([buy, sell]))
            }
            #expect(body["operationName"] as? String == "FetchSoOrdersOrderFill")
            let variables = try #require(body["variables"] as? [String: String])
            let id = variables["ordersServiceOrderId"]
            #expect(id == "example-buy-order" || id == "example-sell-order")
            let fill: [String: Any] = ["quantity": "2.5", "averagePrice": ["amount": "30", "currency": "CAD"]]
            let order: [String: Any] = ["fill": id == "example-buy-order" ? NSNull() : fill]
            return try self.response(url, ["orderServiceOrder": order])
        }

        let result = try await download()
        let difference = "fill quantity × average price is 75 CAD, but activity cash amount is 76 CAD. Difference 1 CAD exceeds the 0.01 CAD tolerance"
        #expect(result.transactions.isEmpty)
        #expect(result.skippedActivities == [
            "MANAGED_BUY 2024-03-05 GROWTH (order has no fill)": 1,
            "MANAGED_SELL 2024-03-06 VALUE (\(difference))": 1,
        ])
    }

    @Test(arguments: [
        ("MANAGED_BUY", "105.08", "1.401", "1.401", "2.5"),
        ("MANAGED_SELL", "120", "0.625", "1.6", "-2.5"),
    ])
    func downloadsManagedTradeWithReconciledExchangeRate(
        type: String, cash: String, rate: String, expectedRate: String, expectedQuantity: String
    ) async throws {
        let result = try await downloadManagedTrade(type: type, cash: cash, rate: rate)
        let transaction = try #require(result.transactions.first)
        #expect(result.transactions.count == 1)
        #expect(result.skippedActivities.isEmpty)
        #expect(transaction.quantity == expectedQuantity)
        #expect(transaction.netCashAmount == (type == "MANAGED_BUY" ? "-\(cash)" : cash))
        #expect(transaction.netCashCurrency == "CAD")
        #expect(transaction.marketPriceAmount == "30")
        #expect(transaction.marketPriceCurrency == "USD")
        #expect(transaction.marketValueAmount == "75")
        #expect(transaction.marketValueCurrency == "USD")
        #expect(transaction.fxRate == expectedRate)
    }

    @Test(arguments: [
        (nil as String?, "USD fill settled in CAD has no fill exchange rate"),
        ("0", "USD fill settled in CAD has an invalid fill exchange rate"),
        ("1.5", "75 USD at rate 1.5 gives 112.5 or 50 CAD, but activity cash amount is 120 CAD"),
    ])
    func skipsManagedTradeWithoutReconcilingExchangeRate(rate: String?, reason: String) async throws {
        let result = try await downloadManagedTrade(type: "MANAGED_SELL", cash: "120", rate: rate)
        #expect(result.transactions.isEmpty)
        #expect(result.skippedActivities == ["MANAGED_SELL 2024-03-05 FUND (\(reason))": 1])
    }

    private func downloadManagedTrade(type: String, cash: String, rate: String?) async throws -> TransactionDownload {
        let trade = activity(id: "example-activity", type: type, fields: [
            "externalCanonicalId": "example-order", "assetQuantity": "2.5", "assetSymbol": "FUND", "amount": cash,
            "amountSign": type == "MANAGED_BUY" ? "negative" : "positive",
        ])
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            if body["operationName"] as? String == "FetchActivityFeedItems" {
                return try self.response(url, self.feed([trade]))
            }
            #expect(body["operationName"] as? String == "FetchSoOrdersOrderFill")
            let fill: [String: Any] = [
                "quantity": "2.5", "exchangeRate": rate as Any? ?? NSNull(), "averagePrice": ["amount": "30", "currency": "USD"],
            ]
            return try self.response(url, ["orderServiceOrder": ["fill": fill]])
        }
        return try await download()
    }

    @Test
    func downloadsPaymentFromCardAccount() async throws {
        let card = MockAccount(id: "example-card", accountType: .creditCard, currency: "CAD", number: "EXAMPLE-CARD")
        let payment = [
            "accountId": card.id, "externalCanonicalId": "example-card-payment", "subType": "PAYMENT", "status": "settled",
            "occurredAt": "2024-11-18T14:00:00.000000-05:00", "amount": "42.50", "amountSign": "positive", "currency": "CAD",
        ]
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            if body["operationName"] as? String == "FetchActivityFeedItems" {
                return try self.response(url, self.feed([payment]))
            }
            #expect(body["operationName"] as? String == "CreditCardActivity")
            let details: [String: Any] = [
                "originalAmount": "42.50", "originalCurrency": "CAD", "isForeign": false, "settledAt": "2024-11-18 14:05:00 EST",
            ]
            return try self.response(url, ["a0": details])
        }

        let result = try await download(account: card)
        #expect(result.transactions.map(\.id) == ["example-card-payment"])
        #expect(result.transactions.map(\.transactionType) == [.payment])
        #expect(result.transactions.map(\.netCashAmount) == ["42.50"])
        #expect(result.transactions.first?.effectiveDate == ISO8601DateFormatter().date(from: "2024-11-18T19:05:00Z"))
        #expect(result.skippedActivities.isEmpty)
    }

    @Test
    func unsupportedCardActivityDoesNotRequestCardDetails() async throws {
        let card = MockAccount(id: "example-card", accountType: .creditCard, currency: "CAD", number: "EXAMPLE-CARD")
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            #expect(body["operationName"] as? String == "FetchActivityFeedItems")
            return try self.response(url, self.feed([["subType": "EXAMPLE_UNSUPPORTED"]]))
        }
        let result = try await download(account: card)
        #expect(result.transactions.isEmpty)
        #expect(result.skippedActivities == ["CREDIT_CARD / EXAMPLE_UNSUPPORTED (unsupported activity)": 1])
    }
}

extension WealthsimpleActivityDownloaderTests {
    @Test
    func downloadsMarginInterestAndEFTWithdrawal() async throws {
        let marginInterest = activity(id: "example-margin-interest", type: "INTEREST_CHARGE", fields: [
            "subType": "MARGIN_INTEREST", "amount": "4.50", "amountSign": "negative", "currency": "USD",
        ])
        let withdrawal = activity(id: "example-eft-withdrawal", type: "WITHDRAWAL", fields: [
            "subType": "EFT", "amount": "123.45", "amountSign": "negative",
        ])
        mockHTTPClient.graphQLRequestHandler = { url, request in
            let body = try self.graphQLBody(request)
            #expect(body["operationName"] as? String == "FetchActivityFeedItems")
            return try self.response(url, self.feed([marginInterest, withdrawal]))
        }

        let result = try await download()
        #expect(result.transactions.map(\.id) == ["example-margin-interest", "example-eft-withdrawal"])
        #expect(result.transactions.map(\.transactionType) == [.chargedInterest, .withdrawal])
        #expect(result.transactions.map(\.netCashAmount) == ["-4.5", "-123.45"])
        #expect(result.transactions.map(\.netCashCurrency) == ["USD", "CAD"])
        #expect(result.skippedActivities.isEmpty)
    }
}
