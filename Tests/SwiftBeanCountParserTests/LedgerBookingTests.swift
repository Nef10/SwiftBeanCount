import SwiftBeanCountModel
import SwiftBeanCountParser
import Testing

struct LedgerBookingTests {
    @Test(arguments: ["STRICT", "FIFO", "LIFO"], ["-1001.32", "-500.00"])
    func loadingLotWithoutCostCompletes(bookingMethod: String, reduction: String) throws {
        let ledger = Parser.parse(string: """
            2024-01-01 open Assets:Stock WSE300 "\(bookingMethod)"
            2024-01-05 * "Test" "Unresolved cost"
              Assets:Stock 1001.32 WSE300 {2024-01-05}
            2024-01-06 * "Test" "Reduce lot"
              Assets:Stock \(reduction) WSE300 {2024-01-05}
            """)

        #expect(ledger.parsingErrors.isEmpty)
        #expect(ledger.transactions.count == 2)
        #if RustLedger
        #expect(ledger.errors.isEmpty)
        for transaction in ledger.transactions {
            _ = try transaction.balance(in: ledger)
        }
        #else
        let error = ledger.ledgerErrors.first { $0.contains("has no cost amount") }
        #expect(error != nil, "\(ledger.ledgerErrors)")
        #expect(error?.contains("WSE300 {2024-01-05}") == true)
        #endif
    }

    @Test(arguments: [("12", "24"), ("0", "0")])
    func explicitNoneBooksAtAuthoredCost(cost: String, proceeds: String) throws {
        let ledger = Parser.parse(string: """
            2024-01-01 close Assets:Stock
            2023-01-01 open Assets:Stock STOCK "NONE"
            2023-01-01 open Assets:Cash USD
            2023-01-02 * "Test" "Buy"
              Assets:Stock 1 STOCK {10 USD}
              Assets:Cash -10 USD
            2023-01-03 * "Test" "Sell"
              Assets:Stock -2 STOCK {\(cost) USD}
              Assets:Cash \(proceeds) USD
            """)

        let stock = try #require(ledger.accounts.first { $0.name.fullName == "Assets:Stock" })
        #expect(stock.bookingMethod == .noBooking)
        #expect(stock.commoditySymbol == "STOCK")
        #expect(stock.closing != nil)
        #expect(ledger.description.contains("open Assets:Stock STOCK \"NONE\""))
        let sale = try #require(ledger.transactions.last)
        #expect(sale.postings.count == 2)
        #expect(try sale.balance(in: ledger).amounts["USD"] == 0)
        #expect(ledger.errors.isEmpty)
    }

    @Test
    func ledgerDefaultAppliesToImplicitAccountsAndPreservesExplicitStrict() throws {
        let ledger = Parser.parse(string: """
            option "booking_method" "FIFO"
            2024-01-01 open Assets:Cash USD "STRICT"
            2024-01-01 open Assets:Broker USD
            option "booking_method" "NONE"
            2024-01-02 * "Test" "Transfer"
              Assets:Broker 100 USD
              Assets:Cash -100 USD
            2024-01-03 * "Test" "Implicit account"
              Assets:Broker 10 USD
              Equity:Offset -10 USD
            """)

        #expect(ledger.accounts.count == 3)
        #expect(ledger.accounts.first { $0.name.fullName == "Assets:Broker" }?.bookingMethod == .noBooking)
        #expect(ledger.accounts.first { $0.name.fullName == "Equity:Offset" }?.bookingMethod == .noBooking)
        #expect(ledger.accounts.first { $0.name.fullName == "Assets:Cash" }?.bookingMethod == .strict)
        #expect(ledger.description.contains("open Assets:Cash USD \"STRICT\""))
        #expect(ledger.transactions.count == 2)
        let transfer = try #require(ledger.transactions.first)
        #expect(transfer.postings.count == 2)
        #expect(try transfer.balance(in: ledger).amounts["USD"] == 0)
        #expect(ledger.parsingErrors.isEmpty)
    }

    @Test
    func noneDoesNotInferMissingCostFromExistingLot() {
        let ledger = Parser.parse(string: """
            2024-01-01 open Assets:Stock STOCK "NONE"
            2024-01-01 open Assets:Cash USD
            2024-01-02 * "Test" "Buy"
              Assets:Stock 1 STOCK {10 USD}
              Assets:Cash -10 USD
            2024-01-03 * "Test" "Sell with unspecified cost"
              Assets:Stock -1 STOCK {}
              Assets:Cash 10 USD
            """)

        #expect(ledger.parsingErrors.isEmpty)
        #expect(ledger.transactions.last?.postings.count == 2)
        #if RustLedger
        let sale = ledger.transactions.last
        // RustLedger supplies a resolved cost for this reduction.
        #expect(sale?.postings.first?.cost?.amount?.number == 10)
        #expect((try? sale?.balance(in: ledger).amounts["USD"]) == 0)
        #else
        #expect(ledger.ledgerErrors.contains { $0.contains("does not have an amount in the cost") })
        #endif
    }
}
