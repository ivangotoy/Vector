// Replaces the signatures in one dex of a module: bin/dex_obfuscate <signature> <replacement>...
// reads the dex from stdin to its end and writes the length of the result (8 bytes) and the result.
//
// The slicer trusts its input and a module's dex can hold anything. So it runs here and not in the
// daemon: without rights, and with nothing left to call but memory and the two pipes.

#include <fcntl.h>
#include <grp.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>

#include <vector>

#include "obfuscation.h"

#if defined(__aarch64__)
#define PROGRAM_ARCH AUDIT_ARCH_AARCH64
#elif defined(__arm__)
#define PROGRAM_ARCH AUDIT_ARCH_ARM
#elif defined(__x86_64__)
#define PROGRAM_ARCH AUDIT_ARCH_X86_64
#elif defined(__i386__)
#define PROGRAM_ARCH AUDIT_ARCH_I386
#endif

// 32-bit bionic maps with mmap2. The old mmap of x86 takes a pointer to its arguments, which a
// filter cannot follow, so it stays refused.
#ifdef __NR_mmap2
#define PROGRAM_MMAP __NR_mmap2
#else
#define PROGRAM_MMAP __NR_mmap
#endif

#define LOAD(field) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(seccomp_data, field))
#define ALLOW BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
#define DENY BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM)
#define ALLOW_CALL(nr) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr, 0, 1), ALLOW

namespace {

class ImageAllocator : public dex::Writer::Allocator {
public:
    void *Allocate(size_t size) override { return malloc(size); }
    void Free(void *ptr) override { free(ptr); }
};

// Gives up everything the daemon's child starts with. False if any of it could not be given up.
bool confine() {
    // The linker's handlers would try to have a crash reported.
    for (int sig : {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP}) {
        if (signal(sig, SIG_DFL) == SIG_ERR) return false;
    }

    // If memory runs out, this process goes first. Not having it is no reason to stop.
    if (int fd = open("/proc/self/oom_score_adj", O_WRONLY | O_CLOEXEC); fd >= 0) {
        (void)!write(fd, "1000", 4);
        close(fd);
    }

    // At the hard limit for CPU time the kernel kills, so nobody has to watch this process.
    const rlimit data{1u << 30, 1u << 30};
    const rlimit cpu{20, 20};
    if (setrlimit(RLIMIT_DATA, &data) || setrlimit(RLIMIT_CPU, &cpu)) return false;

    // An id of the isolated processes: they may not register a service. The groups need root.
    const uid_t id = 99999;
    if (setgroups(0, nullptr) || setresgid(id, id, id) || setresuid(id, id, id)) return false;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1L, 0L, 0L, 0L)) return false;

    sock_filter filter[] = {
        LOAD(arch),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, PROGRAM_ARCH, 1, 0),
        DENY,
        LOAD(nr),
        ALLOW_CALL(__NR_read),
        ALLOW_CALL(__NR_write),
        ALLOW_CALL(__NR_munmap),
        ALLOW_CALL(__NR_mremap),
        ALLOW_CALL(__NR_mprotect),
        ALLOW_CALL(__NR_madvise),
        ALLOW_CALL(__NR_brk),
        ALLOW_CALL(__NR_exit),
        ALLOW_CALL(__NR_exit_group),
        ALLOW_CALL(__NR_rt_sigreturn),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, PROGRAM_MMAP, 0, 3),
        LOAD(args[3]),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, MAP_SHARED, 1, 0),
        ALLOW,
        DENY,
    };
    const sock_fprog program{sizeof(filter) / sizeof(filter[0]), filter};
    return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program) == 0;
}

bool writeAll(const void *data, size_t size) {
    for (auto *p = static_cast<const char *>(data); size > 0;) {
        ssize_t n = write(STDOUT_FILENO, p, size);
        if (n <= 0) return false;
        p += n;
        size -= n;
    }
    return true;
}

}  // namespace

int main(int argc, char **argv) {
    // In a debug build the slicer prints the checks that fail; stdout is for the answer.
    stdout = stderr;

    // Before the filter also because malloc makes calls of its own when it is first used.
    std::map<std::string, std::string> signatures;
    for (int i = 1; i + 1 < argc; i += 2) signatures[argv[i]] = argv[i + 1];

    if (!confine()) return 1;

    std::vector<char> dex(1 << 20);
    size_t size = 0;
    while (ssize_t n = read(STDIN_FILENO, dex.data() + size, dex.size() - size)) {
        if (n < 0) return 1;
        size += n;
        if (size == dex.size()) dex.resize(size * 2);
    }

    const void *result = dex.data();
    size_t result_size = size;
    ImageAllocator allocator;
    for (const auto &signature : signatures) {
        if (memmem(dex.data(), size, signature.first.data(), signature.first.size())) {
            result = obfuscateDexBuffer(dex.data(), size, signatures, &allocator, &result_size);
            break;
        }
    }

    const int64_t length = result_size;
    return writeAll(&length, sizeof(length)) && writeAll(result, result_size) ? 0 : 1;
}
