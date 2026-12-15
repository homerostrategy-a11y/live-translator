// Local MIT-licensed fork derived from mp_audio_stream 0.3.0 (miniaudio 0.11.21).
// See local_audio_stream.h for change summary.

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <objbase.h>
#include <initguid.h>
#include <propsys.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>
#endif

#define MA_NO_DECODING
#define MA_NO_ENCODING
#define MINIAUDIO_IMPLEMENTATION
#include "./miniaudio/miniaudio.h"

#include "local_audio_stream.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <future>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

constexpr size_t kMaxHandles = 4;
constexpr int kNumLanes = 2; // 0 = You (EN->ZH), 1 = Them (ZH->EN)
constexpr float kEdgeFadeSec = 0.005f;

std::mutex g_context_mu;
ma_context g_context;
bool g_context_init = false;

struct CachedPlaybackDevice {
    std::string id_hex;
    std::string name;
    ma_device_id ma_id;
    bool is_default;
};

std::vector<CachedPlaybackDevice> g_cached_devices;

std::string bytes_to_hex(const void* data, size_t len) {
    static const char* kHex = "0123456789abcdef";
    const auto* p = static_cast<const unsigned char*>(data);
    std::string out;
    out.reserve(len * 2);
    for (size_t i = 0; i < len; ++i) {
        out.push_back(kHex[(p[i] >> 4) & 0x0F]);
        out.push_back(kHex[p[i] & 0x0F]);
    }
    return out;
}

bool ensure_context_locked() {
    if (g_context_init) return true;
    if (ma_context_init(nullptr, 0, nullptr, &g_context) != MA_SUCCESS) {
        return false;
    }
    g_context_init = true;
    return true;
}

bool refresh_devices_locked() {
    if (!ensure_context_locked()) return false;
    ma_device_info* pPlaybackInfos = nullptr;
    ma_uint32 playbackCount = 0;
    if (ma_context_get_devices(&g_context, &pPlaybackInfos, &playbackCount, nullptr, nullptr) != MA_SUCCESS) {
        return false;
    }
    g_cached_devices.clear();
    g_cached_devices.reserve(playbackCount);
    for (ma_uint32 i = 0; i < playbackCount; ++i) {
        CachedPlaybackDevice dev;
        dev.ma_id = pPlaybackInfos[i].id;
        dev.id_hex = bytes_to_hex(&pPlaybackInfos[i].id, sizeof(ma_device_id));
        dev.name = pPlaybackInfos[i].name;
        dev.is_default = (pPlaybackInfos[i].isDefault != MA_FALSE);
        g_cached_devices.push_back(std::move(dev));
    }
    return true;
}

inline float soft_clip_sum(float x) {
    const float ax = std::fabs(x);
    if (ax <= 0.85f) return x;
    const float excess = ax - 0.85f;
    const float limited = 0.85f + 0.13f * (excess / (excess + 0.13f));
    return x < 0.0f ? -limited : limited;
}

struct AudioLane {
    ma_pcm_rb rb;
    bool rb_init = false;
    ma_uint32 keep_frames = 0;
    bool exhausted = true;
    float last = 0.0f;
    float gain = 0.0f;
    float gain_step = 0.01f;
    float decay = 0.99f;

    // Monotonic causal frame accounting (fixes Codex D4 & Claude NA7: zero ma_pcm_rb_reset on live ring).
    // frames_written: incremented ONLY by producer after ma_pcm_rb_commit_write (includes end-turn padding).
    // discard_until_frame: set ONLY by producer in las_clear_lane to current frames_written.
    // frames_consumed: owned ONLY by audio callback thread (also published atomically for stats).
    std::atomic<uint64_t> frames_written{0};
    std::atomic<uint64_t> discard_until_frame{0};
    std::atomic<uint64_t> frames_consumed_pub{0};
    std::atomic<int64_t> clear_fade_frames{0};

    uint64_t frames_consumed = 0;
    uint64_t seen_discard_target = 0;
    int64_t active_fade_remaining = 0;
    int64_t active_fade_total = 0;
    bool active_clearing = false;

    std::atomic<int64_t> turn_open{0};
    std::atomic<int64_t> gaps_in_turn{0};
    std::atomic<int64_t> full_count{0};
    std::atomic<int64_t> is_playing{0};
};

