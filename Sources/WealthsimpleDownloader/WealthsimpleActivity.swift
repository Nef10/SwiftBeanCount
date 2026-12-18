import Foundation

struct WealthsimpleActivityTransaction: Transaction {
    let id: String
    let accountId: String
    let transactionType: TransactionType
    let description: String
    let symbol: String
    let quantity: String
    let marketPriceAmount: String
    let marketPriceCurrency: String
    let marketValueAmount: String
    let marketValueCurrency: String
    let netCashAmount: String
    let netCashCurrency: String
    let fxRate: String
    let processDate: Date
    let effectiveDate: Date
    let activityGroupID: String?
    let opposingAccountID: String?
    let dividendRecordDate: String?
    let embeddedWithholdingTaxAmount: String?

    init(
        activity: WealthsimpleActivity,
        type: TransactionType,
        date: Date,
        cash: WealthsimpleActivity.Money,
        asset: (symbol: String, quantity: String)? = nil,
        trade: (price: WealthsimpleActivity.Money, value: WealthsimpleActivity.Money)? = nil,
        rate: Decimal = 1,
        embeddedTax: Decimal? = nil
    ) {
        id = activity.canonicalId
        accountId = activity.accountId
        transactionType = type
        description = activity.eTransferName ?? activity.aftOriginatorName ?? ""
        symbol = asset?.symbol ?? cash.currency
        quantity = asset?.quantity ?? cash.amount.description
        marketPriceAmount = trade?.price.amount.description ?? "1"
        marketPriceCurrency = trade?.price.currency ?? cash.currency
        marketValueAmount = trade?.value.amount.description ?? abs(cash.amount).description
        marketValueCurrency = trade?.value.currency ?? cash.currency
        netCashAmount = cash.amount.description
        netCashCurrency = cash.currency
        fxRate = rate.description
        processDate = date
        effectiveDate = date
        switch type {
        case .currencyConversionBuy, .currencyConversionSell:
            activityGroupID = activity.canonicalId
        case .transferIn, .transferOut:
            activityGroupID = activity.groupId
        default:
            activityGroupID = nil
        }
        opposingAccountID = activity.opposingAccountId
        dividendRecordDate = activity.recordDate
        embeddedWithholdingTaxAmount = embeddedTax?.description
    }
}

struct WealthsimpleActivity: Decodable {
    struct Money {
        let amount: Decimal
        let currency: String
    }

    let canonicalId: String
    let externalCanonicalId: String?
    let accountId: String
    let type: String
    let subType: String?
    let unifiedStatus: String?
    let occurredAt: String
    let amount: String?
    let amountSign: String?
    let currency: String?
    let assetQuantity: String?
    let assetSymbol: String?
    let groupId: String?
    let opposingAccountId: String?
    let transferType: String?
    let recordDate: String?
    let withholdingTaxAmount: String?
    let grossDividendRate: String?
    let aftOriginatorName: String?
    let eTransferName: String?

    var name: String {
        [type, subType].compactMap(\.self).joined(separator: " / ")
    }

    var cashType: TransactionType? {
        switch (type, subType) {
        case ("DEPOSIT", "AFT"), ("DEPOSIT", "E_TRANSFER"):
            return .deposit
        case ("WITHDRAWAL", "AFT"), ("WITHDRAWAL", "EFT"), ("WITHDRAWAL", "E_TRANSFER"):
            return .withdrawal
        case ("INTEREST", nil):
            return .interest
        case ("INTEREST_CHARGE", "MARGIN_INTEREST"):
            return .chargedInterest
        case ("INTEREST", "FPL_INTEREST"):
            return .stockLending
        case ("FEE", "MANAGEMENT_FEE"):
            return .fee
        case ("PROMOTION", "INCENTIVE_BONUS"):
            return .giveawayBonus
        case ("REIMBURSEMENT", "CASHBACK"):
            return .cashbackBonus
        case ("REIMBURSEMENT", "ACCOUNTING_REIMBURSEMENT"), ("REIMBURSEMENT", "ETF_REBATE"), ("REIMBURSEMENT", "MISSED_RETURNS"):
            return .reimbursement
        case ("DIVIDEND", nil), ("DIVIDEND", "CASH_DIVIDEND"), ("DIVIDEND", "DIY_DIVIDEND"):
            return .dividend
        case ("DIVIDEND", "MANUFACTURED_DIVIDEND"):
            return .manufacturedDividend
        case ("NON_RESIDENT_TAX", nil):
            return .nonResidentWithholdingTax
        case ("INTERNAL_TRANSFER", "SOURCE") where transferType == "partial_in_cash":
            return .transferOut
        case ("INTERNAL_TRANSFER", "DESTINATION") where transferType == "partial_in_cash":
            return .transferIn
        default:
            return nil
        }
    }

    var tradeType: TransactionType? {
        switch (type, subType) {
        case ("DIY_BUY", "MARKET_ORDER"), ("DIY_BUY", "FRACTIONAL_ORDER"),
             ("DIY_BUY", "RECURRING_ORDER"), ("DIY_BUY", "DIVIDEND_REINVESTMENT"), ("MANAGED_BUY", nil):
            return .buy
        case ("DIY_SELL", "MARKET_ORDER"), ("DIY_SELL", "FRACTIONAL_ORDER"), ("MANAGED_SELL", nil):
            return .sell
        default:
            return nil
        }
    }

    var processDate: Date? {
        // The feed timestamps are UTC. The UTC calendar day matches the date used on the ledger.
        let day = occurredAt.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard day.count == 3 else {
            return nil
        }
        let calendar = Calendar(identifier: .gregorian)
        let parts = DateComponents(year: day[0], month: day[1], day: day[2])
        guard let date = calendar.date(from: parts) else {
            return nil
        }
        let validated = calendar.dateComponents([.year, .month, .day], from: date)
        return validated.year == parts.year && validated.month == parts.month && validated.day == parts.day ? date : nil
    }

    var signedAmount: Decimal? {
        guard let value = Self.decimal(amount), value >= .zero else {
            return nil
        }
        switch amountSign {
        case "positive":
            return value
        case "negative":
            return -value
        default:
            return nil
        }
    }

    static func decimal(_ value: String?) -> Decimal? {
        guard let value, value.range(of: #"^[+-]?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil else {
            return nil
        }
        return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
    }
}
