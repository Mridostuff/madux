/*
 * Wine compatibility fix for the recent Roblox "hyperion_emulator" loader.
 *
 * RobloxPlayerBeta.dll calls NtQueryInformationProcess(GetCurrentProcess(),
 * ProcessMitigationPolicy (information class 52), ...). Wine does not
 * implement information class 52 and returns STATUS_INVALID_INFO_CLASS, so
 * the loader exits with code 90 before starting Roblox. This LD_PRELOAD
 * helper patches Wine's Unix ntdll.so in memory and answers that one query
 * with success and a zeroed policy buffer, which is what the loader expects.
 *
 * Loaded into wine processes only (the madux launcher sets LD_PRELOAD right
 * before exec'ing wine); no Windows files or the Wine prefix are modified.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <link.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <pthread.h>

typedef int32_t NTSTATUS;
typedef NTSTATUS (*NtQueryInformationProcessFn)(void *, uint32_t, void *, uint32_t, uint32_t *);

static NtQueryInformationProcessFn real_nt_query_information_process;
static volatile int patched;

static int debug_enabled(void)
{
    static int enabled = -1;
    if (enabled < 0) {
        const char *v = getenv("MADUX_WINE_FIX_DEBUG");
        enabled = v && *v && strcmp(v, "0") != 0;
    }
    return enabled;
}

static void debug_log(const char *msg, void *a, void *b)
{
    if (!debug_enabled())
        return;
    dprintf(2, "[madux wine fix pid=%d] %s %p %p\n", (int)getpid(), msg, a, b);
}

static NTSTATUS hooked_query(void *process, uint32_t info_class, void *info,
                             uint32_t info_len, uint32_t *ret_len)
{
    if (info_class == 52) {
        if (debug_enabled())
            dprintf(2, "[madux wine fix pid=%d] answered class 52 len=%u\n",
                    (int)getpid(), info_len);
        if (info && info_len)
            memset(info, 0, info_len);
        if (ret_len)
            *ret_len = info_len;
        return 0;
    }
    if (!real_nt_query_information_process)
        return (NTSTATUS)0xC0000003; /* STATUS_INVALID_INFO_CLASS */
    return real_nt_query_information_process(process, info_class, info, info_len, ret_len);
}

static int find_ntdll(struct dl_phdr_info *info, size_t size, void *data)
{
    (void)size;
    (void)data;
    if (info->dlpi_name && strstr(info->dlpi_name, "x86_64-unix/ntdll.so")) {
        char *out = (char *)data;
        strncpy(out, info->dlpi_name, 1023);
        out[1023] = '\0';
        return 1;
    }
    return 0;
}

static int try_patch(void)
{
    char path[1024] = {0};
    dl_iterate_phdr(find_ntdll, path);
    if (!path[0])
        return 0;

    void *handle = dlopen(path, RTLD_NOLOAD | RTLD_LAZY);
    if (!handle)
        return 0;
    void *target = dlsym(handle, "NtQueryInformationProcess");
    if (!target) {
        dlclose(handle);
        return 0;
    }

    unsigned char *fn = (unsigned char *)target;
    unsigned char *trampoline = mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC,
                                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (trampoline == MAP_FAILED) {
        dlclose(handle);
        return 0;
    }

    /* Copy the first 14 bytes of the function into a trampoline and append an
     * absolute jump back to the untouched remainder. */
    memcpy(trampoline, fn, 14);
    trampoline[14] = 0xFF;
    trampoline[15] = 0x25;
    trampoline[16] = trampoline[17] = trampoline[18] = trampoline[19] = 0;
    *(uint64_t *)(trampoline + 20) = (uint64_t)(fn + 14);
    real_nt_query_information_process = (NtQueryInformationProcessFn)trampoline;

    long page_size = sysconf(_SC_PAGESIZE);
    if (page_size <= 0)
        page_size = 4096;
    uintptr_t page = (uintptr_t)fn & ~((uintptr_t)page_size - 1);
    if (mprotect((void *)page, (size_t)page_size * 2,
                 PROT_READ | PROT_WRITE | PROT_EXEC) != 0) {
        dlclose(handle);
        return 0;
    }

    unsigned char patch[14] = {0xFF, 0x25, 0, 0, 0, 0};
    *(uint64_t *)(patch + 6) = (uint64_t)&hooked_query;
    memcpy(fn, patch, sizeof(patch));
    __builtin___clear_cache((char *)fn, (char *)fn + sizeof(patch));
    patched = 1;
    debug_log("patched NtQueryInformationProcess at", target, (void *)&hooked_query);
    return 1;
}

static void *patch_thread(void *unused)
{
    (void)unused;
    /* ntdll.so is loaded shortly after the wine process starts. Poll briefly
     * because LD_PRELOAD constructors run before that dlopen happens. */
    for (int i = 0; i < 10000 && !patched; i++) {
        if (try_patch())
            break;
        usleep(2000);
    }
    return NULL;
}

__attribute__((constructor)) static void init_fix(void)
{
    pthread_t thread;
    if (pthread_create(&thread, NULL, patch_thread, NULL) == 0)
        pthread_detach(thread);
}
