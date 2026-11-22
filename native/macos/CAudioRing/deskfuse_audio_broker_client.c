#include "deskfuse_audio_broker_client.h"
#include "include/deskfuse_audio_broker_protocol.h"

#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xpc/xpc.h>

typedef struct dfab_lease_context {
    _Atomic int references;
    _Atomic bool invalidated;
} dfab_lease_context;

struct dfab_lease {
    xpc_connection_t connection;
    uint64_t token;
    dfab_lease_context *context;
};

static void context_release(dfab_lease_context *context)
{
    if (context == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&context->references, 1, memory_order_acq_rel) == 1) {
        free(context);
    }
}

static void context_finalizer(void *value)
{
    context_release((dfab_lease_context *) value);
}

static void set_error(char *error, size_t error_size, const char *format, ...)
{
    if (error == NULL || error_size == 0) {
        return;
    }
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(error, error_size, format, arguments);
    va_end(arguments);
}

static uid_t coreaudiod_uid(void)
{
    struct passwd *entry = getpwnam("_coreaudiod");
    return entry != NULL ? entry->pw_uid : (uid_t) -1;
}

static int layout_is_consistent(const dfar_layout *layout)
{
    if (layout == NULL) {
        return 0;
    }
    dfar_layout expected;
    if (layout->capacity_frames > UINT32_MAX) { return 0; }
    if (!dfar_layout_compute(layout->channel_count, (uint32_t) layout->capacity_frames,
            layout->sample_rate, &expected)) {
        return 0;
    }
    return expected.version == layout->version &&
        expected.header_bytes == layout->header_bytes &&
        expected.total_bytes == layout->total_bytes &&
        expected.capacity_frames == layout->capacity_frames &&
        expected.sample_rate == layout->sample_rate &&
        expected.channel_count == layout->channel_count &&
        expected.bytes_per_sample == layout->bytes_per_sample &&
        expected.slot_frames == layout->slot_frames &&
        expected.slot_count == layout->slot_count &&
        expected.slots_offset == layout->slots_offset &&
        expected.data_offset == layout->data_offset;
}

static int validate_fd(int fd, const dfar_layout *layout, char *error, size_t error_size)
{
    if (!layout_is_consistent(layout)) {
        set_error(error, error_size, "broker returned an inconsistent ring layout");
        return 0;
    }
    struct stat information;
    if (fstat(fd, &information) != 0) {
        set_error(error, error_size, "cannot inspect broker fd (%s)", strerror(errno));
        return 0;
    }
    if (information.st_size != (off_t) layout->total_bytes ||
        layout->total_bytes < DFAR_HEADER_BYTES ||
        layout->total_bytes > DFAR_MAX_RING_BYTES) {
        set_error(error, error_size, "broker fd size is invalid");
        return 0;
    }
    if ((information.st_mode & (S_IRWXG | S_IRWXO)) != 0) {
        set_error(error, error_size, "broker fd is group/world accessible");
        return 0;
    }
    uid_t core_uid = coreaudiod_uid();
    if (information.st_uid != 0 && information.st_uid != geteuid() &&
        information.st_uid != core_uid) {
        set_error(error, error_size, "broker fd has an unexpected owner");
        return 0;
    }
    return 1;
}

typedef struct dfab_request_context {
    _Atomic int references;
    pthread_mutex_t lock;
    dispatch_semaphore_t semaphore;
    xpc_object_t reply;
    int abandoned;
} dfab_request_context;

static void request_context_release(dfab_request_context *context)
{
    if (atomic_fetch_sub_explicit(&context->references, 1, memory_order_acq_rel) == 1) {
        if (context->reply != NULL) { xpc_release(context->reply); }
        dispatch_release(context->semaphore);
        pthread_mutex_destroy(&context->lock);
        free(context);
    }
}

