#include <aspl/Driver.hpp>
#include <LegatoMeetingLoopbackUID.h>

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <limits>

#if LEGATO_LOOPBACK_DIAGNOSTICS
#include <algorithm>
#include <os/log.h>
#endif

namespace {

constexpr UInt32 sampleRate = 48'000;
constexpr UInt32 channelCount = 2;
constexpr auto deviceUID = LEGATO_MEETING_LOOPBACK_UID;

using StereoFrame = std::array<Float32, channelCount>;

// Keep about a third of a second of timestamped history. The HAL picks which frames
// to read, so an input client starting or stopping cannot consume another client's data.
constexpr std::size_t historyFrames = 16'384;
constexpr int64_t emptyFrame = std::numeric_limits<int64_t>::min();

struct TimestampedFrame {
    int64_t sampleTime = emptyFrame;
    StereoFrame samples{};
};

#if LEGATO_LOOPBACK_DIAGNOSTICS
struct Silence {
    uint64_t ahead = 0;
    uint64_t expired = 0;
    uint64_t unwritten = 0;
    uint64_t sourceZero = 0;

    uint64_t total() const { return ahead + expired + unwritten + sourceZero; }
};

struct LoopbackDiagnostics {
    int64_t writeEnd = emptyFrame;
    int64_t readEnd = emptyFrame;
    int64_t maxLead = 0;
    uint64_t writeSkipped = 0;
    uint64_t readSkipped = 0;
    uint64_t written = 0;
    uint64_t zeroWritten = 0;
    bool heardSignal = false;
    Silence pending;
    Silence largestBetweenSignal;

    static bool isSilent(const StereoFrame& samples) { return samples[0] == 0 && samples[1] == 0; }

    void read(int64_t sampleTime, const TimestampedFrame& frame) {
        if (sampleTime == frame.sampleTime && !isSilent(frame.samples)) {
            if (heardSignal && pending.total() > largestBetweenSignal.total()) {
                largestBetweenSignal = pending;
            }
            heardSignal = true;
            pending = {};
        } else if (heardSignal) {
            if (sampleTime == frame.sampleTime) {
                ++pending.sourceZero;
            } else if (sampleTime >= writeEnd) {
                ++pending.ahead;
                maxLead = std::max(maxLead, sampleTime - writeEnd + 1);
            } else if (sampleTime < writeEnd - static_cast<int64_t>(historyFrames)) {
                ++pending.expired;
            } else {
                ++pending.unwritten;
            }
        }
    }

    static void updateEnd(int64_t& end, uint64_t& skipped, int64_t start, UInt32 byteCount) {
        if (end != emptyFrame && start > end) {
            skipped += start - end;
        }
        end = std::max(end, start + static_cast<int64_t>(byteCount / sizeof(StereoFrame)));
    }
};
#endif

class LoopbackDevice final : public aspl::Device {
public:
    using aspl::Device::Device;

    OSStatus GetPropertyData(AudioObjectID objectID, pid_t clientPID,
        const AudioObjectPropertyAddress* address, UInt32 qualifierSize, const void* qualifier,
        UInt32 inputSize, UInt32* outputSize, void* output) const override {
        const auto status = Device::GetPropertyData(
            objectID, clientPID, address, qualifierSize, qualifier, inputSize, outputSize, output);

        // libASPL reports the same default eligibility for both directions. The
        // output must be selectable for mirroring, but the input is not a microphone.
        if (status == kAudioHardwareNoError && output
            && address->mSelector == kAudioDevicePropertyDeviceCanBeDefaultDevice
            && address->mScope == kAudioObjectPropertyScopeInput) {
            const UInt32 ineligible = 0;
            std::memcpy(output, &ineligible, sizeof(ineligible));
        }
        return status;
    }
};

class Loopback final : public aspl::ControlRequestHandler, public aspl::IORequestHandler {
public:
    OSStatus OnStartIO() override {
        for (auto& frame : history_) {
            frame.sampleTime = emptyFrame;
        }
#if LEGATO_LOOPBACK_DIAGNOSTICS
        diagnostics_ = {};
#endif
        return kAudioHardwareNoError;
    }

#if LEGATO_LOOPBACK_DIAGNOSTICS
    void OnStopIO() override {
        const auto& gap = diagnostics_.largestBetweenSignal;
        os_log(OS_LOG_DEFAULT,
            "LegatoLoopback frames: written=%llu zeroWritten=%llu writeSkipped=%llu readSkipped=%llu "
            "interiorSilence=%llu ahead=%llu expired=%llu unwritten=%llu sourceZero=%llu maxReadLead=%lld",
            diagnostics_.written, diagnostics_.zeroWritten, diagnostics_.writeSkipped, diagnostics_.readSkipped,
            gap.total(), gap.ahead, gap.expired, gap.unwritten, gap.sourceZero, diagnostics_.maxLead);
    }
#endif