// The worker never takes a handle-table lock. Its state outlives even a driver stuck at process exit.
class TeardownWorker {
    struct State {
        std::mutex mu;
        std::condition_variable changed;
        std::deque<std::function<void()>> jobs;
        bool stopping = false, done = false;
    };
    std::shared_ptr<State> state = std::make_shared<State>();
    std::thread worker;

    static void run(std::shared_ptr<State> s) {
        std::unique_lock<std::mutex> lock(s->mu);
        for (;;) {
            s->changed.wait(lock, [&] { return s->stopping || !s->jobs.empty(); });
            if (s->jobs.empty()) break;
            auto job = std::move(s->jobs.front());
            s->jobs.pop_front();
            lock.unlock();
            job();
            job = nullptr;
            lock.lock();
        }
        s->done = true;
        s->changed.notify_all();
    }
public:
    void post(std::function<void()> job) {
        std::lock_guard<std::mutex> lock(state->mu);
        if (!worker.joinable()) worker = std::thread(run, state);
        state->jobs.push_back(std::move(job));
        state->changed.notify_one();
    }
    ~TeardownWorker() {
        if (!worker.joinable()) return;
        std::unique_lock<std::mutex> lock(state->mu);
        state->stopping = true;
        state->changed.notify_one();
#ifdef _WIN32
        // At DLL detach a thread can still be awaiting loader notifications after its last C++ statement.
        lock.unlock();
        const bool done = ::WaitForSingleObject(worker.native_handle(), 100) == WAIT_OBJECT_0;
#else
        const bool done = state->changed.wait_for(lock, std::chrono::milliseconds(100), [&] { return state->done; });
        lock.unlock();
#endif
        if (done) worker.join(); else worker.detach();
    }
};

TeardownWorker g_teardown;
void post_teardown(std::function<void()> job) { g_teardown.post(std::move(job)); }

#ifdef _WIN32
struct ComApartment {
    const HRESULT result = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~ComApartment() { if (SUCCEEDED(result)) ::CoUninitialize(); }
};
#endif

struct DeviceInstance {
    std::atomic<bool> closing{false};
    std::atomic<int64_t> device_lost{0};
    ma_device device{};
    bool initialized = false;
};

template<class T>
void retire(std::shared_ptr<T> inst) {
    inst->closing.store(true);
    post_teardown([inst] {
#ifdef _WIN32
        const ComApartment apartment;
#endif
        if (inst->initialized) ma_device_uninit(&inst->device);
        // Only after uninit has joined the data callbacks may the instance release its rings.
    });
}

template<class T>
struct HandleTable {
    std::mutex mu;
    std::map<int64_t, std::shared_ptr<T>> live;
    int64_t next = 0;

    int64_t publish(const std::shared_ptr<T>& inst) {
        std::lock_guard<std::mutex> lock(mu);
        if (live.size() >= kMaxHandles || next == INT64_MAX) return -3;
        live.emplace(next, inst);
        return next++;
    }
    std::shared_ptr<T> find_locked(int64_t handle) {
        auto it = live.find(handle);
        return it == live.end() ? nullptr : it->second;
    }
    void close(int64_t handle) {
        std::shared_ptr<T> inst;
        {
            std::lock_guard<std::mutex> lock(mu);
            inst = find_locked(handle);
            if (!inst) return;
            inst->closing.store(true);
            live.erase(handle);
        }
        retire(std::move(inst));
    }
    ~HandleTable() {
        for (auto& entry : live) retire(std::move(entry.second));
    }
};

struct OutputInstance : DeviceInstance {
    std::atomic<int64_t> reroute_count{0};
    ma_uint32 sample_rate = 24000;
    std::atomic<int64_t> stereo_mode{0};
    AudioLane lanes[kNumLanes];
    ~OutputInstance() {
        for (auto& lane : lanes) if (lane.rb_init) ma_pcm_rb_uninit(&lane.rb);
    }
};

HandleTable<OutputInstance> g_outputs;

struct CaptureInstance : DeviceInstance {
    std::atomic<int64_t> dropped_frames{0};
    ma_pcm_rb rb{};
    bool rb_init = false;
    ~CaptureInstance() { if (rb_init) ma_pcm_rb_uninit(&rb); }
};

#if defined(_WIN32) && defined(MA_HAS_WASAPI)
// Keep capture's WASAPI command queue separate from playback. The same thread initializes and releases
// the context's COM apartment. Only device open/start run on the FFI caller's background isolate.
struct CaptureContext {
    std::shared_ptr<ma_context> context;
    std::mutex opening;

