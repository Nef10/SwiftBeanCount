import Foundation

extension WealthsimpleActivityDownloader {
    private struct TradeFill {
        let quantity: Decimal
        let price: WealthsimpleActivity.Money

        var gross: Decimal { quantity * price.amount }
    }

    private struct TradeFillValidationError: Error {
        let reason: String

        init(_ reason: String) {
            self.reason = reason
        }
    }

    private static let orderQuery = """
        query FetchOrderServiceExtendedOrderActivityDetails($branchId: String!, $externalId: String!) {
            orderServiceExtendedOrderByExternalId(branchId: $branchId, externalId: $externalId) {
                canonicalAccountId side fillQuantity averageFillPrice filledValue filledNetValue filledExchangeRate filledTotalFee
                securityCurrency orderCurrency
            }
        }
        """

    private static let fillQuery = """
        query FetchSoOrdersOrderFill($ordersServiceOrderId: ID!) {
            orderServiceOrder(id: $ordersServiceOrderId) {
                fill { quantity exchangeRate averagePrice { amount currency } }
            }
        }
        """

    private static let fillTolerance = Decimal(1) / 100

    func mapTrade(
        _ activity: WealthsimpleActivity,
        type: TransactionType,
        date: Date,
        currency: String,
        branch: String?
    ) async throws -> Mapping {
        guard let symbol = activity.assetSymbol, !symbol.isEmpty else {
            return .skipped("missing security symbol")
        }
        guard let orderID = activity.externalCanonicalId, !orderID.isEmpty else {
            return .skipped("missing external order ID")
        }
        guard let amount = WealthsimpleActivity.decimal(activity.amount), amount >= .zero else {
            return .skipped("missing or invalid activity cash amount")
        }
        guard activity.amountSign == "positive" || activity.amountSign == "negative" else {
            return .skipped("missing or invalid activity cash direction")
        }
        let value = WealthsimpleActivity.Money(amount: amount, currency: currency)
        let fill: TradeFill
        let rate: Decimal
        do {
            (fill, rate) = try await validatedTradeFill(activity, orderID: orderID, value: value, branch: branch)
        } catch let error as TradeFillValidationError {
            return .skipped(error.reason)
        }
        let isBuy = type == .buy
        let cash = WealthsimpleActivity.Money(amount: isBuy ? -amount : amount, currency: currency)
        let tradeValue = fill.price.currency == currency ? value : WealthsimpleActivity.Money(amount: fill.gross, currency: fill.price.currency)
        let quantity = isBuy ? fill.quantity : -fill.quantity
        return .transactions([
            WealthsimpleActivityTransaction(
                activity: activity, type: type, date: date, cash: cash, asset: (symbol, quantity.description), trade: (fill.price, tradeValue), rate: rate
            )
        ])
    }

    private func validatedTradeFill(
        _ activity: WealthsimpleActivity,
        orderID: String,
        value: WealthsimpleActivity.Money,
        branch: String?
    ) async throws -> (TradeFill, Decimal) {
        let result: (TradeFill, Decimal)
        if activity.type.hasPrefix("MANAGED_") {
            result = try await managedFill(orderID: orderID, value: value)
        } else {
            guard let branch, !branch.isEmpty else {
                throw TradeFillValidationError("missing order branch")
            }
            result = (try await selfDirectedFill(activity, orderID: orderID, branch: branch, value: value), 1)
        }
        let (fill, _) = result
        let activityQuantity = try decimalField(activity.assetQuantity, named: "activity quantity")
        guard abs(activityQuantity) == fill.quantity else {
            throw TradeFillValidationError("fill quantity \(fill.quantity) differs from activity quantity \(activityQuantity)")
        }
        return result
    }

    private func managedFill(orderID: String, value: WealthsimpleActivity.Money) async throws -> (TradeFill, Decimal) {
        let data = try await request("FetchSoOrdersOrderFill", query: Self.fillQuery, variables: ["ordersServiceOrderId": orderID])
        guard let order = data["orderServiceOrder"] as? [String: Any] else {
            throw TradeFillValidationError("FetchSoOrdersOrderFill returned no order")
        }
        guard let fill = order["fill"] as? [String: Any] else {
            throw TradeFillValidationError("order has no fill")
        }
        guard let price = fill["averagePrice"] as? [String: Any] else {
            throw TradeFillValidationError("fill has no average price")
        }
        guard let currency = price["currency"] as? String, !currency.isEmpty else {
            throw TradeFillValidationError("missing average price currency")
        }
        let tradeFill = try positiveFill(quantity: fill["quantity"] as? String, price: price["amount"] as? String, currency: currency)
        if currency != value.currency {
            let rate = try reconcileManagedExchangeRate(fill["exchangeRate"], fill: tradeFill, cash: value)
            return (tradeFill, rate)
        }
        try checkExchangeRate(fill["exchangeRate"])
        try reconcileFillValue(tradeFill, expected: value.amount, currency: value.currency, field: "activity cash amount")
        return (tradeFill, 1)
    }

