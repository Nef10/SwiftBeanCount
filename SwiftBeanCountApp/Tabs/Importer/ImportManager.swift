//
//  ImportManager.swift
//  SwiftBeanCountApp
//
//  Created by Steffen Kötte on 2024-12-06.
//

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import Foundation
import OSLog
import SimpleKeychain
@preconcurrency import SwiftBeanCountImporter
import SwiftBeanCountModel

private enum ImportPhase {
    case setupImporters
    case importing
    case done
}

/// Proposed directives collected during an import. These are not a processed ledger.
struct ImportBatch {
    private struct PriceKey: Hashable {
        let commodity: CommoditySymbol
        let quoteCommodity: CommoditySymbol
        let date: Date
    }

    var transactions = [Transaction]()
    var balances = [Balance]()
    private(set) var prices = [Price]()
    private var priceKeys = Set<PriceKey>()

    mutating func add(_ price: Price) {
        let key = PriceKey(commodity: price.commoditySymbol, quoteCommodity: price.amount.commoditySymbol, date: price.date)
        guard priceKeys.insert(key).inserted else {
            return
        }
        prices.append(price)
    }
}

class ImportManager: ObservableObject {

    private struct ImportFailure {
        let message: String
        let completion: (() -> Void)?
    }

    @Published var resultBatch = ImportBatch()
    @Published var showLoadingIndicator = true
    @Published var loadingMessage: String? = "Organizing imports"
    @Published var showErrorAlert = false
    @Published var errorMessage = ""

    // Sheets
    @Published var duplicateVM: DuplicateViewModel?
    @Published var inputRequestVM: InputRequestViewModel?
    @Published var dataEntryVM: DataEntryViewModel?

    private var currentImporter: SwiftBeanCountImporter.Importer?
    private var importers = [SwiftBeanCountImporter.Importer]()
    private var importPhase: ImportPhase = .setupImporters

#if canImport(AppKit)
    private var window: NSWindow?
#endif

    private var transaction: ImportedTransaction?
    private var inputRequestCompletion: ((String) -> Bool)?
    private let keychain = SimpleKeychain(accessibility: .whenUnlocked)

    @MainActor private var errors = [ImportFailure]()
    @MainActor private var presentedError: ImportFailure?

    func startImporting(_ imports: [ImportType], from ledgerManager: LedgerManager) async {
        let ledger = try? await ledgerManager.getLedgerContent()
        var setupErrors = [String]()
        importers = imports.compactMap {
            switch $0 {
            case let .csv(fileURL):
                if let importer = ImporterFactory.new(ledger: ledger, url: fileURL) {
                    return importer
                }
                setupErrors.append("Unable to find importer for: \(fileURL)")
            case let .text(transaction, balance):
                if let importer = ImporterFactory.new(ledger: ledger, transaction: transaction, balance: balance) {
                    return importer
                }
                setupErrors.append("Unable to find importer for text: \(transaction) \(balance)")
            case let .download(name):
                if let importer = ImporterFactory.new(ledger: ledger, name: name) {
                    return importer
                }
                setupErrors.append("Unable to find importer for download: \(name)")
            }
            return nil
        }
        await enqueueSetupErrors(setupErrors)
        await continueImport()
    }

    @MainActor
    func dismissError() {
        guard let presentedError else {
            return
        }
        self.presentedError = nil
        showErrorAlert = false
        Task {
            if let completion = presentedError.completion {
                completion()
                showNextError()
            } else {
                await continueImport()
            }
        }
    }

    @MainActor
    func skipDuplicateImport() {
        duplicateVM = nil
        Task {
            await continueImport()
        }
    }

    @MainActor
    func importDuplicate() {
        guard let duplicateViewModel = duplicateVM else {
            Logger.importer.error("Duplicate view model not found when trying to import duplicate")
            return
        }
        duplicateVM = nil
        importTransaction(duplicateViewModel.importedTransaction)
    }

    func handleInputSubmit(_ result: String) {
        Task { @MainActor in
            let completion = inputRequestCompletion
            let currentInputVM = inputRequestVM
            inputRequestVM = nil

            guard let completion else {
                return
            }
            if !completion(result) {
                // re-request in case of invalid input
                if let currentInputVM {
                    presentInputRequest(importerName: currentInputVM.importerName,
                                        inputName: currentInputVM.inputName,
                                        inputType: currentInputVM.inputType)
                }
            }
        }
    }

    @MainActor
    func cancelInput() {
        inputRequestVM = nil
        Task {
            // skip current importer without the required input
            await nextImporter()
        }
    }

    @MainActor
    func importTransaction(_ transaction: Transaction) {
        dataEntryVM = nil
        resultBatch.transactions.append(transaction)
        Task {
            await nextTransaction()
        }
    }

    @MainActor
    func skipTransaction() {
        dataEntryVM = nil
        Task {
            await nextTransaction()
        }
    }

    @MainActor
    func skipImporter() {
        dataEntryVM = nil
        finishImporter()
    }

    @MainActor
    private func enqueueSetupErrors(_ messages: [String]) {
        errors.append(contentsOf: messages.map { ImportFailure(message: $0, completion: nil) })
    }