    ma_context* get_locked() {
        if (!context) {
            auto candidate = std::make_shared<ma_context>();
            auto ready = std::make_shared<std::promise<bool>>();
            auto result = ready->get_future();
            post_teardown([candidate, ready] {
                const ma_backend backend = ma_backend_wasapi;
                ready->set_value(ma_context_init(&backend, 1, nullptr, candidate.get()) == MA_SUCCESS);
            });
            if (!result.get()) return nullptr;
            context = std::move(candidate);
        }
        return context.get();
    }
    ~CaptureContext() {
        auto ctx = context;
        if (ctx) post_teardown([ctx] { ma_context_uninit(ctx.get()); });
    }
};
CaptureContext g_capture_context;
#endif
HandleTable<CaptureInstance> g_captures;

void capture_data_callback(ma_device* dev, void*, const void* input, ma_uint32 count) {
    auto* inst = static_cast<CaptureInstance*>(dev->pUserData);
    if (inst->closing.load()) return;
    const auto* src = static_cast<const int16_t*>(input);
    while (count > 0) {
        ma_uint32 n = count;
        void* dst = nullptr;
        if (ma_pcm_rb_acquire_write(&inst->rb, &n, &dst) != MA_SUCCESS || n == 0) {
            inst->dropped_frames.fetch_add(count, std::memory_order_relaxed);
            break;
        }
        if (src) {
            std::memcpy(dst, src, n * sizeof(*src));
            src += n;
        } else {
            std::memset(dst, 0, n * sizeof(int16_t));
        }
        ma_pcm_rb_commit_write(&inst->rb, n);
        count -= n;
    }
}

void capture_notification_callback(const ma_device_notification* event) {
    auto* inst = static_cast<CaptureInstance*>(event->pDevice->pUserData);
    if (event->type == ma_device_notification_type_stopped && !inst->closing.load()) inst->device_lost.store(1);
}

void consume_discard_up_to(AudioLane& lane, uint64_t discard_target) {
    while (lane.frames_consumed < discard_target) {
        const uint64_t rem = discard_target - lane.frames_consumed;
        ma_uint32 chunk = (rem > 4096ULL) ? 4096U : static_cast<ma_uint32>(rem);
        void* p = nullptr;
        if (ma_pcm_rb_acquire_read(&lane.rb, &chunk, &p) != MA_SUCCESS || chunk == 0) {
            break;
        }
        ma_pcm_rb_commit_read(&lane.rb, chunk);
        lane.frames_consumed += chunk;
    }
    lane.frames_consumed_pub.store(lane.frames_consumed, std::memory_order_release);
}

