#include "../CAudioRing/include/deskfuse_audio_broker_protocol.h"
#include "../CAudioRing/deskfuse_audio_ring_internal.h"
#include "../AudioDriver/DFVirtualMicrophoneConstants.h"

#include <SystemConfiguration/SystemConfiguration.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <os/log.h>
#include <pwd.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xpc/xpc.h>

#define DFAB_RUN_DIR "/var/run/deskfuse-v2-audio"
#define DFAB_MAX_LOCK_PATH 128u

#ifndef DFAB_APP_PEER_REQUIREMENT
/*
 * Deliberately empty: a production build must pass an explicit requirement
 * that pins both the signing team and the app identifier. An Apple-anchor-only
 * requirement would let any Developer ID team sign a binary with the same
 * identifier. The broker refuses to serve when this string is empty.
 */
#define DFAB_APP_PEER_REQUIREMENT ""
#endif

#ifndef DFAB_CORE_PEER_REQUIREMENT
#define DFAB_CORE_PEER_REQUIREMENT \
    "anchor apple and (identifier \"com.apple.audio.coreaudiod\" or " \
    "identifier \"com.apple.audio.Core-Audio-Driver-Service\" or " \
    "identifier \"com.apple.audio.Core-Audio-Driver-Service.helper\")"
#endif

typedef enum dfab_role {
    DFAB_ROLE_APP = 1,
    DFAB_ROLE_CORE = 2
} dfab_role;

typedef struct dfab_active_lease {
    int active;
    int ready;
    uid_t uid;
    pid_t pid;
    int fd;
    int lock_fd;
    uint64_t token;
    uint64_t generation;
    dfar_layout layout;
    char ring_name[DFAB_MAX_NAME_BYTES];
    xpc_connection_t peer;
} dfab_active_lease;

static dfab_active_lease g_leases[DFAB_MAX_UIDS];
static uint64_t g_next_generation = 1;
static uint64_t g_next_token = 1;
static dispatch_queue_t g_queue;
static os_log_t g_log;
static uid_t g_coreaudiod_uid;
static gid_t g_coreaudiod_gid;
static dispatch_source_t g_console_timer;

static void log_error(const char *format, ...)
{
    va_list arguments;
    va_start(arguments, format);
    char message[512];
    vsnprintf(message, sizeof(message), format, arguments);
    va_end(arguments);
    if (g_log != NULL) {
        os_log_error(g_log, "%{public}s", message);
    } else {
        fprintf(stderr, "deskfuse-audio-broker: %s\n", message);
    }
}

static int ensure_run_directory(void)
{
    struct stat information;
    if (lstat(DFAB_RUN_DIR, &information) != 0) {
        if (errno != ENOENT || mkdir(DFAB_RUN_DIR, 0700) != 0) {
            log_error("cannot create %s: %s", DFAB_RUN_DIR, strerror(errno));
            return 0;
        }
        if (chown(DFAB_RUN_DIR, 0, 0) != 0 || chmod(DFAB_RUN_DIR, 0700) != 0) {
            log_error("cannot secure %s: %s", DFAB_RUN_DIR, strerror(errno));
            return 0;
        }
        return 1;
    }
    if (!S_ISDIR(information.st_mode) || information.st_uid != 0 ||
        (information.st_mode & 077) != 0) {
        log_error("%s must be a root-owned 0700 directory", DFAB_RUN_DIR);
        return 0;
    }
    return 1;
}

static uid_t console_user(void)
{
    uid_t uid = (uid_t) -1;
    SCDynamicStoreRef store = SCDynamicStoreCreate(
        NULL, CFSTR("com.deskfuse.v2.audio.broker"), NULL, NULL);
    if (store != NULL) {
        CFStringRef name = SCDynamicStoreCopyConsoleUser(store, &uid, NULL);
        if (name != NULL) {
            CFRelease(name);
        }
        CFRelease(store);
    }
    if (uid == 0) {
        return (uid_t) -1;
    }
    return uid;
}