    void OnReadClientInput(const std::shared_ptr<aspl::Client>&,
        const std::shared_ptr<aspl::Stream>&, Float64, Float64 timestamp,
        void* bytes, UInt32 byteCount) override {
        if (!validTimestamp(timestamp) || byteCount % sizeof(StereoFrame) != 0) {
            std::memset(bytes, 0, byteCount);
            return;
        }

        auto* destination = static_cast<std::byte*>(bytes);
        auto sampleTime = std::llround(timestamp);
#if LEGATO_LOOPBACK_DIAGNOSTICS
        LoopbackDiagnostics::updateEnd(diagnostics_.readEnd, diagnostics_.readSkipped, sampleTime, byteCount);
#endif
        constexpr StereoFrame silence{};
        for (UInt32 offset = 0; offset < byteCount; offset += sizeof(StereoFrame), ++sampleTime) {
            const auto& frame = at(sampleTime);
            const auto& samples = frame.sampleTime == sampleTime ? frame.samples : silence;
            std::memcpy(destination + offset, &samples, sizeof(samples));
#if LEGATO_LOOPBACK_DIAGNOSTICS
            diagnostics_.read(sampleTime, frame);
#endif
        }
    }

    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&,
        Float64, Float64 timestamp, const void* bytes, UInt32 byteCount) override {
        if (!validTimestamp(timestamp) || byteCount % sizeof(StereoFrame) != 0) {
            return;
        }

        const auto* source = static_cast<const std::byte*>(bytes);
        auto sampleTime = std::llround(timestamp);
#if LEGATO_LOOPBACK_DIAGNOSTICS
        LoopbackDiagnostics::updateEnd(diagnostics_.writeEnd, diagnostics_.writeSkipped, sampleTime, byteCount);
        diagnostics_.written += byteCount / sizeof(StereoFrame);
#endif
        for (UInt32 offset = 0; offset < byteCount; offset += sizeof(StereoFrame), ++sampleTime) {
            auto& frame = at(sampleTime);
            std::memcpy(&frame.samples, source + offset, sizeof(frame.samples));
            frame.sampleTime = sampleTime;
#if LEGATO_LOOPBACK_DIAGNOSTICS
            diagnostics_.zeroWritten += LoopbackDiagnostics::isSilent(frame.samples);
#endif
        }
    }

private:
    static bool validTimestamp(Float64 timestamp) {
        // A sample clock arrives as a double. Reject NaN and values outside its exact
        // integer range before rounding, leaving ample room to add the callback size.
        constexpr double limit = 0x1p53;
        return timestamp > -limit && timestamp < limit;
    }

    TimestampedFrame& at(int64_t sampleTime) {
        return history_[static_cast<uint64_t>(sampleTime) % historyFrames];
    }

    // libASPL v3.1.2 serializes StartIO and DoIOOperation for each device. This
    // fixed buffer adds no locks, allocation, or file I/O to its audio callbacks.
    std::array<TimestampedFrame, historyFrames> history_{};
#if LEGATO_LOOPBACK_DIAGNOSTICS
    LoopbackDiagnostics diagnostics_{};
#endif
};

std::shared_ptr<aspl::Driver> makeDriver() {
    auto context = std::make_shared<aspl::Context>();
    aspl::DeviceParameters parameters;
    parameters.Name = "Legato Meeting Audio";
    parameters.Manufacturer = "Legato";
    parameters.DeviceUID = deviceUID;
    parameters.ModelUID = deviceUID;
    parameters.SampleRate = sampleRate;
    parameters.ChannelCount = channelCount;
    parameters.CanBeDefaultForSystemSounds = false;
    auto device = std::make_shared<LoopbackDevice>(context, parameters);

    aspl::StreamParameters stream;
    stream.Format = {
        sampleRate,
        kAudioFormatLinearPCM,
        kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        sizeof(StereoFrame),
        1,
        sizeof(StereoFrame),
        channelCount,
        8 * sizeof(Float32),
        0,
    };
    stream.Direction = aspl::Direction::Input;
    device->AddStreamAsync(stream);
    stream.Direction = aspl::Direction::Output;
    device->AddStreamAsync(stream);

    auto loopback = std::make_shared<Loopback>();
    device->SetControlHandler(loopback);
    device->SetIOHandler(loopback);

    aspl::PluginParameters pluginParameters;
    pluginParameters.Manufacturer = parameters.Manufacturer;
    auto plugin = std::make_shared<aspl::Plugin>(context, pluginParameters);
    plugin->AddDevice(device);
    return std::make_shared<aspl::Driver>(context, plugin);
}

} // namespace

extern "C" void* LegatoMeetingLoopbackFactory(CFAllocatorRef, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }
    static const auto driver = makeDriver();
    return driver->GetReference();
}