    @MainActor
    private func continueImport() async {
        guard !showNextError() else {
            return
        }
        switch importPhase {
        case .setupImporters:
            await nextImporter()
        case .importing:
            await nextTransaction()
        case .done:
            break
        }
    }

    @MainActor
    @discardableResult
    private func showNextError() -> Bool {
        if presentedError != nil {
            return true
        }
        guard !errors.isEmpty else {
            return false
        }
        let error = errors.removeFirst()
        presentedError = error
        errorMessage = error.message
        showErrorAlert = true
        return true
    }

    @MainActor
    private func showLoadingIndicator(_ show: Bool, message: String? = nil) {
        showLoadingIndicator = show
        if let message {
            loadingMessage = message
        }
    }

    @MainActor
    private func showDuplicateSheet(for importedTransaction: SwiftBeanCountModel.Transaction, possibleDuplicate: SwiftBeanCountModel.Transaction, importerName: String) {
        duplicateVM = DuplicateViewModel(importedTransaction: importedTransaction,
                                         possibleDuplicate: possibleDuplicate,
                                         importerName: importerName) { [weak self] in
            self?.importDuplicate()
        } onSkip: { [weak self] in
            self?.skipDuplicateImport()
        }
    }

    @MainActor
    private func presentInputRequest(importerName: String, inputName: String, inputType: ImporterInputRequestType) {
        inputRequestVM = InputRequestViewModel(importerName: importerName, inputName: inputName, inputType: inputType) { [weak self] result in
            self?.handleInputSubmit(result)
        } onCancel: { [weak self] in
            self?.cancelInput()
        }
    }

    @MainActor
    private func showDataEntryView(for transaction: ImportedTransaction) {
        dataEntryVM = DataEntryViewModel(importedTransaction: transaction) { [weak self] transaction in
            self?.importTransaction(transaction)
        } onSkip: { [weak self] in
            self?.skipTransaction()
        } onAbort: { [weak self] in
            self?.skipImporter()
        }
    }

    @concurrent
    private func nextImporter() async {
        importPhase = .importing
        currentImporter = importers.popLast()
        if var importer = currentImporter {
            await showLoadingIndicator(true, message: "Importing: \(importer.importName)")
            importer.delegate = self
            importer.load()
            await nextTransaction()
        } else {
            importPhase = .done
            await showLoadingIndicator(false)
        }
    }

    private func nextTransaction() async {
        guard let importer = currentImporter else {
            Logger.importer.error("No current importer found when trying to get next transaction")
            return
        }
        transaction = importer.nextTransaction()
        if let importedTransaction = transaction {
            if importedTransaction.shouldAllowUserToEdit {
                if let possibleDuplicate = importedTransaction.possibleDuplicate {
                    await showDuplicateSheet(for: importedTransaction.transaction, possibleDuplicate: possibleDuplicate, importerName: importer.importName)
                } else {
                    await showDataEntryView(for: importedTransaction)
                }
            } else {
                await importTransaction(importedTransaction.transaction)
            }
        } else {
            await finishImporter()
        }
    }

    @MainActor
    private func finishImporter() {
        guard let importer = currentImporter else {
            Logger.importer.error("No current importer found when trying to finish importer")
            return
        }
        for balance in importer.balancesToImport() {
            resultBatch.balances.append(balance)
        }
        for price in importer.pricesToImport() {
            resultBatch.add(price)
        }
        Task {
            await nextImporter()
        }
    }

}

extension ImportManager: ImporterDelegate {

#if canImport(AppKit)
    func view() -> NSView? {
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 700), styleMask: .utilityWindow, backing: .buffered, defer: false)
        window?.contentView = NSView()
        window?.makeKeyAndOrderFront(nil)
        window?.isReleasedWhenClosed = false // fixes random crash when closing window
        return window?.contentView
    }

    func removeView() {
        window?.close()
    }
#else
    func view() -> UIView? {
        nil // iOS import not yet supported
    }

    func removeView() {
        // iOS import not yet supported
    }
#endif

    func requestInput(name: String, type: ImporterInputRequestType, completion: @escaping (String) -> Bool) {
        inputRequestCompletion = completion
        guard let importer = currentImporter else {
            Logger.importer.error("No current importer found when trying to request input")
            return
        }
        Task { @MainActor in
            presentInputRequest(importerName: importer.importName, inputName: name, inputType: type)
        }
    }

    func saveCredential(_ value: String, for key: String) {
        // seems the keychain does not allow saving empty strings
        // it will not save but just keep the old value
        if value.isEmpty {
            do {
                try keychain.deleteItem(forKey: key)
            } catch {
                Logger.importer.error("Error deleting credential: \(error)")
            }
        } else {
            do {
                try keychain.set(value, forKey: key)
            } catch {
                Logger.importer.error("Error saving credential: \(error)")
            }
        }
    }

    func readCredential(_ key: String) -> String? {
        try? keychain.string(forKey: key)
    }

    func error(_ error: Error, completion: @escaping () -> Void) {
        let message = error.localizedDescription
        Task { @MainActor in
            errors.append(ImportFailure(message: message, completion: completion))
            showNextError()
        }
    }

}
