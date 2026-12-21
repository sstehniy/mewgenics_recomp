// The PC build has two TLS callbacks. Exercise the same loader path without
// a Windows SDK or CRT. Both callbacks must run in order before entry().
static volatile int value;

static void first(void *image, unsigned reason, void *reserved) {
    if (reason == 1) value = 2;  // DLL_PROCESS_ATTACH
}

static void second(void *image, unsigned reason, void *reserved) {
    if (reason == 1) value *= 3;
}

typedef void (*Callback)(void *, unsigned, void *);
static Callback const callbacks[] = {first, second, 0};
static unsigned tls_index;
static char tls_data[8];

// IMAGE_TLS_DIRECTORY64. The PE linker recognizes the _tls_used symbol.
#pragma comment(linker, "/include:_tls_used")
const struct {
    char *start, *end;
    unsigned *index;
    Callback const *callbacks;
    unsigned zero_fill, flags;
} _tls_used = {tls_data, tls_data + sizeof tls_data, &tls_index, callbacks, 0, 0};

__declspec(noinline) int scale(int x) { return x * 7; }

int entry(void) { return scale(value); }