    private func reconcileManagedExchangeRate(
        _ rawRate: Any?,
        fill: TradeFill,
        cash: WealthsimpleActivity.Money
    ) throws(TradeFillValidationError) -> Decimal {
        let currencies = "\(fill.price.currency) fill settled in \(cash.currency)"
        let rateText = rawRate as? String
        guard let rawRate, !(rawRate is NSNull), rateText?.isEmpty != true else {
            throw TradeFillValidationError("\(currencies) has no fill exchange rate")
        }
        guard let rate = WealthsimpleActivity.decimal(rateText), rate > .zero else {
            throw TradeFillValidationError("\(currencies) has an invalid fill exchange rate")
        }
        guard cash.amount > .zero else {
            throw TradeFillValidationError("\(currencies) has a zero activity cash amount")
        }
        let multiplied = fill.gross * rate
        let divided = fill.gross / rate
        let multiplyMatches = abs(multiplied - cash.amount) <= Self.fillTolerance
        let divideMatches = abs(divided - cash.amount) <= Self.fillTolerance
        switch (multiplyMatches, divideMatches) {
        case (true, false):
            return rate
        case (false, true):
            return 1 / rate
        case (true, true):
            guard rate == 1 else {
                throw TradeFillValidationError("\(currencies) matches the activity cash amount in both exchange rate directions")
            }
            return rate
        case (false, false):
            let amounts = "\(fill.gross) \(fill.price.currency) at rate \(rate) gives \(multiplied) or \(divided) \(cash.currency)"
            throw TradeFillValidationError("\(amounts), but activity cash amount is \(cash.amount) \(cash.currency)")
        }
    }

    private func selfDirectedFill(
        _ activity: WealthsimpleActivity,
        orderID: String,
        branch: String,
        value: WealthsimpleActivity.Money
    ) async throws -> TradeFill {
        let data = try await request(
            "FetchOrderServiceExtendedOrderActivityDetails", query: Self.orderQuery, variables: ["branchId": branch, "externalId": orderID]
        )
        guard let order = data["orderServiceExtendedOrderByExternalId"] as? [String: Any] else {
            throw TradeFillValidationError("FetchOrderServiceExtendedOrderActivityDetails returned no order")
        }
        guard order["canonicalAccountId"] as? String == activity.accountId else {
            throw TradeFillValidationError("order account does not match the activity account")
        }
        let expectedSide = activity.tradeType == .buy ? "buy" : "sell"
        guard (order["side"] as? String)?.lowercased() == expectedSide else {
            throw TradeFillValidationError("order side does not match the activity side \(expectedSide)")
        }
        try checkCurrency(order["securityCurrency"] as? String, expected: value.currency, field: "security currency")
        try checkCurrency(order["orderCurrency"] as? String, expected: value.currency, field: "order currency")
        try checkExchangeRate(order["filledExchangeRate"])
        let fee = try decimalField(order["filledTotalFee"] as? String, named: "filled fee")
        guard fee == .zero else {
            throw TradeFillValidationError("filled fee is \(fee) \(value.currency), expected zero")
        }
        let fill = try positiveFill(quantity: order["fillQuantity"] as? String, price: order["averageFillPrice"] as? String, currency: value.currency)
        try reconcileOrderValues(order, fill: fill, value: value)
        return fill
    }

    private func reconcileOrderValues(
        _ order: [String: Any],
        fill: TradeFill,
        value: WealthsimpleActivity.Money
    ) throws(TradeFillValidationError) {
        let gross = abs(try decimalField(order["filledValue"] as? String, named: "gross fill value"))
        let net = abs(try decimalField(order["filledNetValue"] as? String, named: "net fill value"))
        let currency = value.currency
        guard gross == net else {
            throw TradeFillValidationError("gross fill value \(gross) \(currency) differs from net fill value \(net) \(currency)")
        }
        guard net == value.amount else {
            throw TradeFillValidationError("net fill value \(net) \(currency) differs from activity cash amount \(value.amount) \(currency)")
        }
        try reconcileFillValue(fill, expected: gross, currency: currency, field: "gross fill value")
    }

    private func positiveFill(quantity: String?, price: String?, currency: String) throws(TradeFillValidationError) -> TradeFill {
        let units = try decimalField(quantity, named: "fill quantity")
        guard units > .zero else {
            throw TradeFillValidationError("fill quantity \(units) must be positive")
        }
        let unitPrice = try decimalField(price, named: "average fill price")
        guard unitPrice > .zero else {
            throw TradeFillValidationError("average fill price \(unitPrice) must be positive")
        }
        return TradeFill(quantity: units, price: WealthsimpleActivity.Money(amount: unitPrice, currency: currency))
    }

    private func decimalField(_ value: String?, named field: String) throws(TradeFillValidationError) -> Decimal {
        guard let decimal = WealthsimpleActivity.decimal(value) else {
            throw TradeFillValidationError("missing or invalid \(field)")
        }
        return decimal
    }

    private func checkCurrency(_ actual: String?, expected: String, field: String) throws(TradeFillValidationError) {
        guard let actual, !actual.isEmpty else {
            throw TradeFillValidationError("missing \(field)")
        }
        guard actual == expected else {
            throw TradeFillValidationError("\(field) \(actual) differs from activity currency \(expected)")
        }
    }

    private func checkExchangeRate(_ rawRate: Any?) throws(TradeFillValidationError) {
        guard let rawRate, !(rawRate is NSNull) else {
            return
        }
        guard let rate = WealthsimpleActivity.decimal(rawRate as? String) else {
            throw TradeFillValidationError("invalid fill exchange rate")
        }
        guard rate == 1 else {
            throw TradeFillValidationError("fill exchange rate is \(rate), expected 1")
        }
    }

    private func reconcileFillValue(
        _ fill: TradeFill,
        expected: Decimal,
        currency: String,
        field: String
    ) throws(TradeFillValidationError) {
        let fillValue = fill.gross
        let difference = abs(fillValue - expected)
        guard difference <= Self.fillTolerance else {
            let amounts = "fill quantity × average price is \(fillValue) \(currency), but \(field) is \(expected) \(currency)"
            throw TradeFillValidationError("\(amounts). Difference \(difference) \(currency) exceeds the 0.01 \(currency) tolerance")
        }
    }
}