static xpc_object_t send_request(
    xpc_connection_t connection,
    xpc_object_t request,
    char *error,
    size_t error_size,
    int *out_status)
{
    if (out_status != NULL) { *out_status = DFAB_ERR_UNAVAILABLE; }
    dfab_request_context *context = calloc(1, sizeof(*context));
    if (context == NULL) {
        set_error(error, error_size, "out of memory");
        return NULL;
    }
    atomic_init(&context->references, 2);
    pthread_mutex_init(&context->lock, NULL);
    context->semaphore = dispatch_semaphore_create(0);
    xpc_connection_send_message_with_reply(connection, request,
        dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t response) {
            pthread_mutex_lock(&context->lock);
            if (!context->abandoned && response != NULL) {
                context->reply = xpc_retain(response);
            }
            dispatch_semaphore_signal(context->semaphore);
            pthread_mutex_unlock(&context->lock);
            request_context_release(context);
        });
    int64_t timeout = (int64_t) DFAB_REPLY_TIMEOUT_MS * 1000 * 1000;
    long waited = dispatch_semaphore_wait(context->semaphore,
        dispatch_time(DISPATCH_TIME_NOW, timeout));
    pthread_mutex_lock(&context->lock);
    context->abandoned = 1;
    xpc_object_t reply = context->reply;
    context->reply = NULL;
    pthread_mutex_unlock(&context->lock);
    request_context_release(context);
    if (waited != 0) {
        if (reply != NULL) { xpc_release(reply); }
        xpc_connection_cancel(connection);
        set_error(error, error_size, "audio broker did not reply");
        return NULL;
    }
    if (reply == NULL) {
        set_error(error, error_size, "audio broker returned no reply");
        return NULL;
    }
    if (xpc_get_type(reply) == XPC_TYPE_ERROR) {
        const char *description = xpc_dictionary_get_string(reply, XPC_ERROR_KEY_DESCRIPTION);
        set_error(error, error_size, "audio broker unavailable: %s",
            description != NULL ? description : "connection error");
        xpc_release(reply);
        return NULL;
    }
    xpc_object_t status_object = xpc_get_type(reply) == XPC_TYPE_DICTIONARY
        ? xpc_dictionary_get_value(reply, DFAB_KEY_STATUS) : NULL;
    if (status_object == NULL || xpc_get_type(status_object) != XPC_TYPE_INT64) {
        set_error(error, error_size, "audio broker returned an invalid reply");
        xpc_release(reply);
        return NULL;
    }
    int64_t status = xpc_dictionary_get_int64(reply, DFAB_KEY_STATUS);
    if (status != DFAB_OK) {
        if (out_status != NULL) { *out_status = (int) status; }
        const char *message = xpc_dictionary_get_string(reply, DFAB_KEY_ERROR);
        set_error(error, error_size, "audio broker rejected request: %s",
            message != NULL ? message : dfab_status_message((int) status));
        xpc_release(reply);
        return NULL;
    }
    if (out_status != NULL) { *out_status = DFAB_OK; }
    return reply;
}

static int parse_layout(xpc_object_t reply, dfar_layout *layout)
{
    if (layout == NULL) {
        return 0;
    }
    memset(layout, 0, sizeof(*layout));
    layout->version = DFAR_VERSION;
    layout->header_bytes = DFAR_HEADER_BYTES;
    layout->total_bytes = xpc_dictionary_get_uint64(reply, DFAB_KEY_TOTAL_BYTES);
    layout->capacity_frames = xpc_dictionary_get_uint64(reply, DFAB_KEY_CAPACITY);
    layout->sample_rate = (uint32_t) xpc_dictionary_get_uint64(reply, DFAB_KEY_SAMPLE_RATE);
    layout->channel_count = (uint32_t) xpc_dictionary_get_uint64(reply, DFAB_KEY_CHANNELS);
    layout->bytes_per_sample = (uint32_t) sizeof(float);
    layout->slot_frames = (uint32_t) xpc_dictionary_get_uint64(reply, DFAB_KEY_SLOT_FRAMES);
    layout->slot_count = (uint32_t) xpc_dictionary_get_uint64(reply, DFAB_KEY_SLOT_COUNT);
    layout->slots_offset = xpc_dictionary_get_uint64(reply, DFAB_KEY_SLOTS_OFFSET);
    layout->data_offset = xpc_dictionary_get_uint64(reply, DFAB_KEY_DATA_OFFSET);
    return layout_is_consistent(layout) &&
        xpc_dictionary_get_uint64(reply, DFAB_KEY_LAYOUT_CHECKSUM) ==
            dfar_layout_checksum(layout);
}

static xpc_connection_t connect_service(const char *service, char *error, size_t error_size)
{
    xpc_connection_t connection = xpc_connection_create_mach_service(service, NULL, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (connection == NULL) {
        set_error(error, error_size, "cannot create audio broker connection");
        return NULL;
    }
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
        (void) event;
    });
    xpc_connection_resume(connection);
    return connection;
}