float step_lane_sample(AudioLane& lane) {
    const uint64_t discard_target = lane.discard_until_frame.load(std::memory_order_acquire);
    if (discard_target > lane.seen_discard_target) {
        lane.seen_discard_target = discard_target;
        const uint64_t old_rem = (discard_target > lane.frames_consumed)
            ? (discard_target - lane.frames_consumed)
            : 0ULL;
        const int64_t req_fade = lane.clear_fade_frames.load(std::memory_order_relaxed);
        if (req_fade > 0 && old_rem > 0 && lane.is_playing.load(std::memory_order_relaxed) != 0) {
            lane.active_clearing = true;
            lane.active_fade_total = static_cast<int64_t>(
                std::min<uint64_t>(static_cast<uint64_t>(req_fade), old_rem));
            lane.active_fade_remaining = lane.active_fade_total;
        } else {
            lane.active_clearing = false;
            lane.active_fade_remaining = 0;
            lane.active_fade_total = 0;
            if (old_rem > 0) {
                consume_discard_up_to(lane, discard_target);
                lane.exhausted = true;
                lane.gain = 0.0f;
                lane.last = 0.0f;
                lane.is_playing.store(0, std::memory_order_relaxed);
            }
        }
    }

    // Active smooth fade-out over designated pre-clear frames only (never touches frames >= discard_target).
    if (lane.active_clearing) {
        if (lane.active_fade_remaining > 0 && lane.frames_consumed < discard_target) {
            float sample = lane.last;
            ma_uint32 one = 1;
            void* p = nullptr;
            if (ma_pcm_rb_acquire_read(&lane.rb, &one, &p) == MA_SUCCESS && one == 1) {
                sample = *static_cast<const float*>(p);
                ma_pcm_rb_commit_read(&lane.rb, 1);
                lane.frames_consumed += 1;
                lane.frames_consumed_pub.store(lane.frames_consumed, std::memory_order_release);
            }
            const float ratio = (lane.active_fade_total > 0)
                ? static_cast<float>(lane.active_fade_remaining) / static_cast<float>(lane.active_fade_total)
                : 0.0f;
            const float out = sample * ratio;
            lane.last = out;
            lane.active_fade_remaining--;
            if (lane.active_fade_remaining <= 0 || lane.frames_consumed >= discard_target) {
                consume_discard_up_to(lane, discard_target);
                lane.exhausted = true;
                lane.gain = 0.0f;
                lane.last = 0.0f;
                lane.active_clearing = false;
                lane.is_playing.store(0, std::memory_order_relaxed);
            }
            return out;
        }
        consume_discard_up_to(lane, discard_target);
        lane.exhausted = true;
        lane.gain = 0.0f;
        lane.last = 0.0f;
        lane.active_clearing = false;
        lane.is_playing.store(0, std::memory_order_relaxed);
    }

    // Finish discarding any old pre-clear frames if ring was temporarily empty during a prior clear.
    if (lane.frames_consumed < discard_target) {
        consume_discard_up_to(lane, discard_target);
        lane.exhausted = true;
        lane.gain = 0.0f;
        lane.last = 0.0f;
        lane.is_playing.store(0, std::memory_order_relaxed);
        if (lane.frames_consumed < discard_target) {
            return 0.0f;
        }
    }

    const ma_uint32 avail = ma_pcm_rb_available_read(&lane.rb);
    if (lane.exhausted) {
        if (avail < lane.keep_frames || avail == 0) {
            lane.last *= lane.decay;
            lane.gain = 0.0f;
            lane.is_playing.store(0, std::memory_order_relaxed);
            return lane.last;
        }
        lane.exhausted = false;
    }

    ma_uint32 one = 1;
    void* p = nullptr;
    if (ma_pcm_rb_acquire_read(&lane.rb, &one, &p) == MA_SUCCESS && one == 1) {
        const float raw = *static_cast<const float*>(p);
        ma_pcm_rb_commit_read(&lane.rb, 1);
        lane.frames_consumed += 1;
        lane.frames_consumed_pub.store(lane.frames_consumed, std::memory_order_release);
        const float out = raw * lane.gain;
        lane.last = out;
        lane.gain += lane.gain_step;
        if (lane.gain > 1.0f) lane.gain = 1.0f;
        lane.is_playing.store(1, std::memory_order_relaxed);
        return out;
    }

    if (!lane.exhausted && lane.turn_open.load(std::memory_order_relaxed) != 0) {
        lane.gaps_in_turn.fetch_add(1, std::memory_order_relaxed);
    }
    lane.exhausted = true;
    lane.gain = 0.0f;
    lane.last *= lane.decay;
    lane.is_playing.store(0, std::memory_order_relaxed);
    return lane.last;
}

void output_data_callback(ma_device* pDevice, void* pOutput, const void* /*pInput*/, ma_uint32 frameCount) {
    auto* inst = static_cast<OutputInstance*>(pDevice->pUserData);
    auto* out = static_cast<float*>(pOutput);
    if (inst->closing.load(std::memory_order_acquire)) {
        std::fill_n(out, static_cast<size_t>(frameCount) * 2, 0.0f);
        return;
    }
    const int64_t mode = inst->stereo_mode.load(std::memory_order_relaxed);

    for (ma_uint32 f = 0; f < frameCount; ++f) {
        const float s0 = step_lane_sample(inst->lanes[0]); // ZH / You
        const float s1 = step_lane_sample(inst->lanes[1]); // EN / Them
        if (mode == 1) {
            out[f * 2]     = s0;
            out[f * 2 + 1] = s1;
        } else if (mode == 2) {
            out[f * 2]     = s1;
            out[f * 2 + 1] = s0;
        } else {
            const float mixed = soft_clip_sum(s0 + s1);
            out[f * 2]     = mixed;
            out[f * 2 + 1] = mixed;
        }
    }
}

void output_notification_callback(const ma_device_notification* pNotification) {
    if (!pNotification || !pNotification->pDevice) return;
    auto* inst = static_cast<OutputInstance*>(pNotification->pDevice->pUserData);
    if (!inst || inst->closing.load(std::memory_order_acquire)) return;
    if (pNotification->type == ma_device_notification_type_stopped) {
        inst->device_lost.store(1, std::memory_order_release);
    } else if (pNotification->type == ma_device_notification_type_rerouted) {
        inst->reroute_count.fetch_add(1, std::memory_order_release);
    }
}

