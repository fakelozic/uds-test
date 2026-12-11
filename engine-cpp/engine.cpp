// C++ engine: blocking POSIX sockets and one std::thread per connection (the
// same model as the Zig, Rust std and C engines). C++23.
//
// Each message is a 4-byte little-endian length followed by that many bytes.
// The reply is framed the same way and holds "PROCESSED: [<UPPERCASED>]".

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <print>
#include <span>
#include <string_view>
#include <thread>
#include <utility>

namespace {

constexpr std::string_view default_socket_path = "/tmp/cpp_engine.sock";
// Largest request the engine accepts. Bigger frames close the connection.
constexpr std::size_t max_payload = 64 * 1024;
constexpr std::string_view reply_prefix = "PROCESSED: [";

// Owns a file descriptor and closes it once.
class Fd {
public:
    explicit Fd(int fd) noexcept : fd_(fd) {}
    Fd(Fd&& other) noexcept : fd_(std::exchange(other.fd_, -1)) {}
    Fd(const Fd&) = delete;
    Fd& operator=(const Fd&) = delete;
    Fd& operator=(Fd&&) = delete;
    ~Fd() {
        if (fd_ >= 0) ::close(fd_);
    }
    [[nodiscard]] int get() const noexcept { return fd_; }

private:
    int fd_;
};

std::uint32_t load_le32(const unsigned char* p) {
    return std::uint32_t{p[0]} | std::uint32_t{p[1]} << 8 | std::uint32_t{p[2]} << 16 |
           std::uint32_t{p[3]} << 24;
}

void store_le32(unsigned char* p, std::uint32_t v) {
    p[0] = static_cast<unsigned char>(v);
    p[1] = static_cast<unsigned char>(v >> 8);
    p[2] = static_cast<unsigned char>(v >> 16);
    p[3] = static_cast<unsigned char>(v >> 24);
}

class Connection {
public:
    explicit Connection(Fd fd) : fd_(std::move(fd)) {}

    void serve() {
        for (;;) {
            auto r = fill(4);
            if (r == Fill::eof && end_ == start_) return;  // hung up between messages: normal end
            if (r != Fill::ok) return report(r);

            const std::uint32_t len = load_le32(in_.data() + start_);
            if (len > max_payload) {
                std::println(stderr, "connection closed: payload of {} bytes is over the {}-byte limit",
                             len, max_payload);
                return;
            }
            if ((r = fill(4 + std::size_t{len})) != Fill::ok) return report(r);

            const std::span payload{in_.data() + start_ + 4, len};
            const std::size_t reply_len = reply_prefix.size() + len + 1;
            store_le32(out_.data(), static_cast<std::uint32_t>(reply_len));
            auto* dst = std::ranges::copy(reply_prefix, out_.data() + 4).out;
            dst = std::ranges::transform(payload, dst, [](unsigned char ch) {
                      return (ch >= 'a' && ch <= 'z') ? static_cast<unsigned char>(ch - 32) : ch;
                  }).out;
            *dst = ']';
            start_ += 4 + std::size_t{len};

            if (!send_all({out_.data(), 4 + reply_len})) {
                std::println(stderr, "connection closed: {}", std::strerror(errno));
                return;
            }
        }
    }

private:
    enum class Fill { ok, eof, error };

    // Makes sure at least n unread bytes are buffered, reading from the socket as needed.
    Fill fill(std::size_t n) {
        while (end_ - start_ < n) {
            if (start_ + n > in_.size()) {  // not enough room left: move the rest to the front
                std::memmove(in_.data(), in_.data() + start_, end_ - start_);
                end_ -= start_;
                start_ = 0;
            }
            const ssize_t r = ::read(fd_.get(), in_.data() + end_, in_.size() - end_);
            if (r > 0) {
                end_ += static_cast<std::size_t>(r);
            } else if (r == 0) {
                return Fill::eof;
            } else if (errno != EINTR) {
                return Fill::error;
            }
        }
        return Fill::ok;
    }

    bool send_all(std::span<const unsigned char> bytes) const {
        while (!bytes.empty()) {
            const ssize_t w = ::send(fd_.get(), bytes.data(), bytes.size(), MSG_NOSIGNAL);
            if (w < 0) {
                if (errno == EINTR) continue;
                return false;
            }
            bytes = bytes.subspan(static_cast<std::size_t>(w));
        }
        return true;
    }

    static void report(Fill r) {
        std::println(stderr, "connection closed: {}", r == Fill::eof ? "unexpected EOF" : std::strerror(errno));
    }

    Fd fd_;
    std::size_t start_ = 0, end_ = 0;  // unread bytes are in_[start_..end_)
    std::array<unsigned char, 4 + max_payload> in_{};
    std::array<unsigned char, 4 + reply_prefix.size() + max_payload + 1> out_{};
};

}  // namespace

int main(int argc, char** argv) {
    const std::string_view path = argc > 1 ? std::string_view{argv[1]} : default_socket_path;

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (path.size() >= sizeof addr.sun_path) {
        std::println(stderr, "socket path is too long: {}", path);
        return 1;
    }
    std::ranges::copy(path, addr.sun_path);

    // Remove a socket file left over from an earlier run.
    if (::unlink(addr.sun_path) < 0 && errno != ENOENT) {
        std::println(stderr, "unlink: {}", std::strerror(errno));
        return 1;
    }

    const Fd listener{::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)};
    if (listener.get() < 0 || ::bind(listener.get(), reinterpret_cast<sockaddr*>(&addr), sizeof addr) < 0 ||
        ::listen(listener.get(), SOMAXCONN) < 0) {
        std::println(stderr, "listen: {}", std::strerror(errno));
        return 1;
    }
    std::println("C++ engine listening on UDS: {}", path);
    std::fflush(stdout);

    for (;;) {
        Fd client{::accept4(listener.get(), nullptr, nullptr, SOCK_CLOEXEC)};
        if (client.get() < 0) {
            if (errno != EINTR) std::println(stderr, "accept: {}", std::strerror(errno));
            continue;
        }
        try {
            // The buffers are 128 KiB, so the connection lives on the heap, not the thread's stack.
            std::thread([conn = std::make_unique<Connection>(std::move(client))] { conn->serve(); }).detach();
        } catch (const std::exception& e) {
            std::println(stderr, "spawn failed: {}", e.what());
        }
    }
}