int dfab_publisher_acquire(
    uint32_t channel_count,
    uint32_t capacity_frames,
    uint32_t sample_rate,
    const char *device_uid,
    dfab_publisher_grant *out_grant,
    dfab_lease **out_lease,
    char *error,
    size_t error_size)
{
    if (out_grant == NULL || out_lease == NULL) {
        return DFAB_ERR_INVALID;
    }
    memset(out_grant, 0, sizeof(*out_grant));
    out_grant->fd = -1;
    *out_lease = NULL;
    if (error != NULL && error_size > 0) {
        error[0] = '\0';
    }
    dfar_layout layout;
    if (!dfar_layout_compute(channel_count, capacity_frames, sample_rate, &layout)) {
        set_error(error, error_size, "invalid ring configuration");
        return DFAB_ERR_INVALID;
    }
    xpc_connection_t connection = connect_service(DFAB_SERVICE_APP, error, error_size);
    if (connection == NULL) {
        return DFAB_ERR_UNAVAILABLE;
    }
    dfab_lease_context *context = (dfab_lease_context *) calloc(1, sizeof(*context));
    if (context == NULL) {
        xpc_connection_cancel(connection);
        xpc_release(connection);
        set_error(error, error_size, "out of memory");
        return DFAB_ERR_INTERNAL;
    }
    atomic_init(&context->references, 2);
    atomic_init(&context->invalidated, false);
    xpc_connection_set_context(connection, context);
    xpc_connection_set_finalizer_f(connection, context_finalizer);
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR) {
            atomic_store_explicit(&context->invalidated, true, memory_order_release);
        }
    });
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, DFAB_KEY_OP, DFAB_OP_ACQUIRE);
    xpc_dictionary_set_uint64(request, DFAB_KEY_CHANNELS, layout.channel_count);
    xpc_dictionary_set_uint64(request, DFAB_KEY_CAPACITY, layout.capacity_frames);
    xpc_dictionary_set_uint64(request, DFAB_KEY_SAMPLE_RATE, layout.sample_rate);
    if (device_uid != NULL) {
        xpc_dictionary_set_string(request, DFAB_KEY_DEVICE_UID, device_uid);
    }
    int broker_status = DFAB_ERR_UNAVAILABLE;
    xpc_object_t reply = send_request(connection, request, error, error_size,
        &broker_status);
    xpc_release(request);
    if (reply == NULL) {
        xpc_connection_cancel(connection);
        xpc_release(connection);
        context_release(context);
        return broker_status;
    }
    xpc_object_t fd_object = xpc_dictionary_get_value(reply, DFAB_KEY_FD);
    int fd = fd_object != NULL ? xpc_fd_dup(fd_object) : -1;
    if (fd < 0) {
        set_error(error, error_size, "audio broker returned no fd");
        xpc_release(reply);
        xpc_connection_cancel(connection);
        xpc_release(connection);
        context_release(context);
        return DFAB_ERR_INTERNAL;
    }
    if (!parse_layout(reply, &out_grant->layout) ||
        !validate_fd(fd, &out_grant->layout, error, error_size)) {
        close(fd);
        xpc_release(reply);
        xpc_connection_cancel(connection);
        xpc_release(connection);
        context_release(context);
        return DFAB_ERR_SECURITY;
    }
    out_grant->fd = fd;
    out_grant->lease_token = xpc_dictionary_get_uint64(reply, DFAB_KEY_TOKEN);
    out_grant->broker_generation =
        xpc_dictionary_get_uint64(reply, DFAB_KEY_BROKER_GENERATION);
    const char *name = xpc_dictionary_get_string(reply, DFAB_KEY_RING_NAME);
    if (name != NULL) {
        snprintf(out_grant->ring_name, sizeof(out_grant->ring_name), "%s", name);
    }
    dfab_lease *lease = (dfab_lease *) calloc(1, sizeof(dfab_lease));
    if (lease == NULL) {
        close(fd);
        out_grant->fd = -1;
        xpc_release(reply);
        xpc_connection_cancel(connection);
        xpc_release(connection);
        context_release(context);
        set_error(error, error_size, "out of memory");
        return DFAB_ERR_INTERNAL;
    }
    lease->connection = connection;
    lease->token = out_grant->lease_token;
    lease->context = context;
    *out_lease = lease;
    xpc_release(reply);
    return DFAB_OK;
}