ma_uint32 write_lane_frames(AudioLane& lane, const float* samples, ma_uint32 count) {
    ma_uint32 written = 0;
    while (written < count) {
        ma_uint32 chunk = count - written;
        void* p = nullptr;
        if (ma_pcm_rb_acquire_write(&lane.rb, &chunk, &p) != MA_SUCCESS || chunk == 0) {
            break;
        }
        std::memcpy(p, &samples[written], chunk * sizeof(float));
        ma_pcm_rb_commit_write(&lane.rb, chunk);
        written += chunk;
    }
    if (written > 0) {
        lane.frames_written.fetch_add(written, std::memory_order_release);
    }
    return written;
}

#if defined(_WIN32) && defined(MA_HAS_WASAPI)
int32_t endpoint_kind(ULONG form) {
    switch (form) {
        case Headphones:
        case Headset:
            return 2;
        case Speakers:
        case LineLevel:
        case SPDIF:
        case DigitalAudioDisplayDevice:
            return 1;
        default:
            return 0;
    }
}
#endif

} // namespace

LAS_EXPORT int64_t las_playback_device_count(void) {
    std::lock_guard<std::mutex> lock(g_context_mu);
    if (!refresh_devices_locked()) return 0;
    return static_cast<int64_t>(g_cached_devices.size());
}

LAS_EXPORT int32_t las_playback_device_kind(int32_t index) {
#if defined(_WIN32) && defined(MA_HAS_WASAPI)
    ma_device_id id{};
    {
        std::lock_guard<std::mutex> lock(g_context_mu);
        if (index < 0 || static_cast<size_t>(index) >= g_cached_devices.size() ||
            !g_context_init || g_context.backend != ma_backend_wasapi) return 0;
        id = g_cached_devices[static_cast<size_t>(index)].ma_id;
    }
    const ComApartment apartment;
    if (FAILED(apartment.result) && apartment.result != RPC_E_CHANGED_MODE) return 0;
    using Microsoft::WRL::ComPtr;
    ComPtr<IMMDeviceEnumerator> devices;
    ComPtr<IMMDevice> device;
    ComPtr<IPropertyStore> properties;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(devices.GetAddressOf()))) ||
        FAILED(devices->GetDevice(id.wasapi, device.GetAddressOf())) ||
        FAILED(device->OpenPropertyStore(STGM_READ, properties.GetAddressOf()))) return 0;
    PROPVARIANT value{};
    const auto hr = properties->GetValue(PKEY_AudioEndpoint_FormFactor, &value);
    const auto kind = SUCCEEDED(hr) && value.vt == VT_UI4 ? endpoint_kind(value.ulVal) : 0;
    PropVariantClear(&value);
    return kind;
#else
    (void)index;
    return 0;
#endif
}

LAS_EXPORT int64_t las_playback_device_info(
    int64_t index,
    char* id_buf,
    int64_t id_cap,
    char* name_buf,
    int64_t name_cap,
    int64_t* is_default_out
) {
    std::lock_guard<std::mutex> lock(g_context_mu);
    if (index < 0 || static_cast<size_t>(index) >= g_cached_devices.size()) return -1;
    const auto& dev = g_cached_devices[static_cast<size_t>(index)];
    if (id_buf && id_cap > 0) {
        std::snprintf(id_buf, static_cast<size_t>(id_cap), "%s", dev.id_hex.c_str());
    }
    if (name_buf && name_cap > 0) {
        std::snprintf(name_buf, static_cast<size_t>(name_cap), "%s", dev.name.c_str());
    }
    if (is_default_out) {
        *is_default_out = dev.is_default ? 1 : 0;
    }
    return 0;
}

