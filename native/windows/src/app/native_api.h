#pragma once

#include <cstdint>

#ifdef _WIN32
#ifdef DFW_NATIVE_EXPORTS
#define DFW_API __declspec(dllexport)
#else
#define DFW_API __declspec(dllimport)
#endif
#else
#define DFW_API
#endif

extern "C" {

typedef struct DfwHandle DfwHandle;

// 0 opens WGC, 1 polls a frame, 2 releases the context on its capture thread.
typedef int (*DfwWindowCapture)(int operation, void* hwnd, void* dxgiDevice, void** context,
                                void** texture, int* width, int* height);
DFW_API void dfw_set_window_capture(DfwWindowCapture callback);

DFW_API DfwHandle* dfw_create(const char* data_dir_utf8);
DFW_API void dfw_destroy(DfwHandle* handle);

// Monotonic state revision for zero-allocation idle polling of engine and viewer state.
DFW_API std::uint64_t dfw_get_state_revision(DfwHandle* handle);

// Returned strings are UTF-8 heap allocations; release with dfw_free_string.
DFW_API char* dfw_get_state_json(DfwHandle* handle);
DFW_API char* dfw_get_history_json(DfwHandle* handle);
DFW_API char* dfw_get_history_text(DfwHandle* handle, const char* item_id);
DFW_API void dfw_free_string(char* str);

// Connection, LAN discovery & bidirectional pairing
DFW_API void dfw_pair(DfwHandle* handle, const char* host_utf8, std::uint16_t port);
DFW_API void dfw_connect(DfwHandle* handle, const char* host_utf8, std::uint16_t main_port);
DFW_API void dfw_disconnect(DfwHandle* handle);
DFW_API void dfw_forget_pairing(DfwHandle* handle);
DFW_API void dfw_refresh_discovery(DfwHandle* handle);
DFW_API void dfw_pair_discovered(DfwHandle* handle, const char* device_key_utf8);
DFW_API void dfw_start_pairing_window(DfwHandle* handle);
DFW_API void dfw_stop_pairing_window(DfwHandle* handle);
DFW_API void dfw_approve_pairing(DfwHandle* handle, const char* context_hex);
DFW_API void dfw_reject_pairing(DfwHandle* handle, const char* context_hex);
DFW_API void dfw_wait_for_connection(DfwHandle* handle);

// Multi-peer mesh management
DFW_API void dfw_select_peer(DfwHandle* handle, const char* device_key_utf8);
DFW_API void dfw_connect_peer(DfwHandle* handle, const char* device_key_utf8,
                              const char* host_utf8, std::uint16_t main_port);
DFW_API void dfw_disconnect_peer(DfwHandle* handle, const char* device_key_utf8);
DFW_API void dfw_set_share_trend(DfwHandle* handle, const char* device_key_utf8, int enabled);

DFW_API void dfw_set_playback_volume(DfwHandle* handle, const char* device_key_utf8, int volume);

DFW_API void dfw_set_system_audio(DfwHandle* handle, const char* device_key_utf8, int mode);
DFW_API void dfw_set_screen_link(DfwHandle* handle, const char* device_key_utf8, int enabled);
DFW_API void dfw_request_screen_action(DfwHandle* handle, const char* device_key_utf8, int lock);
DFW_API void dfw_screen_session_changed(DfwHandle* handle, int locked);
DFW_API void dfw_forget_peer(DfwHandle* handle, const char* device_key_utf8);
DFW_API void dfw_forget_all_peers(DfwHandle* handle);
DFW_API void dfw_wait_for_peer_connection(DfwHandle* handle, const char* device_key_utf8);

// Core features: clipboard, input, remote desktop, file transfer
DFW_API void dfw_set_new_pairing_paused(DfwHandle* handle, int paused);
DFW_API void dfw_set_file_shelf_enabled(DfwHandle* handle, int enabled);
// UI diagnostics accept short event codes only. Never pass display text or user content.
DFW_API void dfw_log_event(DfwHandle* handle, const char* category, const char* event_name, int failed);
DFW_API void dfw_set_clipboard_direction(DfwHandle* handle, const char* peer, int sending, int receiving);
DFW_API void dfw_set_clipboard_sync(DfwHandle* handle, int enabled);
DFW_API void dfw_set_input_allowed(DfwHandle* handle, int enabled);
DFW_API void dfw_toggle_control_mac(DfwHandle* handle);

// Mac-parity input sharing role, 2D screen layout, and seamless edge crossing
DFW_API void dfw_set_local_input_sharing(DfwHandle* handle, int keyboard, int enabled);
DFW_API void dfw_set_group_pause_enabled(DfwHandle* handle, int enabled);
DFW_API void dfw_resume_input_locally(DfwHandle* handle);
DFW_API void dfw_set_free_handoff(DfwHandle* handle, int enabled);
DFW_API void dfw_enable_local_controller(DfwHandle* handle);
DFW_API void dfw_stop_local_controller(DfwHandle* handle);
DFW_API void dfw_close_incoming_control(DfwHandle* handle);
DFW_API void dfw_resume_incoming_control(DfwHandle* handle);
DFW_API void dfw_set_pointer_option(DfwHandle* handle, int option, int value);
DFW_API void dfw_set_screen_crossing(DfwHandle* handle, int enabled);
DFW_API void dfw_return_to_local(DfwHandle* handle);
DFW_API void dfw_set_peer_in_layout(DfwHandle* handle, int included);
DFW_API char* dfw_preview_move_peer_json(DfwHandle* handle, double dx, double dy, double snap_distance);
DFW_API void dfw_move_peer_layout(DfwHandle* handle, double dx, double dy);
// Geometry-only preview. Commit must name the layout revision shown when the gesture began.
DFW_API char* dfw_preview_scale_layout(DfwHandle* handle, int is_local, double scale, int corner);
DFW_API void dfw_scale_layout(DfwHandle* handle, int is_local, double scale, int corner, std::uint64_t revision);
// Transient layout overlay: 0 cancel, 1 scale (x), 2 move (dx, dy), 3 linger after release.
DFW_API void dfw_project_layout(DfwHandle* handle, int kind, int is_local, double x, double y, int corner, std::uint64_t revision);
DFW_API char* dfw_layout_projection_json(DfwHandle* handle);
DFW_API std::uint64_t dfw_layout_projection_revision(DfwHandle* handle);
DFW_API void dfw_request_wallpapers(DfwHandle* handle);

// Must be called on the Windows UI thread that owns owner_hwnd.
DFW_API int dfw_open_remote_desktop(DfwHandle* handle, std::intptr_t owner_hwnd);
// Target kind: 0 = default, 1 = selected display, 2 = virtual display, 3 = application, 4 = selected display full screen.
DFW_API int dfw_open_remote_target(DfwHandle* handle, std::intptr_t owner_hwnd, const char* peer,
                                   int kind, std::uint32_t display, const char* app_id,
                                   const char* bundle, const char* name);
// Catalog responses are one-shot UTF-8 JSON. The caller frees them with dfw_free_string.
DFW_API int dfw_request_remote_catalog(DfwHandle* handle, const char* peer);
DFW_API char* dfw_take_remote_catalog(DfwHandle* handle, const char* peer);
DFW_API void dfw_cancel_remote_catalog(DfwHandle* handle);
DFW_API void dfw_close_remote_desktop(DfwHandle* handle);
// Pump incoming remote video frames on the UI thread (~16ms timer). Returns 1 while windows or queries remain.
DFW_API int dfw_pump_remote_desktop(DfwHandle* handle);

DFW_API void dfw_shelf_reveal(DfwHandle* handle);
DFW_API void dfw_shelf_reveal_at(DfwHandle* handle, double anchor_x, double anchor_y);
DFW_API void dfw_shelf_hide(DfwHandle* handle);
DFW_API void dfw_shelf_add(DfwHandle* handle, const char* paths_json);
DFW_API void dfw_shelf_remove(DfwHandle* handle, const char* ids_json);
DFW_API void dfw_shelf_send(DfwHandle* handle, const char* peer_key, const char* ids_json);
DFW_API void dfw_send_files(DfwHandle* handle, const char* paths_json);
DFW_API void dfw_send_files_to(DfwHandle* handle, const char* paths_json, const char* peer_key);
// Explorer sends to the selected connected peer, even when it is not the current peer.
DFW_API void dfw_send_explorer_files(DfwHandle* handle, const char* paths_json, const char* peer_key);
// Consume one completed batch as a UTF-8 JSON array of local paths. Null if none. Free with dfw_free_string.
DFW_API char* dfw_take_download_reveal(DfwHandle* handle);
DFW_API void dfw_set_clipboard_files_enabled(DfwHandle* handle, const char* peer, int enabled);
DFW_API void dfw_send_file(DfwHandle* handle, const char* source_path_utf8);
DFW_API void dfw_resend_transfer(DfwHandle* handle, const char* record_id, const char* peer_key);
DFW_API void dfw_remove_transfer_record(DfwHandle* handle, const char* record_id);
DFW_API void dfw_cancel_transfer(DfwHandle* handle, const char* offer_id);
DFW_API void dfw_accept_file_to_downloads(DfwHandle* handle);
DFW_API void dfw_accept_file(DfwHandle* handle, const char* dest_path_utf8);
DFW_API void dfw_decline_file(DfwHandle* handle);
DFW_API void dfw_respond_to_file_offer(DfwHandle* handle, const char* offer_id, int accept);

// Clipboard history mutations
DFW_API void dfw_copy_history_item(DfwHandle* handle, const char* item_id);
DFW_API void dfw_copy_history_item_with_result(DfwHandle* handle, const char* item_id,
                                               void (*completion)(std::uint32_t));
DFW_API void dfw_mark_history_item_used(DfwHandle* handle, const char* item_id);
DFW_API void dfw_toggle_favorite(DfwHandle* handle, const char* item_id);
DFW_API void dfw_delete_history_item(DfwHandle* handle, const char* item_id);
DFW_API void dfw_delete_history_items(DfwHandle* handle, const char* item_ids_json_utf8,
                                      int include_protected);
DFW_API void dfw_clear_history(DfwHandle* handle);
DFW_API void dfw_apply_history_retention(DfwHandle* handle, std::uint32_t days, std::uint64_t capacity_bytes);
DFW_API void dfw_clear_history_recent(DfwHandle* handle, int days);
// A zero cutoff previews all eligible entries. Pass the returned revision and
// clipboard serial when executing. Result is the count, -1 on failure, or -2
// when the preview is stale.
DFW_API void dfw_request_history_cleanup(DfwHandle* handle, std::uint64_t cutoff_ms,
                                         int execute, std::uint64_t revision,
                                         std::uint64_t clipboard_serial,
                                         void (*completion)(int, std::uint64_t, std::uint64_t));
DFW_API void dfw_create_list(DfwHandle* handle, const char* name_utf8);
DFW_API void dfw_create_list_with_item(DfwHandle* handle, const char* name_utf8, const char* item_id);
DFW_API void dfw_rename_list(DfwHandle* handle, const char* list_id, const char* name_utf8);
DFW_API void dfw_delete_list(DfwHandle* handle, const char* list_id);
DFW_API void dfw_toggle_item_list(DfwHandle* handle, const char* item_id, const char* list_id);

}  // extern "C"
