// A small ring buffer and a task list: ordinary C++17, written for the syntax corpus.
#include <algorithm>
#include <cstdint>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#define SQUARE(x) ((x) * (x))
#define VERSION "3.4.1"

namespace corpus {

/* A block comment: the sample uses both comment styles. */

constexpr std::size_t kSlots = 16;
constexpr double kPi = 3.141592653589793;
constexpr unsigned long kMask = 0xdeadbeefUL;
constexpr int kBits = 0b1010;
constexpr int kOctal = 0755;
constexpr char kQuote = '\'';

enum class Level : std::uint8_t {
    Low = 0,
    Normal = 1,
    High = 2,
    Max = 0x7f,
};

struct Item {
    std::uint64_t id;
    std::string name;
    Level level = Level::Normal;
    double weight = 1.0;
    std::shared_ptr<Item> next;

    bool is_open() const { return level != Level::Max; }
};

template <typename T>
class Ring {
public:
    explicit Ring(std::size_t capacity = kSlots) : slots_(capacity) {}

    void push(const T& value) {
        if (count_ == slots_.size()) {
            throw std::out_of_range("ring is full");
        }
        slots_[tail_] = value;
        tail_ = (tail_ + 1) % slots_.size();
        ++count_;
    }

    T pop() {
        if (count_ == 0) {
            throw std::out_of_range("ring is empty");
        }
        T value = slots_[head_];
        head_ = (head_ + 1) % slots_.size();
        --count_;
        return value;
    }

    std::size_t size() const { return count_; }

private:
    std::vector<T> slots_;
    std::size_t head_ = 0;
    std::size_t tail_ = 0;
    std::size_t count_ = 0;
};

class Board {
public:
    virtual ~Board() = default;
    virtual void add(const Item& item) = 0;
    virtual std::size_t open() const = 0;
};

class MemoryBoard final : public Board {
public:
    void add(const Item& item) override {
        items_.push_back(item);
        if (items_.size() > kSlots) {
            items_.erase(items_.begin());
        }
    }

    std::size_t open() const override {
        return static_cast<std::size_t>(
            std::count_if(items_.begin(), items_.end(), [](const Item& it) { return it.is_open(); }));
    }

private:
    std::vector<Item> items_;
};

}  // namespace corpus

int main() {
    using corpus::Board;
    using corpus::Item;
    using corpus::Level;
    using corpus::MemoryBoard;
    using corpus::Ring;

    std::unique_ptr<Board> board = std::make_unique<MemoryBoard>();
    Ring<Item> ring{4};

    const char* raw = R"(a "raw" \ string)";
    std::string label = "ready\twith \"quotes\"\n";

    for (int i = 0; i < 6; ++i) {
        Item item{static_cast<std::uint64_t>(i), "task " + std::to_string(i), Level::High, 1.5 * i};
        ring.push(item);
        board->add(item);
    }

    try {
        std::size_t total = 0;
        while (ring.size() > 0) {
            Item item = ring.pop();
            total += item.id + SQUARE(2);
            std::cout << item.name << ' ' << label << '\n';
        }
        std::cout << "total " << total << " mask " << kMask << " bits " << kBits << " oct " << kOctal << '\n';
    } catch (const std::out_of_range& err) {
        std::cerr << "ring error: " << err.what() << '\n';
    }

    std::cout << "open " << board->open() << " pi " << corpus::kPi << " quote " << corpus::kQuote << '\n';
    std::cout << raw << ' ' << VERSION << '\n';
    return 0;
}