LAS_EXPORT int64_t las_open_output(
    const char* device_id_or_null,
    int64_t sample_rate,
    int64_t buffer_ms,
    int64_t preroll_ms,
    int64_t stereo_mode
) {
    // The ring stores byte offsets with one wrap bit; keep checked arithmetic within that representation.
    if (sample_rate < 8000 || sample_rate > 192000 || buffer_ms < 500 || preroll_ms < 0 ||
        buffer_ms > (INT32_MAX / static_cast<int64_t>(sizeof(float))) * 1000 / sample_rate ||
        preroll_ms > (static_cast<int64_t>(UINT32_MAX) - sample_rate) * 1000 / sample_rate) {
        return -7;
    }

    const bool explicit_id_requested = (device_id_or_null != nullptr && device_id_or_null[0] != '\0');
    ma_device_id selected_id;
    bool has_selected_id = false;
    {
        std::lock_guard<std::mutex> ctx_lock(g_context_mu);
        if (!ensure_context_locked()) return -2;
        if (explicit_id_requested) {
            if (g_cached_devices.empty()) refresh_devices_locked();
            for (const auto& d : g_cached_devices) {
                if (d.id_hex == device_id_or_null) {
                    selected_id = d.ma_id;
                    has_selected_id = true;
                    break;
                }
            }
            if (!has_selected_id) {
                refresh_devices_locked();
                for (const auto& d : g_cached_devices) {
                    if (d.id_hex == device_id_or_null) {
                        selected_id = d.ma_id;
                        has_selected_id = true;
                        break;
                    }
                }
            }
            // NA4 / Codex D2: Never silently substitute default device when an explicit ID is missing!
            if (!has_selected_id) {
                return -8;
            }
        }
    }

    const ma_uint32 ring_frames = static_cast<ma_uint32>((sample_rate * buffer_ms) / 1000);
    const ma_uint32 keep_frames = static_cast<ma_uint32>((sample_rate * preroll_ms) / 1000);
    ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
    cfg.playback.format = ma_format_f32;
    cfg.playback.channels = 2;
    cfg.playback.pDeviceID = has_selected_id ? &selected_id : nullptr;
    cfg.sampleRate = static_cast<ma_uint32>(sample_rate);
    cfg.dataCallback = output_data_callback;
    cfg.notificationCallback = output_notification_callback;
#ifdef __ANDROID__
    // Android 14-17 (Motorola / Samsung S23): Conservative profile selects
    // AAUDIO_PERFORMANCE_MODE_NONE (shared AudioTrack), which opens cleanly alongside
    // AudioRecord and A2DP stereo earbuds without getting stolen.
    // Use `music` contentType (NOT `speech`) so OEM audio processors like Motorola Dolby Atmos
    // Dialogue Enhancer do NOT collapse hard-panned Left/Right earbud audio back into both ears.
    cfg.performanceProfile = ma_performance_profile_conservative;
    cfg.aaudio.usage = ma_aaudio_usage_media;
    cfg.aaudio.contentType = ma_aaudio_content_type_music;
#endif

    int open_err = 0;
    for (int attempt = 0; attempt < 2; ++attempt) {
        if (attempt > 0) {
            cfg.performanceProfile = ma_performance_profile_conservative;
            std::this_thread::sleep_for(std::chrono::milliseconds(80));
        }
        auto inst = std::make_shared<OutputInstance>();
        inst->sample_rate = cfg.sampleRate;
        inst->stereo_mode.store(stereo_mode);
        for (auto& lane : inst->lanes) {
            if (ma_pcm_rb_init(ma_format_f32, 1, ring_frames, nullptr, nullptr, &lane.rb) != MA_SUCCESS) return -6;
            lane.rb_init = true;
            lane.keep_frames = keep_frames;
            lane.gain_step = 1.0f / (kEdgeFadeSec * static_cast<float>(sample_rate));
            lane.decay = std::exp(-lane.gain_step);
        }
        cfg.pUserData = inst.get();
        if (ma_device_init(&g_context, &cfg, &inst->device) != MA_SUCCESS) {
            open_err = -4;
            continue;
        }
        inst->initialized = true;
        if (ma_device_start(&inst->device) == MA_SUCCESS) {
            const auto handle = g_outputs.publish(inst);
            if (handle < 0) retire(inst);
            return handle;
        }
        retire(inst);
        open_err = -5;
    }
    return open_err;
}

LAS_EXPORT int64_t las_set_stereo_mode(int64_t handle, int64_t stereo_mode) {
    std::lock_guard<std::mutex> lock(g_outputs.mu);
    auto inst = g_outputs.find_locked(handle);
    if (!inst) return -1;
    inst->stereo_mode.store(stereo_mode, std::memory_order_relaxed);
    return 0;
}

