#include <assert.h>

#define main deskfuse_broker_main
#include "../../AudioBroker/DeskFuseAudioBroker.c"
#undef main

int main(int argument_count, char **arguments)
{
    assert(argument_count == 2);
    g_coreaudiod_uid = geteuid();
    g_coreaudiod_gid = getegid();
    dfab_active_lease lease = {0};
    char error[DFAB_MAX_ERROR_BYTES] = {0};
    int status = create_lease(arguments[1], geteuid(), getpid(), 1, 24000, 48000,
        &lease, error, sizeof(error));
    if (status != DFAB_OK) { fprintf(stderr, "%s\n", error); }
    assert(status == DFAB_OK && lease.active && !lease.ready);

    struct stat info;
    assert(fstat(lease.fd, &info) == 0);
    assert(info.st_size == (off_t) lease.layout.total_bytes);
    assert(info.st_nlink == 0 && (info.st_mode & 0777) == 0600);
    assert((fcntl(lease.fd, F_GETFD) & FD_CLOEXEC) != 0);
    xpc_object_t descriptor = xpc_fd_create(lease.fd);
    assert(descriptor != NULL);
    int peer_fd = xpc_fd_dup(descriptor);
    assert(peer_fd >= 0);
    xpc_release(descriptor);

    dfar_header *header = mmap(NULL, DFAR_HEADER_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, peer_fd, 0);
    assert(header != MAP_FAILED);
    header->magic = DFAR_MAGIC;
    header->version = lease.layout.version;
    header->header_bytes = DFAR_HEADER_BYTES;
    header->total_bytes = lease.layout.total_bytes;
    header->capacity_frames = lease.layout.capacity_frames;
    header->sample_rate = lease.layout.sample_rate;
    header->channel_count = lease.layout.channel_count;
    header->bytes_per_sample = lease.layout.bytes_per_sample;
    header->slot_frames = lease.layout.slot_frames;
    header->slot_count = lease.layout.slot_count;
    header->slots_offset = lease.layout.slots_offset;
    header->data_offset = lease.layout.data_offset;
    header->owner_uid = g_coreaudiod_uid;
    header->security_flags = DFAR_SECURITY_BROKER | DFAR_SECURITY_LAYOUT_SEALED;
    header->lease_token = lease.token;
    header->broker_generation = lease.generation;
    atomic_store(&header->publisher_state, DFAR_PUBLISHER_OPEN);
    atomic_store(&header->writer_epoch, 1);
    atomic_store(&header->writer_generation, 1);
    atomic_store(&header->layout_checksum, dfar_layout_checksum(&lease.layout));
    assert(verify_ready_header(&lease, error, sizeof(error)) == DFAB_OK);
    lease.ready = 1;
    release_lease(&lease);
    assert(atomic_load(&header->publisher_state) == DFAR_PUBLISHER_CLOSED);
    assert(munmap(header, DFAR_HEADER_BYTES) == 0);
    close(peer_fd);
    return 0;
}