int dfab_publisher_ready(
    dfab_lease *lease,
    uint64_t lease_token,
    const dfar_layout *layout,
    char *error,
    size_t error_size)
{
    if (lease == NULL || lease->connection == NULL || layout == NULL) {
        return DFAB_ERR_INVALID;
    }
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, DFAB_KEY_OP, DFAB_OP_READY);
    xpc_dictionary_set_uint64(request, DFAB_KEY_TOKEN, lease_token);
    xpc_dictionary_set_uint64(request, DFAB_KEY_LAYOUT_CHECKSUM,
        dfar_layout_checksum(layout));
    int broker_status = DFAB_ERR_UNAVAILABLE;
    xpc_object_t reply = send_request(lease->connection, request, error, error_size,
        &broker_status);
    xpc_release(request);
    if (reply == NULL) {
        return broker_status;
    }
    xpc_release(reply);
    return DFAB_OK;
}

int dfab_reader_acquire(
    dfab_reader_grant *out_grant,
    char *error,
    size_t error_size)
{
    if (out_grant == NULL) {
        return DFAB_ERR_INVALID;
    }
    memset(out_grant, 0, sizeof(*out_grant));
    out_grant->fd = -1;
    if (error != NULL && error_size > 0) {
        error[0] = '\0';
    }
    xpc_connection_t connection = connect_service(DFAB_SERVICE_CORE, error, error_size);
    if (connection == NULL) {
        return DFAB_ERR_UNAVAILABLE;
    }
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, DFAB_KEY_OP, DFAB_OP_READER);
    int broker_status = DFAB_ERR_UNAVAILABLE;
    xpc_object_t reply = send_request(connection, request, error, error_size,
        &broker_status);
    xpc_release(request);
    if (reply == NULL) {
        xpc_connection_cancel(connection);
        xpc_release(connection);
        return broker_status;
    }
    xpc_object_t fd_object = xpc_dictionary_get_value(reply, DFAB_KEY_FD);
    int fd = fd_object != NULL ? xpc_fd_dup(fd_object) : -1;
    if (fd < 0 || !parse_layout(reply, &out_grant->layout) ||
        !validate_fd(fd, &out_grant->layout, error, error_size)) {
        if (fd >= 0) {
            close(fd);
        }
        xpc_release(reply);
        xpc_connection_cancel(connection);
        xpc_release(connection);
        return DFAB_ERR_SECURITY;
    }
    out_grant->fd = fd;
    out_grant->broker_generation =
        xpc_dictionary_get_uint64(reply, DFAB_KEY_BROKER_GENERATION);
    const char *name = xpc_dictionary_get_string(reply, DFAB_KEY_RING_NAME);
    if (name != NULL) {
        snprintf(out_grant->ring_name, sizeof(out_grant->ring_name), "%s", name);
    }
    xpc_release(reply);
    xpc_connection_cancel(connection);
    xpc_release(connection);
    return DFAB_OK;
}

void dfab_lease_release(dfab_lease *lease)
{
    if (lease == NULL) {
        return;
    }
    if (lease->connection != NULL && dfab_lease_is_valid(lease)) {
        xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(request, DFAB_KEY_OP, DFAB_OP_RELEASE);
        xpc_dictionary_set_uint64(request, DFAB_KEY_TOKEN, lease->token);
        char ignored[DFAB_MAX_ERROR_BYTES];
        int ignored_status = DFAB_ERR_UNAVAILABLE;
        xpc_object_t reply = send_request(lease->connection, request, ignored,
            sizeof(ignored), &ignored_status);
        if (reply != NULL) {
            xpc_release(reply);
        }
        xpc_release(request);
    }
    if (lease->connection != NULL) {
        xpc_connection_cancel(lease->connection);
        xpc_release(lease->connection);
    }
    context_release(lease->context);
    lease->context = NULL;
    memset(lease, 0, sizeof(*lease));
    free(lease);
}

int dfab_lease_is_valid(const dfab_lease *lease)
{
    if (lease == NULL || lease->context == NULL) {
        return 0;
    }
    return atomic_load_explicit(&lease->context->invalidated, memory_order_acquire)
        ? 0 : 1;
}

const char *dfab_status_message(int status)
{
    switch (status) {
    case DFAB_OK: return "ok";
    case DFAB_ERR_UNAVAILABLE: return "audio broker unavailable";
    case DFAB_ERR_DENIED: return "audio broker denied this peer";
    case DFAB_ERR_BUSY: return "another publisher owns the ring";
    case DFAB_ERR_INVALID: return "invalid broker request";
    case DFAB_ERR_NOT_OPEN: return "no active publisher";
    case DFAB_ERR_INTERNAL: return "audio broker internal error";
    case DFAB_ERR_UNSUPPORTED: return "unsupported broker operation";
    case DFAB_ERR_SECURITY: return "audio broker rejected an insecure ring";
    default: return "unknown broker status";
    }
}