static dfab_active_lease *lease_for_uid(uid_t uid)
{
    for (size_t index = 0; index < DFAB_MAX_UIDS; ++index) {
        if (g_leases[index].active && g_leases[index].uid == uid) {
            return &g_leases[index];
        }
    }
    return NULL;
}

static dfab_active_lease *lease_for_peer(xpc_connection_t peer)
{
    for (size_t index = 0; index < DFAB_MAX_UIDS; ++index) {
        if (g_leases[index].active && g_leases[index].peer == peer) {
            return &g_leases[index];
        }
    }
    return NULL;
}

static dfab_active_lease *free_lease_slot(void)
{
    for (size_t index = 0; index < DFAB_MAX_UIDS; ++index) {
        if (!g_leases[index].active) {
            return &g_leases[index];
        }
    }
    return NULL;
}

static void revoke_header(dfab_active_lease *lease)
{
    if (lease == NULL || !lease->ready || lease->fd < 0) {
        return;
    }
    void *mapping = mmap(NULL, DFAR_HEADER_BYTES,
        PROT_READ | PROT_WRITE, MAP_SHARED, lease->fd, 0);
    if (mapping == MAP_FAILED) {
        return;
    }
    dfar_header *header = (dfar_header *) mapping;
    atomic_store_explicit(&header->publisher_state, DFAR_PUBLISHER_CLOSED,
        memory_order_release);
    atomic_store_explicit(&header->writer_epoch, 0, memory_order_release);
    atomic_store_explicit(&header->heartbeat_ticks, 0, memory_order_release);
    munmap(mapping, DFAR_HEADER_BYTES);
}

static void release_lease(dfab_active_lease *lease)
{
    if (lease == NULL || !lease->active) {
        return;
    }
    revoke_header(lease);
    lease->active = 0;
    lease->ready = 0;
    if (lease->fd >= 0) {
        close(lease->fd);
    }
    if (lease->lock_fd >= 0) {
        flock(lease->lock_fd, LOCK_UN);
        close(lease->lock_fd);
    }
    if (lease->peer != NULL) {
        xpc_release(lease->peer);
    }
    /* The ring itself was unlinked at creation; closing the last fd reclaims
       it. The lock file is intentionally retained in the root-only directory. */
    memset(lease, 0, sizeof(*lease));
    lease->fd = -1;
    lease->lock_fd = -1;
}

static void release_leases_for_peer(xpc_connection_t peer)
{
    for (size_t index = 0; index < DFAB_MAX_UIDS; ++index) {
        if (g_leases[index].active && g_leases[index].peer == peer) {
            release_lease(&g_leases[index]);
        }
    }
}

static void send_reply(xpc_connection_t peer, xpc_object_t reply)
{
    if (reply == NULL) {
        return;
    }
    xpc_connection_send_message(peer, reply);
    xpc_release(reply);
}

static void send_error(xpc_connection_t peer, xpc_object_t request, dfab_status status, const char *message)
{
    xpc_object_t reply = xpc_dictionary_create_reply(request);
    if (reply == NULL) { return; }
    xpc_dictionary_set_int64(reply, DFAB_KEY_STATUS, status);
    xpc_dictionary_set_string(reply, DFAB_KEY_ERROR,
        message != NULL ? message : "request rejected");
    send_reply(peer, reply);
}

static void add_layout_to_reply(xpc_object_t reply, const dfab_active_lease *lease)
{
    xpc_dictionary_set_uint64(reply, DFAB_KEY_CHANNELS, lease->layout.channel_count);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_CAPACITY, lease->layout.capacity_frames);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_SAMPLE_RATE, lease->layout.sample_rate);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_SLOT_FRAMES, lease->layout.slot_frames);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_SLOT_COUNT, lease->layout.slot_count);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_TOTAL_BYTES, lease->layout.total_bytes);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_SLOTS_OFFSET, lease->layout.slots_offset);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_DATA_OFFSET, lease->layout.data_offset);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_LAYOUT_CHECKSUM,
        dfar_layout_checksum(&lease->layout));
    xpc_dictionary_set_uint64(reply, DFAB_KEY_BROKER_GENERATION, lease->generation);
    xpc_dictionary_set_string(reply, DFAB_KEY_RING_NAME, lease->ring_name);
}