LAS_EXPORT int64_t las_push_lane(int64_t handle, int64_t lane_idx, const float* mono_samples, int64_t sample_count) {
    std::lock_guard<std::mutex> lock(g_outputs.mu);
    auto inst = g_outputs.find_locked(handle);
    if (!inst || sample_count > UINT32_MAX) return -1;
    if (lane_idx < 0 || lane_idx >= kNumLanes || !mono_samples || sample_count <= 0) return -1;
    auto& lane = inst->lanes[lane_idx];
    const auto frames = static_cast<ma_uint32>(sample_count);
    if (ma_pcm_rb_available_write(&lane.rb) < frames) {
        lane.full_count.fetch_add(1, std::memory_order_relaxed);
        return -1;
    }
    lane.turn_open.store(1, std::memory_order_relaxed);
    write_lane_frames(lane, mono_samples, frames);
    return 0;
}

LAS_EXPORT int64_t las_end_turn(int64_t handle, int64_t lane_idx) {
    std::lock_guard<std::mutex> lock(g_outputs.mu);
    auto inst = g_outputs.find_locked(handle);
    if (!inst) return -1;
    if (lane_idx < 0 || lane_idx >= kNumLanes) return -1;
    auto& lane = inst->lanes[lane_idx];
    lane.turn_open.store(0, std::memory_order_relaxed);
    const uint64_t written = lane.frames_written.load(std::memory_order_relaxed);
    const uint64_t consumed = lane.frames_consumed_pub.load(std::memory_order_acquire);
    const uint64_t discard = lane.discard_until_frame.load(std::memory_order_relaxed);
    const uint64_t floor_pos = std::max<uint64_t>(consumed, discard);
    const uint64_t effective_avail = (written > floor_pos) ? (written - floor_pos) : 0ULL;
    if (effective_avail > 0 && effective_avail < lane.keep_frames) {
        const ma_uint32 pad =
            static_cast<ma_uint32>(lane.keep_frames - effective_avail) + (inst->sample_rate * 40 / 1000);
        if (ma_pcm_rb_available_write(&lane.rb) >= pad) {
            std::vector<float> zeros(pad, 0.0f);
            write_lane_frames(lane, zeros.data(), pad);
        }
    }
    return 0;
}

LAS_EXPORT int64_t las_clear_lane(int64_t handle, int64_t lane_idx, int64_t fade_ms) {
    std::lock_guard<std::mutex> lock(g_outputs.mu);
    auto inst = g_outputs.find_locked(handle);
    if (!inst) return -1;
    const int64_t fade_frames = (fade_ms <= 0) ? 0 : (static_cast<int64_t>(inst->sample_rate) * fade_ms / 1000);
    const int start = (lane_idx < 0) ? 0 : static_cast<int>(lane_idx);
    const int end = (lane_idx < 0) ? (kNumLanes - 1) : static_cast<int>(lane_idx);
    if (start < 0 || end >= kNumLanes) return -1;
    for (int l = start; l <= end; ++l) {
        auto& lane = inst->lanes[l];
        lane.turn_open.store(0, std::memory_order_relaxed);
        const uint64_t target = lane.frames_written.load(std::memory_order_relaxed);
        lane.clear_fade_frames.store(fade_frames, std::memory_order_relaxed);
        lane.discard_until_frame.store(target, std::memory_order_release);
    }
    return 0;
}

LAS_EXPORT int64_t las_lane_stats(
    int64_t handle,
    int64_t lane_idx,
    int64_t* queued_ms_out,
    int64_t* is_playing_out,
    int64_t* gaps_out,
    int64_t* full_out
) {
    std::lock_guard<std::mutex> lock(g_outputs.mu);
    auto inst = g_outputs.find_locked(handle);
    if (!inst) return -1;
    if (lane_idx < 0 || lane_idx >= kNumLanes) return -1;
    auto& lane = inst->lanes[lane_idx];
    const uint64_t written = lane.frames_written.load(std::memory_order_acquire);
    const uint64_t consumed = lane.frames_consumed_pub.load(std::memory_order_acquire);
    const uint64_t discard = lane.discard_until_frame.load(std::memory_order_acquire);
    const uint64_t floor_pos = std::max<uint64_t>(consumed, discard);
    const uint64_t queued_frames = (written > floor_pos) ? (written - floor_pos) : 0ULL;
    if (queued_ms_out) {
        *queued_ms_out = static_cast<int64_t>((queued_frames * 1000ULL) / inst->sample_rate);
    }
    if (is_playing_out) *is_playing_out = lane.is_playing.load(std::memory_order_relaxed);
    if (gaps_out) *gaps_out = lane.gaps_in_turn.load(std::memory_order_relaxed);
    if (full_out) *full_out = lane.full_count.load(std::memory_order_relaxed);
    return 0;
}

