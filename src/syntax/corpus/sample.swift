// A small bookshop inventory, written for the syntax corpus.
import Foundation

/// The kind of shelf a book belongs to.
enum Category: String, CaseIterable {
    case fiction = "fiction"
    case history
    case science

    var label: String {
        switch self {
        case .fiction: return "Fiction"
        case .history: return "History"
        case .science: return "Science"
        }
    }
}

struct Book: Equatable {
    let title: String
    let author: String
    let pages: Int
    var price: Double

    var isLong: Bool { pages > 400 }

    func discounted(by percent: Double) -> Book {
        var copy = self
        copy.price = price * (1.0 - percent / 100.0)
        return copy
    }
}

protocol Catalog {
    var books: [Book] { get }
    func search(_ query: String) -> [Book]
}

final class Library: Catalog {
    private(set) var books: [Book] = []
    let name: String

    init(name: String) {
        self.name = name
    }

    func add(_ book: Book) {
        books.append(book)
    }

    func search(_ query: String) -> [Book] {
        let needle = query.lowercased()
        return books.filter { book in
            book.title.lowercased().contains(needle)
        }
    }

    func report(limit: Int = 10) -> String {
        var lines: [String] = []
        for (index, book) in books.prefix(limit).enumerated() {
            lines.append("\(index + 1). \(book.title) by \(book.author)")
        }
        return lines.joined(separator: "\n")
    }
}

extension Book: CustomStringConvertible {
    var description: String {
        "\(title) (\(pages) pages, $\(price))"
    }
}

let hex = 0xFF
let binary = 0b1010_0101
let octal = 0o755
let million = 1_000_000
let ratio = 3.14159
let tiny = 1.5e-3
let greeting = "tab:\t quote:\" slash:\\"

func total(_ items: [Book]) -> Double {
    items.reduce(0.0) { $0 + $1.price }
}

do {
    let library = Library(name: "Corner")
    library.add(Book(title: "Dune", author: "Herbert", pages: 617, price: 12.5))
    library.add(Book(title: "Emma", author: "Austen", pages: 474, price: 9.0))

    if let first = library.books.first, first.isLong {
        print("Long: " + first.description)
    } else {
        print("Short shelf")
    }

    let titles = library.search("e").map { $0.title }
    print(titles.joined(separator: ", "))

    for book in library.books where book.price > 10.0 {
        print(book.discounted(by: 10))
    }

    guard !titles.isEmpty else {
        throw NSError(domain: "catalog", code: 1)
    }

    let summary = total(library.books)
    print(String(format: "Total %.2f", summary))
} catch {
    print("failed: \(error)")
}

let missing: Int? = nil
let fallback = missing ?? 42
let mode = fallback > 10 ? "many" : "few"
print(mode, hex, binary, octal, million, ratio, tiny, greeting)
