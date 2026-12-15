// Headless native C++ mixer property test.
// Exercises Codex D4, Claude NA4/NA7, stereo isolation, consecutive clears, fades, and ring wrap.

#include <cstdint>

// Exercise the dynamically bound AAudio backend on desktop with in-memory stream functions.
#ifndef __ANDROID__
#define MA_SUPPORT_AAUDIO
static int ma_android_sdk_version() { return 33; }
#endif
#include "../src/local_audio_stream.cc"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <future>
#include <iostream>
#include <random>
#include <vector>

#define CHECK(cond)                                                                                \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            std::cerr << "CHECK FAILED at line " << __LINE__ << ": " << #cond << "\n";             \
            std::exit(1);                                                                          \
        }                                                                                          \
    } while (0)

static float peak_side(const std::vector<float>& stereo, int side) {
    float p = 0.0f;
    for (size_t i = static_cast<size_t>(side); i < stereo.size(); i += 2) {
        p = (std::max)(p, std::fabs(stereo[i]));
    }
    return p;
}

static bool has_sample_near(const std::vector<float>& stereo, int side, float target, float tol = 0.02f) {
    for (size_t i = static_cast<size_t>(side); i < stereo.size(); i += 2) {
        if (std::fabs(stereo[i] - target) <= tol) return true;
    }
    return false;
}

static void init_headless_instance(OutputInstance& out, ma_uint32 ring_frames = 48000, ma_uint32 keep_frames = 7680) {
    out.closing.store(false);
    out.device_lost.store(0);
    out.sample_rate = 24000;
    out.stereo_mode.store(1);
    for (auto& lane : out.lanes) {
        CHECK(ma_pcm_rb_init(ma_format_f32, 1, ring_frames, nullptr, nullptr, &lane.rb) == MA_SUCCESS);
        lane.rb_init = true;
        lane.keep_frames = keep_frames;
        lane.exhausted = true;
        lane.last = 0.0f;
        lane.gain = 0.0f;
        lane.gain_step = 1.0f / 120.0f;
        lane.decay = 0.99f;
        lane.frames_written.store(0);
        lane.discard_until_frame.store(0);
        lane.frames_consumed_pub.store(0);
        lane.clear_fade_frames.store(0);
        lane.frames_consumed = 0;
        lane.seen_discard_target = 0;
        lane.active_clearing = false;
        lane.active_fade_remaining = 0;
        lane.active_fade_total = 0;
        lane.turn_open.store(0);
        lane.gaps_in_turn.store(0);
        lane.full_count.store(0);
        lane.is_playing.store(0);
    }
}

static void uninit_headless_instance(OutputInstance& out) {
    for (auto& lane : out.lanes) {
        if (lane.rb_init) {
            ma_pcm_rb_uninit(&lane.rb);
            lane.rb_init = false;
        }
    }
}

static void capture_ring_wrap() {
    auto mic = std::make_shared<CaptureInstance>();
    CHECK(ma_pcm_rb_init(ma_format_s16, 1, 4, nullptr, nullptr, &mic->rb) == MA_SUCCESS);
    mic->rb_init = true;
    mic->device.pUserData = mic.get();
    const auto handle = g_captures.publish(mic);
    const int16_t pcm[] = {32767, -32768, 1234, -5678, 23, 42};
    int16_t out[4]{};
    CHECK(las_capture_is_healthy(handle) == 1 && las_read_capture(handle, out, 4) == 0);
    capture_data_callback(&mic->device, nullptr, pcm, 3);
    CHECK(las_read_capture(handle, out, 2) == 2 && std::equal(out, out + 2, pcm));
    capture_data_callback(&mic->device, nullptr, pcm + 3, 3);
    CHECK(las_capture_dropped_frames(static_cast<int32_t>(handle)) == 0);
    CHECK(las_read_capture(handle, out, 4) == 4 && std::equal(out, out + 4, pcm + 2));
    capture_data_callback(&mic->device, nullptr, pcm, 6);
    capture_data_callback(&mic->device, nullptr, pcm, 1);
    CHECK(las_capture_dropped_frames(static_cast<int32_t>(handle)) == 3);
    const auto lost = ma_device_notification_init(&mic->device, ma_device_notification_type_stopped);
    capture_notification_callback(&lost);
    CHECK(las_read_capture(handle, out, 2) == 2 && std::equal(out, out + 2, pcm));
    CHECK(las_read_capture(handle, out, 4) == 2 && std::equal(out, out + 2, pcm + 2));
    CHECK(las_capture_is_healthy(handle) == 0 && las_read_capture(handle, out, 4) == -1);
    las_close_capture(handle);
    CHECK(las_capture_is_healthy(handle) == -1);
    CHECK(las_capture_dropped_frames(static_cast<int32_t>(handle)) == 0);
    CHECK(las_playback_device_kind(-1) == 0);
#if defined(_WIN32) && defined(MA_HAS_WASAPI)
    CHECK(endpoint_kind(Headphones) == 2 && endpoint_kind(Headset) == 2);
    CHECK(endpoint_kind(Speakers) == 1 && endpoint_kind(LineLevel) == 1);
    CHECK(endpoint_kind(SPDIF) == 1 && endpoint_kind(DigitalAudioDisplayDevice) == 1);
    CHECK(endpoint_kind(UnknownFormFactor) == 0);
#endif
}

