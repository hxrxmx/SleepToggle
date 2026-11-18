#include <sys/event.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* The helper accepts only two power operations, never a command from IPC.
 * --test-session uses an inert file backend and is forbidden as root. */
static volatile sig_atomic_t stopping;
static int directory_fd = -1;
static uid_t owner_uid;
static bool testing;

static void stop_handler(int signal_number) { (void)signal_number; stopping = 1; }

static int owned_file(const char *name, int flags) {
    int fd = openat(directory_fd, name, flags | O_NOFOLLOW | O_NONBLOCK, 0600);
    if (fd < 0) return -1;
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_uid != owner_uid ||
        info.st_nlink != 1 || (info.st_mode & 0077)) {
        close(fd); errno = EPERM; return -1;
    }
    return fd;
}

static int write_owned(const char *name, const char *text) {
    int fd = openat(directory_fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd >= 0) {
        if (geteuid() == 0 && fchown(fd, owner_uid, (gid_t)-1)) { close(fd); return -1; }
    } else if (errno == EEXIST) {
        fd = owned_file(name, O_WRONLY);
    }
    if (fd < 0) return -1;
    if (ftruncate(fd, 0)) { close(fd); return -1; }
    size_t length = strlen(text);
    ssize_t count = write(fd, text, length);
    close(fd);
    return count == (ssize_t)length ? 0 : -1;
}

static int pmset_command(const char *setting, bool capture, char *output, size_t capacity) {
    int pipes[2] = {-1, -1};
    if (capture && pipe(pipes)) return 90;
    pid_t child = fork();
    if (child == 0) {
        if (capture) {
            close(pipes[0]); dup2(pipes[1], STDOUT_FILENO); close(pipes[1]);
        } else {
            int null_fd = open("/dev/null", O_WRONLY);
            if (null_fd >= 0) { dup2(null_fd, STDOUT_FILENO); dup2(null_fd, STDERR_FILENO); }
        }
        if (capture) execl("/usr/bin/pmset", "pmset", "-g", (char *)NULL);
        else execl("/usr/bin/pmset", "pmset", "-a", "disablesleep", setting, (char *)NULL);
        _exit(127);
    }
    if (child < 0) {
        if (capture) { close(pipes[0]); close(pipes[1]); }
        return 91;
    }
    if (capture) {
        close(pipes[1]);
        size_t used = 0;
        while (used + 1 < capacity) {
            ssize_t n = read(pipes[0], output + used, capacity - used - 1);
            if (n > 0) used += (size_t)n;
            else if (n < 0 && errno == EINTR) continue;
            else break;
        }
        output[used] = '\0'; close(pipes[0]);
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 92;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 93;
}

static int read_power(void) {
    char output[8192] = {0};
    if (testing) {
        int fd = owned_file("test-power", O_RDONLY);
        if (fd < 0) return 0;
        ssize_t n = read(fd, output, sizeof(output) - 1); close(fd);
        return n > 0 && output[0] == '1';
    }
    if (pmset_command(NULL, true, output, sizeof(output))) return -1;
    char *entry = strstr(output, "SleepDisabled");
    if (!entry) return 0;
    int value = -1;
    return sscanf(entry, "SleepDisabled %d", &value) == 1 && (value == 0 || value == 1) ? value : -1;
}

static int set_power(int enabled) {
    if (testing) return write_owned("test-power", enabled ? "1\n" : "0\n");
    return pmset_command(enabled ? "1" : "0", false, NULL, 0);
}

static int publish(unsigned long long sequence, int state, int result) {
    char message[128];
    snprintf(message, sizeof(message), "%llu %d %d\n", sequence, state, result);
    return write_owned("status", message);
}

static bool request(unsigned long long *sequence, int *enabled) {
    int fd = owned_file("request", O_RDONLY);
    if (fd < 0) return false;
    char buffer[96] = {0};
    ssize_t n = read(fd, buffer, sizeof(buffer) - 1); close(fd);
    if (n < 1 || n >= (ssize_t)sizeof(buffer) - 1) return false;
    unsigned long long seq; int state; char extra;
    if (sscanf(buffer, "%llu %d %c", &seq, &state, &extra) != 2 || (state != 0 && state != 1)) return false;
    *sequence = seq; *enabled = state; return true;
}

int main(int argc, char **argv) {
    if (argc != 5) return 64;
    testing = strcmp(argv[1], "--test-session") == 0;
    if ((!testing && strcmp(argv[1], "--session")) || (testing ? geteuid() == 0 : geteuid() != 0)) return 77;
    char *end = NULL;
    long parent_number = strtol(argv[2], &end, 10);
    if (!end || *end || parent_number <= 1 || parent_number > INT32_MAX) return 64;
    pid_t parent = (pid_t)parent_number;
    unsigned long uid_number = strtoul(argv[3], &end, 10);
    if (!end || *end || uid_number == 0 || uid_number > UINT32_MAX) return 64;
    owner_uid = (uid_t)uid_number;
    if (testing && owner_uid != getuid()) return 77;
    directory_fd = open(argv[4], O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    struct stat directory_info;
    if (directory_fd < 0 || fstat(directory_fd, &directory_info) ||
        directory_info.st_uid != owner_uid || (directory_info.st_mode & 0077)) return 77;

    /* Watch the original process object, not a periodically reused PID. */
    int queue = kqueue();
    if (queue < 0) return 70;
    struct kevent change;
    EV_SET(&change, (uintptr_t)parent, EVFILT_PROC, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(queue, &change, 1, NULL, 0, NULL)) return 70;
    struct sigaction action = {0}; action.sa_handler = stop_handler;
    sigemptyset(&action.sa_mask);
    sigaction(SIGTERM, &action, NULL); sigaction(SIGINT, &action, NULL); sigaction(SIGHUP, &action, NULL);

    unsigned long long last_sequence = 0;
    int result = set_power(0);
    int current = read_power();
    if (result || current != 0 || publish(0, current, result)) {
        set_power(0); close(queue); close(directory_fd); return 74;
    }
    while (!stopping) {
        struct kevent event;
        struct timespec timeout = {.tv_sec = 0, .tv_nsec = 200000000};
        int events = kevent(queue, NULL, 0, &event, 1, &timeout);
        if (events > 0 || (events < 0 && errno != EINTR)) break;
        unsigned long long sequence; int enabled;
        if (request(&sequence, &enabled) && sequence > last_sequence) {
            result = set_power(enabled);
            current = read_power();
            if (!result && current != enabled) result = 94;
            last_sequence = sequence;
            if (publish(sequence, current, result)) break;
        }
    }
    /* GUI exit, crash, SIGKILL, logout, or a failed status channel: restore sleep. */
    result = set_power(0);
    publish(last_sequence, read_power(), result);
    close(queue);
    if (!testing) { unlinkat(directory_fd, "request", 0); unlinkat(directory_fd, "status", 0); }
    close(directory_fd);
    if (!testing) rmdir(argv[4]);
    return result ? 74 : 0;
}
