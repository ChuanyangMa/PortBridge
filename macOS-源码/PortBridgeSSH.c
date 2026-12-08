// stdin is a lifetime pipe whose only writer is the GUI. The SSH process
// gets /dev/null instead, so even a killed GUI releases its forward.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <uuid/uuid.h>

extern char **environ;

static int spawn_ssh(char **args, pid_t *pid) {
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_t actions;
    int error = posix_spawnattr_init(&attributes);
    if (error) return error;
    error = posix_spawn_file_actions_init(&actions);
    if (!error) {
        error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
        if (!error) error = posix_spawnattr_setpgroup(&attributes, 0);
        if (!error) error = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        if (!error) error = posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO);
        if (!error) error = posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO);
        if (!error) error = posix_spawn(pid, "/usr/bin/ssh", &actions, &attributes, args, environ);
        posix_spawn_file_actions_destroy(&actions);
    }
    posix_spawnattr_destroy(&attributes);
    return error;
}

static int supervise(int queue, pid_t child) {
    for (;;) {
        struct kevent event;
        int result = kevent(queue, NULL, 0, &event, 1, NULL);
        if (result < 0 && errno == EINTR) continue;
        if (result < 0 || event.filter == EVFILT_READ) {
            kill(-child, SIGTERM);
            // Give OpenSSH a chance to close its control socket gracefully.
            struct timespec grace = { .tv_nsec = 150000000 };
            while (nanosleep(&grace, &grace) < 0 && errno == EINTR) {}
            break;
        }
        siginfo_t info = {0};
        int observed;
        do { observed = waitid(P_PID, (id_t)child, &info, WEXITED | WNOHANG | WNOWAIT); }
        while (observed < 0 && errno == EINTR);
        if (observed < 0 || info.si_pid == child) break;
    }
    // The group leader is our own unreaped child, so this group ID cannot
    // have been recycled. Include any ProxyCommand processes SSH spawned.
    kill(-child, SIGKILL);
    int status = 0;
    pid_t reaped;
    do { reaped = waitpid(child, &status, 0); } while (reaped < 0 && errno == EINTR);
    if (reaped < 0) return 1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static void remove_control_directory(DIR *directory, const char *path) {
    // OpenSSH can leave a randomly suffixed socket during mux startup.
    int fd = dirfd(directory);
    struct dirent *entry;
    while ((entry = readdir(directory))) {
        const char *name = entry->d_name;
        if (strcmp(name, "ctl") && strncmp(name, "ctl.", 4)) continue;
        struct stat file;
        if (fstatat(fd, name, &file, AT_SYMLINK_NOFOLLOW) == 0 && S_ISSOCK(file.st_mode)) {
            unlinkat(fd, name, 0);
        }
    }
    struct stat held, named;
    if (fstat(fd, &held) == 0 && lstat(path, &named) == 0 &&
        held.st_dev == named.st_dev && held.st_ino == named.st_ino) rmdir(path);
    closedir(directory);
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    bool master = !strcmp(argv[1], "master");
    char directory[64];
    if (master) {
        uuid_t uuid;
        if (argc < 4 || uuid_parse(argv[2], uuid) != 0) return 2;
        snprintf(directory, sizeof(directory), "/tmp/PortBridge-%s", argv[2]);
    } else if (strcmp(argv[1], "client")) {
        return 2;
    }

    // Arm both notifications before spawning so early exit on either side
    // is observed, including an owner that died before this helper started.
    signal(SIGCHLD, SIG_DFL);
    int queue = kqueue();
    struct kevent filters[2];
    EV_SET(&filters[0], STDIN_FILENO, EVFILT_READ, EV_ADD, 0, 0, NULL);
    EV_SET(&filters[1], SIGCHLD, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    struct timespec immediately = {0};
    struct kevent pending;
    int ready = queue < 0 ? -1 : kevent(queue, filters, 2, &pending, 1, &immediately);
    if (ready < 0) {
        perror("PortBridge: cannot monitor SSH");
        return 1;
    }
    if (ready && pending.filter == EVFILT_READ) return 1;
    DIR *owned_directory = NULL;
    if (master) {
        if (mkdir(directory, 0700) < 0) {
            perror("PortBridge: cannot create SSH control directory");
            return 1;
        }
        int fd = open(directory, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY);
        if (fd < 0 || !(owned_directory = fdopendir(fd))) {
            perror("PortBridge: cannot open SSH control directory");
            if (fd >= 0) close(fd);
            rmdir(directory);
            return 1;
        }
    }
    char **args = &argv[master ? 2 : 1];
    args[0] = "/usr/bin/ssh";
    pid_t child;
    int error = spawn_ssh(args, &child);
    int code = 1;
    if (error) fprintf(stderr, "PortBridge: cannot launch SSH: %s\n", strerror(error));
    else code = supervise(queue, child);
    if (owned_directory) remove_control_directory(owned_directory, directory);
    return code;
}