struct MockAAudioStream {
    ma_aaudio_route* route;
    std::promise<void> inClose, finishClose;
    int closes = 0;
};

static ma_aaudio_result_t close_mock_stream(ma_AAudioStream* stream) {
    auto& mock = *reinterpret_cast<MockAAudioStream*>(stream);
    ++mock.closes;
    // AAudio close can itself wait for the final error callback on a different thread.
    std::thread callback([&] { ma_stream_error_callback__aaudio(stream, mock.route, -1); });
    callback.join();
    mock.inClose.set_value();
    mock.finishClose.get_future().wait();
    return MA_AAUDIO_OK;
}

static ma_aaudio_result_t fail_mock_builder(ma_AAudioStreamBuilder**) { return -1; }

static void queued_aaudio_reroutes(bool workerFirst) {
    ma_context ctx{};
    ctx.backend = ma_backend_aaudio;
    ctx.allocationCallbacks = ma_allocation_callbacks_init_default();
    ctx.aaudio.AAudioStream_close = reinterpret_cast<ma_proc>(close_mock_stream);
    ctx.aaudio.AAudio_createStreamBuilder = reinterpret_cast<ma_proc>(fail_mock_builder);
    CHECK(ma_mutex_init(&ctx.aaudio.rerouteLock) == MA_SUCCESS);
    CHECK(ma_mutex_init(&ctx.aaudio.callbackLock) == MA_SUCCESS);
    auto config = ma_device_job_thread_config_init();
    config.noThread = MA_TRUE;
    config.jobQueueFlags = MA_JOB_QUEUE_FLAG_NON_BLOCKING;
    CHECK(ma_device_job_thread_init(&config, &ctx.allocationCallbacks, &ctx.aaudio.jobThread) == MA_SUCCESS);
    auto dev = std::make_unique<ma_device>();
    dev->pContext = &ctx;
    dev->type = ma_device_type_playback;
    ma_device__set_state(dev.get(), ma_device_state_started);
    MockAAudioStream mock{};
    mock.route = static_cast<ma_aaudio_route*>(ma_malloc(sizeof(*mock.route), &ctx.allocationCallbacks));
    CHECK(mock.route != nullptr);
    *mock.route = {&ctx, dev.get(), ma_device_type_playback, 1};
    dev->aaudio.playbackRoute = mock.route;
    dev->aaudio.pStreamPlayback = &mock;
    for (int i = 0; i < 2; ++i) ma_stream_error_callback__aaudio(nullptr, mock.route, -1);
    ma_job first{}, duplicate{};
    CHECK(ma_device_job_thread_next(&ctx.aaudio.jobThread, &first) == MA_SUCCESS);
    CHECK(ma_device_job_thread_next(&ctx.aaudio.jobThread, &duplicate) == MA_SUCCESS);
    const auto uninit = [&] { CHECK(ma_device_uninit__aaudio(dev.get()) == MA_SUCCESS); };
    std::thread worker;
    if (workerFirst) {
        worker = std::thread([&] { CHECK(ma_job_process(&first) != MA_SUCCESS); });
    } else {
        worker = std::thread(uninit);
    }
    CHECK(mock.inClose.get_future().wait_for(std::chrono::seconds(3)) == std::future_status::ready);
    std::thread closer;
    if (workerFirst) closer = std::thread(uninit);
    mock.finishClose.set_value();
    worker.join();
    if (closer.joinable()) closer.join();
    dev.reset(); // Queued duplicate notifications must be safe even after the device is freed.
    if (!workerFirst) CHECK(ma_job_process(&first) == MA_SUCCESS);
    CHECK(ma_job_process(&duplicate) == MA_SUCCESS && mock.closes == 1);
    CHECK(ma_device_job_thread_next(&ctx.aaudio.jobThread, &first) == MA_NO_DATA_AVAILABLE);
    ma_device_job_thread_uninit(&ctx.aaudio.jobThread, &ctx.allocationCallbacks);
    ma_mutex_uninit(&ctx.aaudio.callbackLock);
    ma_mutex_uninit(&ctx.aaudio.rerouteLock);
}