LAS_EXPORT int64_t las_output_is_healthy(int64_t handle) {
    std::lock_guard<std::mutex> lock(g_outputs.mu);
    auto inst = g_outputs.find_locked(handle);
    return inst ? (inst->device_lost.load() == 0 ? 1 : 0) : -1;
}

LAS_EXPORT int64_t las_output_reroute_count(int64_t handle) {
    std::lock_guard<std::mutex> lock(g_outputs.mu);
    auto inst = g_outputs.find_locked(handle);
    return inst ? inst->reroute_count.load() : -1;
}

LAS_EXPORT void las_close_output(int64_t handle) { g_outputs.close(handle); }

LAS_EXPORT int64_t las_open_capture(int64_t sample_rate, int64_t buffer_ms) {
#if defined(_WIN32) && defined(MA_HAS_WASAPI)
    if (sample_rate < 8000 || sample_rate > 192000 || buffer_ms < 20 || buffer_ms > 30000) return -1;
    // A driver stuck opening one microphone cannot accumulate waiting opens or lock playback enumeration.
    std::unique_lock<std::mutex> lock(g_capture_context.opening, std::try_to_lock);
    if (!lock.owns_lock()) return -1;
    auto* context = g_capture_context.get_locked();
    if (!context) return -1;
    auto inst = std::make_shared<CaptureInstance>();
    const auto frames = static_cast<ma_uint32>(sample_rate * buffer_ms / 1000);
    if (ma_pcm_rb_init(ma_format_s16, 1, frames, nullptr, nullptr, &inst->rb) != MA_SUCCESS) return -1;
    inst->rb_init = true;
    ma_device_config cfg = ma_device_config_init(ma_device_type_capture);
    cfg.capture.shareMode = ma_share_mode_shared;
    cfg.capture.format = ma_format_s16;
    cfg.capture.channels = 1;
    cfg.sampleRate = static_cast<ma_uint32>(sample_rate);
    cfg.pUserData = inst.get();
    cfg.dataCallback = capture_data_callback;
    cfg.notificationCallback = capture_notification_callback;
    const ComApartment apartment;
    if (FAILED(apartment.result) && apartment.result != RPC_E_CHANGED_MODE) return -1;
    const auto init = ma_device_init(context, &cfg, &inst->device);
    inst->initialized = init == MA_SUCCESS;
    const bool started = inst->initialized && ma_device_start(&inst->device) == MA_SUCCESS;
    if (!inst->initialized) return -1;
    if (started) {
        const auto handle = g_captures.publish(inst);
        if (handle >= 0) return handle;
    }
    retire(inst);
#else
    (void)sample_rate;
    (void)buffer_ms;
#endif
    return -1;
}

LAS_EXPORT int64_t las_read_capture(int64_t handle, int16_t* out_samples, int64_t max_samples) {
    std::lock_guard<std::mutex> lock(g_captures.mu);
    auto inst = g_captures.find_locked(handle);
    if (!inst || max_samples < 0 || (max_samples && !out_samples)) return -1;
    const bool lost = inst->device_lost.load() != 0;
    const auto available = ma_pcm_rb_available_read(&inst->rb);
    if (lost && available == 0) return -1;
    const auto count = static_cast<ma_uint32>(std::min<int64_t>(available, max_samples));
    ma_uint32 read = 0;
    while (read < count) {
        ma_uint32 n = count - read;
        void* src = nullptr;
        if (ma_pcm_rb_acquire_read(&inst->rb, &n, &src) != MA_SUCCESS || n == 0) break;
        std::memcpy(out_samples + read, src, n * sizeof(*out_samples));
        ma_pcm_rb_commit_read(&inst->rb, n);
        read += n;
    }
    return read;
}

LAS_EXPORT int64_t las_capture_is_healthy(int64_t handle) {
    std::lock_guard<std::mutex> lock(g_captures.mu);
    auto inst = g_captures.find_locked(handle);
    return inst ? (inst->device_lost.load() == 0 ? 1 : 0) : -1;
}

LAS_EXPORT int64_t las_capture_dropped_frames(int32_t handle) {
    std::lock_guard<std::mutex> lock(g_captures.mu);
    auto inst = g_captures.find_locked(handle);
    return inst ? inst->dropped_frames.load(std::memory_order_relaxed) : 0;
}

LAS_EXPORT void las_close_capture(int64_t handle) { g_captures.close(handle); }
