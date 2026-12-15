// Local MIT-licensed fork derived from mp_audio_stream 0.3.0 (miniaudio 0.11.21).
// Changes: multi-instance handle table, playback device enumeration & strict open-by-id,
// two independent per-ear lanes per handle with causal epoch fade-clear (zero SPSC reset race),
// and per-lane native telemetry & device-loss health check.

#pragma once

#ifdef __cplusplus
#ifdef _WIN32
    #define LAS_EXPORT extern "C" __declspec(dllexport)
#else
    #define LAS_EXPORT extern "C" __attribute__((visibility("default"))) __attribute__((used))
#endif
    #include <cstdint>
#else
    #define LAS_EXPORT extern
    #include <stdint.h>
#endif

// Playback device enumeration
LAS_EXPORT int64_t las_playback_device_count(void);
// WASAPI form factor for the same cached index as device_info: 2 headset, 1 speaker, 0 unknown.
LAS_EXPORT int32_t las_playback_device_kind(int32_t index);
LAS_EXPORT int64_t las_playback_device_info(
    int64_t index,
    char* id_buf,
    int64_t id_cap,
    char* name_buf,
    int64_t name_cap,
    int64_t* is_default_out
);

// Multi-instance dual-lane stereo playback handles
// stereo_mode: 0 = center (L=R=softclip(lane0+lane1)), 1 = split (L=lane0, R=lane1), 2 = swapped (L=lane1, R=lane0)
// Returns -8 if an explicit non-empty device_id_or_null is not found (never silently falls back to default).
LAS_EXPORT int64_t las_open_output(
    const char* device_id_or_null,
    int64_t sample_rate,
    int64_t buffer_ms,
    int64_t preroll_ms,
    int64_t stereo_mode
);
LAS_EXPORT int64_t las_set_stereo_mode(int64_t handle, int64_t stereo_mode);
LAS_EXPORT int64_t las_push_lane(int64_t handle, int64_t lane, const float* mono_samples, int64_t sample_count);
LAS_EXPORT int64_t las_end_turn(int64_t handle, int64_t lane);
// lane: 0, 1, or -1 (all lanes). Causal clear: discards ONLY frames written before this call.
LAS_EXPORT int64_t las_clear_lane(int64_t handle, int64_t lane, int64_t fade_ms);
LAS_EXPORT int64_t las_lane_stats(
    int64_t handle,
    int64_t lane,
    int64_t* queued_ms_out,
    int64_t* is_playing_out,
    int64_t* gaps_out,
    int64_t* full_out
);
// Returns 1 if output device is active/healthy, 0 if device stopped/lost mid-call, -1 if invalid handle.
LAS_EXPORT int64_t las_output_is_healthy(int64_t handle);
LAS_EXPORT int64_t las_output_reroute_count(int64_t handle);
LAS_EXPORT void las_close_output(int64_t handle);

// Shared-mode WASAPI, mono PCM16. Reads never wait for samples. Negative results indicate failure.
LAS_EXPORT int64_t las_open_capture(int64_t sample_rate, int64_t buffer_ms);
LAS_EXPORT int64_t las_read_capture(int64_t handle, int16_t* out_samples, int64_t max_samples);
LAS_EXPORT int64_t las_capture_is_healthy(int64_t handle);
LAS_EXPORT int64_t las_capture_dropped_frames(int32_t handle);
LAS_EXPORT void las_close_capture(int64_t handle);