static void stress_detach() {
    std::promise<void> entered, release, drained;
    auto resume = release.get_future();
    post_teardown([&] { entered.set_value(); resume.wait(); });
    entered.get_future().wait();
    int64_t previous = -1;
    for (int i = 0; i < 32; ++i) {
        const auto h = las_open_output(nullptr, 24000, 500, 10, 1);
        CHECK(h > previous);
        previous = h;
        std::shared_ptr<OutputInstance> inst;
        {
            std::lock_guard<std::mutex> guard(g_outputs.mu);
            inst = g_outputs.find_locked(h);
        }
        const auto route = ma_device_notification_init(&inst->device, ma_device_notification_type_rerouted);
        output_notification_callback(&route);
        CHECK(las_output_reroute_count(h) == 1 && las_output_is_healthy(h) == 1);
        std::promise<void> ready;
        std::thread notifier([&] {
            ready.set_value();
            while (!inst->closing.load()) output_notification_callback(&route);
            output_notification_callback(&route); // a last notification from the detached device
        });
        ready.get_future().wait();
        las_close_output(h);
        notifier.join();
        CHECK(las_output_reroute_count(h) == -1 && las_set_stereo_mode(h, 0) == -1);
        CHECK(inst->lanes[0].rb_init); // the worker is still parked; the callback still owns its ring
        las_close_output(h);
    }
    release.set_value();
    post_teardown([&] { drained.set_value(); });
    CHECK(drained.get_future().wait_for(std::chrono::seconds(5)) == std::future_status::ready);
}

