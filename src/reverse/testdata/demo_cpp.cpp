#include <string>
#include <vector>

volatile long cpp_sink;

namespace wire {

class Parser {
public:
    virtual ~Parser() = default;
    virtual int parse(const std::string &text) const = 0;
};

class BinaryParser final : public Parser {
public:
    __attribute__((noinline)) int parse(const std::string &text) const override {
        int total = 0;
        for (unsigned char ch : text) total = total * 131 + ch;
        return total;
    }
};

template <typename T>
__attribute__((noinline, used)) T clamp_add(T a, T b) {
    T value = a + b;
    if (value < a) value = a;
    return value;
}

__attribute__((noinline)) int overloaded(int value) { return value * 7; }
__attribute__((noinline)) int overloaded(double value) { return (int)(value * 11.0); }

__attribute__((noinline, used)) int sum_vector(const std::vector<int> &values) {
    int total = 0;
    for (int value : values) total += value;
    return total;
}

} // namespace wire

extern "C" __attribute__((noinline, used)) int cpp_entry(int seed) {
    wire::BinaryParser parser;
    const wire::Parser *base = &parser;
    std::vector<int> values = { seed, seed + 1, seed + 2 };
    int parsed = base->parse(std::to_string(seed));
    int sum = wire::sum_vector(values);
    int templated = wire::clamp_add<int>(parsed, sum);
    return templated + wire::overloaded(seed) + wire::overloaded(static_cast<double>(seed));
}

int main(int argc, char **argv) {
    int seed = argc + (argv[0] != nullptr ? 1 : 0);
    cpp_sink += cpp_entry(seed);
    return cpp_sink == 0x7FFF ? 1 : 0;
}