static int create_lease(
    const char *run_directory,
    uid_t uid,
    pid_t pid,
    uint32_t channels,
    uint32_t capacity_frames,
    uint32_t sample_rate,
    dfab_active_lease *lease,
    char *error,
    size_t error_size)
{
    dfar_layout layout;
    if (!dfar_layout_compute(channels, capacity_frames, sample_rate, &layout)) {
        snprintf(error, error_size, "invalid ring layout request");
        return DFAB_ERR_INVALID;
    }
    uint64_t generation = g_next_generation++;
    uint64_t token = g_next_token++;
    token ^= (uint64_t) uid << 32;
    token ^= generation;
    if (token == 0) {
        token = 1;
    }
    char path[DFAB_MAX_LOCK_PATH];
    int length = snprintf(path, sizeof(path), "%s/ring.XXXXXX", run_directory);
    if (length < 0 || (size_t) length >= sizeof(path)) {
        snprintf(error, error_size, "ring path is too long");
        return DFAB_ERR_INTERNAL;
    }
    int fd = mkostemp(path, O_CLOEXEC);
    if (fd < 0) {
        snprintf(error, error_size, "cannot create ring object (%s)", strerror(errno));
        return DFAB_ERR_INTERNAL;
    }
    if (unlink(path) != 0) {
        snprintf(error, error_size, "cannot unlink ring object (%s)", strerror(errno));
        close(fd);
        return DFAB_ERR_INTERNAL;
    }
    if (ftruncate(fd, (off_t) layout.total_bytes) != 0 ||
        fchown(fd, g_coreaudiod_uid, g_coreaudiod_gid) != 0 ||
        fchmod(fd, 0600) != 0) {
        snprintf(error, error_size, "cannot secure ring object (%s)", strerror(errno));
        close(fd);
        return DFAB_ERR_INTERNAL;
    }

    char lock_path[DFAB_MAX_LOCK_PATH];
    length = snprintf(lock_path, sizeof(lock_path), "%s/%u.lock", run_directory, uid);
    if (length < 0 || (size_t) length >= sizeof(lock_path)) {
        snprintf(error, error_size, "lease lock path is too long");
        close(fd);
        return DFAB_ERR_INTERNAL;
    }
    int lock_fd = open(lock_path, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (lock_fd < 0) {
        snprintf(error, error_size, "cannot create lease lock (%s)", strerror(errno));
        close(fd);
        return DFAB_ERR_INTERNAL;
    }
    if (flock(lock_fd, LOCK_EX | LOCK_NB) != 0) {
        snprintf(error, error_size, "another publisher lease is active");
        close(lock_fd);
        close(fd);
        return DFAB_ERR_BUSY;
    }
    (void) fchown(lock_fd, 0, 0);
    (void) fchmod(lock_fd, 0600);

    lease->active = 1;
    lease->ready = 0;
    lease->uid = uid;
    lease->pid = pid;
    lease->fd = fd;
    lease->lock_fd = lock_fd;
    lease->token = token;
    lease->generation = generation;
    lease->layout = layout;
    snprintf(lease->ring_name, sizeof(lease->ring_name), "df2.%u.%llx.pcm",
        uid, (unsigned long long) generation);
    return DFAB_OK;
}

static int verify_ready_header(dfab_active_lease *lease, char *error, size_t error_size)
{
    dfar_header header;
    ssize_t read_bytes = pread(lease->fd, &header, sizeof(header), 0);
    if (read_bytes != (ssize_t) sizeof(header)) {
        snprintf(error, error_size, "publisher header is incomplete");
        return DFAB_ERR_INVALID;
    }
    struct stat information;
    if (fstat(lease->fd, &information) != 0 ||
        information.st_size != (off_t) lease->layout.total_bytes) {
        snprintf(error, error_size, "ring fd size changed");
        return DFAB_ERR_SECURITY;
    }
    if (header.magic != DFAR_MAGIC ||
        header.version != lease->layout.version ||
        header.header_bytes != DFAR_HEADER_BYTES ||
        header.total_bytes != lease->layout.total_bytes ||
        header.capacity_frames != lease->layout.capacity_frames ||
        header.sample_rate != lease->layout.sample_rate ||
        header.channel_count != lease->layout.channel_count ||
        header.bytes_per_sample != lease->layout.bytes_per_sample ||
        header.slot_frames != lease->layout.slot_frames ||
        header.slot_count != lease->layout.slot_count ||
        header.slots_offset != lease->layout.slots_offset ||
        header.data_offset != lease->layout.data_offset) {
        snprintf(error, error_size, "publisher layout does not match the lease");
        return DFAB_ERR_SECURITY;
    }
    if (header.security_flags !=
            (DFAR_SECURITY_BROKER | DFAR_SECURITY_LAYOUT_SEALED) ||
        header.owner_uid != g_coreaudiod_uid ||
        header.lease_token != lease->token ||
        header.broker_generation != lease->generation ||
        atomic_load_explicit(&header.publisher_state, memory_order_acquire) !=
            DFAR_PUBLISHER_OPEN ||
        atomic_load_explicit(&header.writer_epoch, memory_order_acquire) == 0 ||
        atomic_load_explicit(&header.writer_generation, memory_order_acquire) == 0 ||
        atomic_load_explicit(&header.layout_checksum, memory_order_acquire) !=
            dfar_layout_checksum(&lease->layout)) {
        snprintf(error, error_size, "publisher security seal is invalid");
        return DFAB_ERR_SECURITY;
    }
    return DFAB_OK;
}

static void handle_acquire(xpc_connection_t peer, xpc_object_t message)
{
    uid_t console = console_user();
    uid_t euid = xpc_connection_get_euid(peer);
    if (console == (uid_t) -1 || euid != console) {
        send_error(peer, message, DFAB_ERR_DENIED, "publisher must be the console user");
        return;
    }
    if (lease_for_uid(euid) != NULL) {
        send_error(peer, message, DFAB_ERR_BUSY, "another publisher lease is active");
        return;
    }
    uint64_t channels = xpc_dictionary_get_uint64(message, DFAB_KEY_CHANNELS);
    uint64_t capacity = xpc_dictionary_get_uint64(message, DFAB_KEY_CAPACITY);
    uint64_t sample_rate = xpc_dictionary_get_uint64(message, DFAB_KEY_SAMPLE_RATE);
    if (channels < 1 || channels > 2 || capacity < 480 || capacity > 480000 ||
        sample_rate != 48000) {
        send_error(peer, message, DFAB_ERR_INVALID, "invalid ring request");
        return;
    }
    dfab_active_lease *lease = free_lease_slot();
    if (lease == NULL) {
        send_error(peer, message, DFAB_ERR_BUSY, "audio broker lease table is full");
        return;
    }
    char error[DFAB_MAX_ERROR_BYTES] = {0};
    int status = create_lease(DFAB_RUN_DIR, euid, xpc_connection_get_pid(peer),
        (uint32_t) channels, (uint32_t) capacity, (uint32_t) sample_rate,
        lease, error, sizeof(error));
    if (status != DFAB_OK) {
        send_error(peer, message, (dfab_status) status, error);
        return;
    }
    lease->peer = xpc_retain(peer);
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    if (reply == NULL) { return; }
    xpc_dictionary_set_int64(reply, DFAB_KEY_STATUS, DFAB_OK);
    xpc_dictionary_set_uint64(reply, DFAB_KEY_TOKEN, lease->token);
    add_layout_to_reply(reply, lease);
    xpc_object_t fd_object = xpc_fd_create(lease->fd);
    if (fd_object == NULL) {
        release_lease(lease);
        send_error(peer, message, DFAB_ERR_INTERNAL, "cannot pass ring fd");
        xpc_release(reply);
        return;
    }
    xpc_dictionary_set_value(reply, DFAB_KEY_FD, fd_object);
    xpc_release(fd_object);
    send_reply(peer, reply);
}

static void handle_ready(xpc_connection_t peer, xpc_object_t message)
{
    dfab_active_lease *lease = lease_for_peer(peer);
    uint64_t token = xpc_dictionary_get_uint64(message, DFAB_KEY_TOKEN);
    if (lease == NULL || !lease->active || lease->token != token) {
        send_error(peer, message, DFAB_ERR_NOT_OPEN, "no matching publisher lease");
        return;
    }
    if (lease->ready) {
        send_error(peer, message, DFAB_ERR_INVALID, "publisher lease is already sealed");
        return;
    }
    char error[DFAB_MAX_ERROR_BYTES] = {0};
    int status = verify_ready_header(lease, error, sizeof(error));
    if (status != DFAB_OK) {
        release_lease(lease);
        send_error(peer, message, (dfab_status) status, error);
        return;
    }
    lease->ready = 1;
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    if (reply == NULL) { return; }
    xpc_dictionary_set_int64(reply, DFAB_KEY_STATUS, DFAB_OK);
    send_reply(peer, reply);
}

static void handle_release(xpc_connection_t peer, xpc_object_t message)
{
    dfab_active_lease *lease = lease_for_peer(peer);
    uint64_t token = xpc_dictionary_get_uint64(message, DFAB_KEY_TOKEN);
    if (lease == NULL || !lease->active || lease->token != token) {
        send_error(peer, message, DFAB_ERR_NOT_OPEN, "no matching publisher lease");
        return;
    }
    release_lease(lease);
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    if (reply == NULL) { return; }
    xpc_dictionary_set_int64(reply, DFAB_KEY_STATUS, DFAB_OK);
    send_reply(peer, reply);
}

static void handle_reader(xpc_connection_t peer, xpc_object_t message)
{
    uid_t euid = xpc_connection_get_euid(peer);
    if (euid != g_coreaudiod_uid) {
        send_error(peer, message, DFAB_ERR_DENIED, "reader must run as _coreaudiod");
        return;
    }
    uid_t console = console_user();
    dfab_active_lease *lease = console != (uid_t) -1 ? lease_for_uid(console) : NULL;
    if (lease == NULL || !lease->active || !lease->ready) {
        send_error(peer, message, DFAB_ERR_NOT_OPEN, "no sealed publisher for the console user");
        return;
    }
    int fd = fcntl(lease->fd, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) {
        send_error(peer, message, DFAB_ERR_INTERNAL, "cannot duplicate ring fd");
        return;
    }
    xpc_object_t fd_object = xpc_fd_create(fd);
    close(fd);
    if (fd_object == NULL) {
        send_error(peer, message, DFAB_ERR_INTERNAL, "cannot pass ring fd");
        return;
    }
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    if (reply == NULL) { return; }
    xpc_dictionary_set_int64(reply, DFAB_KEY_STATUS, DFAB_OK);
    add_layout_to_reply(reply, lease);
    xpc_dictionary_set_value(reply, DFAB_KEY_FD, fd_object);
    xpc_release(fd_object);
    send_reply(peer, reply);
}

static void peer_event(xpc_connection_t peer, xpc_object_t event, dfab_role role)
{
    if (xpc_get_type(event) == XPC_TYPE_ERROR) {
        if (event == XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT) {
            log_error("peer rejected by code signing requirement");
        }
        release_leases_for_peer(peer);
        return;
    }
    if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) {
        return;
    }
    const char *operation = xpc_dictionary_get_string(event, DFAB_KEY_OP);
    if (operation == NULL) {
        send_error(peer, event, DFAB_ERR_INVALID, "missing broker operation");
        return;
    }
    if (role == DFAB_ROLE_APP) {
        if (strcmp(operation, DFAB_OP_ACQUIRE) == 0) {
            handle_acquire(peer, event);
        } else if (strcmp(operation, DFAB_OP_READY) == 0) {
            handle_ready(peer, event);
        } else if (strcmp(operation, DFAB_OP_RELEASE) == 0) {
            handle_release(peer, event);
        } else {
            send_error(peer, event, DFAB_ERR_UNSUPPORTED, "operation is not allowed");
        }
        return;
    }
    if (strcmp(operation, DFAB_OP_READER) == 0) {
        handle_reader(peer, event);
    } else {
        send_error(peer, event, DFAB_ERR_UNSUPPORTED, "operation is not allowed");
    }
}