int main() {
    const ma_backend silent = ma_backend_null;
    CHECK(ma_context_init(&silent, 1, nullptr, &g_context) == MA_SUCCESS);
    g_context_init = true;
    // 1. Codex D4 exact regression + stereo separation + old-vs-new causal clear check
    auto owned = std::make_shared<OutputInstance>();
    CHECK(g_outputs.publish(owned) == 0);
    OutputInstance& out = *owned;
    init_headless_instance(out);

    ma_device sim{};
    sim.pUserData = &out;
    auto render = [&](int frames) {
        std::vector<float> buf(static_cast<size_t>(frames) * 2, 0.0f);
        output_data_callback(&sim, buf.data(), nullptr, static_cast<ma_uint32>(frames));
        return buf;
    };
    auto push_val = [&](int lane, int frames, float val) {
        std::vector<float> pcm(static_cast<size_t>(frames), val);
        return las_push_lane(0, lane, pcm.data(), frames);
    };

    // Short left-only reply
    CHECK(push_val(0, 2400, 0.25f) == 0);
    CHECK(las_end_turn(0, 0) == 0);
    int64_t qms = 0, playing = 0, gaps = 0, full = 0;
    CHECK(las_lane_stats(0, 0, &qms, &playing, &gaps, &full) == 0);
    CHECK(qms >= 100);
    auto first = render(12000);
    CHECK(std::fabs(peak_side(first, 0) - 0.25f) < 0.01f);
    CHECK(peak_side(first, 1) == 0.0f);
    CHECK(las_lane_stats(0, 0, &qms, &playing, &gaps, &full) == 0);
    CHECK(qms == 0);

    // Overlapping independent left (+0.25) and right (-0.60)
    CHECK(push_val(0, 12000, 0.25f) == 0);
    CHECK(push_val(1, 12000, -0.60f) == 0);
    auto both = render(12000);
    CHECK(std::fabs(both[4000] - 0.25f) < 0.01f);
    CHECK(std::fabs(both[4001] - (-0.60f)) < 0.01f);
    render(12000); // drain

    // Replay ordering: clear(0) followed IMMEDIATELY by push(0.40) before callback runs!
    CHECK(las_clear_lane(0, -1, 0) == 0);
    CHECK(push_val(0, 12000, 0.40f) == 0);
    CHECK(las_end_turn(0, 0) == 0);
    auto replay = render(18000);
    CHECK(std::fabs(peak_side(replay, 0) - 0.40f) < 0.01f);

    // Old-audio replacement before callback: push old(0.90), clear(0), push new(0.35), render!
    // Must discard 100% of 0.90 and play 100% of 0.35!
    CHECK(push_val(0, 8000, 0.90f) == 0);
    CHECK(las_clear_lane(0, 0, 0) == 0);
    CHECK(push_val(0, 12000, 0.35f) == 0);
    CHECK(las_end_turn(0, 0) == 0);
    auto replaced = render(18000);
    CHECK(!has_sample_near(replaced, 0, 0.90f, 0.05f));
    CHECK(has_sample_near(replaced, 0, 0.35f, 0.01f));

    // Active 15ms fade-clear followed immediately by new samples: old fades out, new survives!
    CHECK(push_val(0, 14000, 0.80f) == 0);
    auto started = render(8000); // now actively playing 0.80
    CHECK(has_sample_near(started, 0, 0.80f, 0.02f));
    CHECK(las_clear_lane(0, 0, 15) == 0); // 360-frame fade over old samples
    CHECK(push_val(0, 12000, -0.45f) == 0);
    CHECK(las_end_turn(0, 0) == 0);
    auto faded_then_new = render(20000);
    CHECK(has_sample_near(faded_then_new, 0, -0.45f, 0.02f));

    // AAudio can report a reroute when earbuds disconnect. Ignore both notifications during close.
    CHECK(las_output_is_healthy(0) == 1);
    for (const auto type : {ma_device_notification_type_stopped, ma_device_notification_type_rerouted}) {
        const auto notification = ma_device_notification_init(&sim, type);
        out.closing.store(true);
        output_notification_callback(&notification);
        CHECK(las_output_is_healthy(0) == 1);
        out.closing.store(false);
        output_notification_callback(&notification);
        CHECK(las_output_is_healthy(0) == (type == ma_device_notification_type_rerouted ? 1 : 0));
        CHECK(las_output_reroute_count(0) == (type == ma_device_notification_type_rerouted ? 1 : 0));
        out.device_lost.store(0);
    }

    // Property test: 50 randomized push/clear/render/wraparound cycles on a compact ring (16384 frames)
    uninit_headless_instance(out);
    init_headless_instance(out, 16384, 2400);
    std::mt19937 rng(20261130);
    for (int trial = 0; trial < 50; ++trial) {
        const float old_tag = 0.70f;
        const float new_tag = 0.20f + 0.01f * static_cast<float>(trial % 20);
        const int old_n = 1000 + static_cast<int>(rng() % 5000);
        const int new_n = 3000 + static_cast<int>(rng() % 4000);
        const int fade_ms = (trial % 3 == 0) ? 0 : 10;

        CHECK(push_val(0, old_n, old_tag) == 0);
        if (trial % 2 == 0) render(500 + static_cast<int>(rng() % 2000));
        CHECK(las_clear_lane(0, 0, fade_ms) == 0);
        if (trial % 4 == 0) {
            // Double consecutive clear before callback
            CHECK(las_clear_lane(0, 0, 0) == 0);
        }
        CHECK(push_val(0, new_n, new_tag) == 0);
        CHECK(las_end_turn(0, 0) == 0);
        auto rendered = render(new_n + 6000);
        CHECK(has_sample_near(rendered, 0, new_tag, 0.02f));
        if (fade_ms == 0) {
            CHECK(!has_sample_near(rendered, 0, old_tag, 0.05f));
        }
        // Drain completely before next trial so ring stays clean
        render(4000);
    }

    uninit_headless_instance(out);

    // 2. NA4: explicit missing device ID must return -8 (never silently fall back to default)
    const int64_t missing_rc = las_open_output("nonexistent-device-id-deadbeef", 24000, 4000, 320, 0);
    CHECK(missing_rc == -8);
    las_close_output(0);
    capture_ring_wrap();
    queued_aaudio_reroutes(false);
    queued_aaudio_reroutes(true);
    stress_detach();
    ma_context_uninit(&g_context);

    std::cout << "PASS: mixer_prop_test (50 prop trials + D4 + NA4 + NA5)\n";
    return 0;
}
