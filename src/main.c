// macOS host: loads the translated game and runs it on the main thread, as AppKit requires.
#include "w64.h"
#include <SDL3/SDL.h>
#include <errno.h>
#include <execinfo.h>
#include <limits.h>
#include <signal.h>
#include <mach-o/dyld.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef __arm64__
#error "The game host requires ARM64"
#endif

extern char w64_gamedir[1024], w64_userdir[1024];
extern int w64_trace;
void w64_backtrace(CPU *c);

// The iOS watchdog hooks. They run on every import, so they stay empty here.
void mew_set_thread_op(const char *op) { (void)op; }
void mew_boot_log(const char *fmt, ...) { (void)fmt; }

void w64_shutdown(int code) {
    w64_log("[mac] exit %d", code);
    fflush(NULL);
    // Guest threads are still running, so skip destructors.
    _exit(code);
}

static void crash(int sig, siginfo_t *info, void *context) {
    (void)context;
    signal(sig, SIG_DFL);
    alarm(5); // in case logging deadlocks
    w64_log("FATAL: %s at address %p", strsignal(sig), info->si_addr);
    w64_backtrace(w64_cpu());
    void *frames[48];
    backtrace_symbols_fd(frames, backtrace(frames, 48), STDERR_FILENO);
    _exit(128 + sig);
}

static void install_crash_handler(void) {
    static char stack[256 * 1024];
    sigaltstack(&(stack_t){.ss_sp = stack, .ss_size = sizeof stack}, NULL);
    struct sigaction action = {.sa_sigaction = crash, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    const int signals[] = {SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP};
    for (size_t i = 0; i < SDL_arraysize(signals); i++) sigaction(signals[i], &action, NULL);
}

static bool make_directories(const char *path) {
    char part[1024];
    snprintf(part, sizeof part, "%s", path);
    for (char *p = part + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        mkdir(part, 0755);
        *p = '/';
    }
    return mkdir(part, 0755) == 0 || errno == EEXIST;
}

static int env_int(const char *name) {
    const char *value = getenv(name);
    return value ? atoi(value) : 0;
}

static int fail(const char *message) {
    fprintf(stderr, "%s\n", message);
    SDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR, "Mewgenics", message, NULL);
    return 1;
}

// The game only runs at its own address. macOS picks random addresses for everything else and
// sometimes takes that one, so start over until it is free.
static void claim_game_address(char **argv) {
    void *const base = (void *)0x140000000;
    const size_t size = 0x2000000;
    void *got = mmap(base, size, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (got != MAP_FAILED) munmap(got, size);
    if (got == base) return;
    int attempt = env_int("MEW_ATTEMPT") + 1;
    char number[16], self[PATH_MAX];
    uint32_t length = sizeof self;
    if (attempt > 50 || _NSGetExecutablePath(self, &length)) return;
    snprintf(number, sizeof number, "%d", attempt);
    setenv("MEW_ATTEMPT", number, 1);
    execv(self, argv);
}

// An installed app carries the game files. A fresh build uses the ones in the repository.
static const char *default_game(void) {
    static char path[PATH_MAX], file[PATH_MAX + 32];
    snprintf(path, sizeof path, "%sgame", SDL_GetBasePath());
    snprintf(file, sizeof file, "%s/Mewgenics.exe", path);
    return access(file, R_OK) ? MEW_DEFAULT_GAME : path;
}

int main(int argc, char **argv) {
    claim_game_address(argv);
    const char *game = default_game(), *user = NULL;
    for (int i = 1; i < argc; i += 2) {
        if (i + 1 < argc && !strcmp(argv[i], "--game")) game = argv[i + 1];
        else if (i + 1 < argc && !strcmp(argv[i], "--user")) user = argv[i + 1];
        else {
            fprintf(stderr, "Usage: %s [--game DIR] [--user DIR]\n", argv[0]);
            return 2;
        }
    }

    char path[PATH_MAX], message[PATH_MAX + 128];
    if (!realpath(game, path) || strlen(path) > 900) {
        snprintf(message, sizeof message, "Can't open the game folder:\n%s", game);
        return fail(message);
    }
    snprintf(w64_gamedir, sizeof w64_gamedir, "%s", path);
    if (user) snprintf(path, sizeof path, "%s", user);
    else snprintf(path, sizeof path, "%s/Library/Application Support/Mewgenics Recomp", getenv("HOME"));
    if (strlen(path) > 900 || !make_directories(path) || !realpath(path, message)) {
        snprintf(message, sizeof message, "Can't create the save folder:\n%s", path);
        return fail(message);
    }
    snprintf(w64_userdir, sizeof w64_userdir, "%s", message);

    w64_trace = env_int("W64_TRACE");
    install_crash_handler();
    w64_log("[mac] game %s, user %s", w64_gamedir, w64_userdir);

    // Load before SDL so that nothing can take the image's fixed address.
    snprintf(path, sizeof path, "%s/Mewgenics.exe", w64_gamedir);
    if (chdir(w64_gamedir) || w64_load(path)) {
        snprintf(message, sizeof message, "Can't load the game:\n%s", path);
        return fail(message);
    }
    w64_shutdown(w64_run_entry());
}