static void listener_event(xpc_connection_t listener, xpc_object_t event, dfab_role role)
{
    (void) listener;
    if (xpc_get_type(event) != XPC_TYPE_CONNECTION) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR &&
            event == XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT) {
            log_error("listener rejected a peer by code signing requirement");
        }
        return;
    }
    xpc_connection_t peer = event;
    xpc_connection_set_target_queue(peer, g_queue);
    xpc_connection_set_event_handler(peer, ^(xpc_object_t message) {
        peer_event(peer, message, role);
    });
    xpc_connection_resume(peer);
}

static xpc_connection_t create_listener(const char *service, const char *requirement,
    dfab_role role)
{
    if (requirement == NULL || requirement[0] == '\0') {
        log_error("peer requirement for %s is not configured; refusing to serve", service);
        return NULL;
    }
    xpc_connection_t listener = xpc_connection_create_mach_service(
        service, g_queue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
    if (listener == NULL) {
        log_error("cannot create listener for %s", service);
        return NULL;
    }
    if (xpc_connection_set_peer_code_signing_requirement(listener, requirement) != 0) {
        log_error("invalid peer requirement for %s", service);
        xpc_release(listener);
        return NULL;
    }
    xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
        listener_event(listener, event, role);
    });
    xpc_connection_resume(listener);
    return listener;
}

static int check_registered_input(void)
{
    alarm(2);
    AudioObjectPropertyAddress address = { kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef uid = CFSTR(DF_V2_DEVICE_UID);
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(uid),
            &uid, &size, &device) != noErr || device == kAudioObjectUnknown) {
        return 1;
    }
    address = (AudioObjectPropertyAddress){ kAudioDevicePropertyStreams,
        kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain };
    return AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size) == noErr &&
        size >= sizeof(AudioStreamID) ? 0 : 1;
}

int main(int argument_count, char **arguments)
{
    if (argument_count == 2 && strcmp(arguments[1], "--check-registered-input") == 0) {
        return check_registered_input();
    }
    if (argument_count != 1) { return 2; }
    signal(SIGPIPE, SIG_IGN);
    if (geteuid() != 0) {
        fprintf(stderr, "DeskFuse audio broker must run as root\n");
        return 1;
    }
    struct passwd *core = getpwnam("_coreaudiod");
    if (core == NULL) {
        fprintf(stderr, "DeskFuse audio broker requires the _coreaudiod user\n");
        return 1;
    }
    g_coreaudiod_uid = core->pw_uid;
    g_coreaudiod_gid = core->pw_gid;
    g_log = os_log_create("com.deskfuse.v2.audio.broker", "broker");
    if (!ensure_run_directory()) {
        return 1;
    }
    g_queue = dispatch_queue_create("com.deskfuse.v2.audio.broker.queue",
        DISPATCH_QUEUE_SERIAL);
    for (size_t index = 0; index < DFAB_MAX_UIDS; ++index) {
        g_leases[index].fd = -1;
        g_leases[index].lock_fd = -1;
    }
    xpc_connection_t app = create_listener(DFAB_SERVICE_APP,
        DFAB_APP_PEER_REQUIREMENT, DFAB_ROLE_APP);
    xpc_connection_t core_listener = create_listener(DFAB_SERVICE_CORE,
        DFAB_CORE_PEER_REQUIREMENT, DFAB_ROLE_CORE);
    if (app == NULL || core_listener == NULL) {
        return 1;
    }
    // User switching is a revocation, never an automatic transfer of a live
    // microphone. Existing driver mappings observe publisher_state=closed.
    g_console_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_queue);
    dispatch_source_set_timer(g_console_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(g_console_timer, ^{
        uid_t current = console_user();
        for (size_t index = 0; index < DFAB_MAX_UIDS; ++index) {
            if (g_leases[index].active && g_leases[index].uid != current) {
                release_lease(&g_leases[index]);
            }
        }
    });
    dispatch_resume(g_console_timer);
    dispatch_main();
    return 0;
}
