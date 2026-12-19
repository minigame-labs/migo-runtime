#include "system_switches.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <winrt/Windows.Devices.Enumeration.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Security.Authorization.AppCapabilityAccess.h>

#include <mutex>
#include <optional>
#include <utility>
#include <vector>

namespace migo::windows_host {

namespace {

namespace access = winrt::Windows::Security::Authorization::AppCapabilityAccess;
namespace enumeration = winrt::Windows::Devices::Enumeration;
namespace radios = winrt::Windows::Devices::Radios;
using winrt::Windows::Foundation::AsyncStatus;
using winrt::Windows::Foundation::IAsyncOperation;
using winrt::Windows::Foundation::IInspectable;
using winrt::Windows::Foundation::Collections::IVectorView;

/// Where the system's threads hand their news to the GUI thread: closed before
/// the switches go, after which it hands nothing.
class Relay final {
public:
    explicit Relay(SystemSwitches::Post post) : post_(std::move(post)) {}

    void send(std::function<void()> task) {
        const std::lock_guard<std::mutex> lock(mutex_);
        if (open_) post_(std::move(task));
    }

    void close() {
        const std::lock_guard<std::mutex> lock(mutex_);
        open_ = false;
    }

private:
    std::mutex mutex_;
    SystemSwitches::Post post_;
    bool open_ = true;
};

}  // namespace

class SystemSwitches::Impl final {
public:
    Impl(Report report, Post post) : report_(std::move(report)), relay_(std::make_shared<Relay>(std::move(post))) {
        watchLocation();
        watchRadioDevices();
        findRadios();
    }

    ~Impl() {
        *alive_ = false;
        relay_->close();
        if (devices_ != nullptr) {
            try {
                devices_.Stop();
            } catch (const winrt::hresult_error &) {
                // Not started, or stopping already: nothing is left to stop.
            }
        }
    }

private:
    /// What brings `work` to the GUI thread, run there if this is still there
    /// when it gets to it -- for a handler the system calls on a thread of its
    /// own, perhaps after this is gone: it holds the relay, never this.
    std::function<void()> bringer(void (Impl::*work)()) const {
        const std::shared_ptr<Relay> relay = relay_;
        const std::shared_ptr<bool> alive = alive_;
        Impl *const self = const_cast<Impl *>(this);
        return [relay, self, alive, work] {
            relay->send([self, alive, work] {
                if (*alive) (self->*work)();
            });
        };
    }

    void watchLocation() {
        try {
            location_ = access::AppCapability::Create(L"location");
            const std::function<void()> changed = bringer(&Impl::readLocation);
            location_changed_ = location_.AccessChanged(
                winrt::auto_revoke,
                [changed](access::AppCapability const &, access::AppCapabilityAccessChangedEventArgs const &) { changed(); });
        } catch (const winrt::hresult_error &) {
            // A Windows that cannot say: the switch stays unreported, off.
            location_ = nullptr;
        }
        readLocation();
    }

    void readLocation() {
        bool enabled = false;
        if (location_ != nullptr) {
            try {
                enabled = location_.CheckAccess() != access::AppCapabilityAccessStatus::DeniedBySystem;
            } catch (const winrt::hresult_error &) {
                enabled = false;
            }
        }
        location_enabled_ = enabled;
        tell();
    }

    /// Radios coming and going: each is a device of the radios' own kind.
    void watchRadioDevices() {
        try {
            devices_ = enumeration::DeviceInformation::CreateWatcher(radios::Radio::GetDeviceSelector());
            const std::function<void()> settled = bringer(&Impl::devicesEnumerated);
            const std::function<void()> changed = bringer(&Impl::devicesChanged);
            devices_enumerated_ = devices_.EnumerationCompleted(
                winrt::auto_revoke, [settled](enumeration::DeviceWatcher const &, IInspectable const &) { settled(); });
            device_added_ = devices_.Added(
                winrt::auto_revoke, [changed](enumeration::DeviceWatcher const &, enumeration::DeviceInformation const &) {
                    changed();
                });
            device_removed_ = devices_.Removed(
                winrt::auto_revoke,
                [changed](enumeration::DeviceWatcher const &, enumeration::DeviceInformationUpdate const &) { changed(); });
            devices_.Start();
        } catch (const winrt::hresult_error &) {
            // No news of radios coming and going: those found at the start are the ones watched.
            devices_ = nullptr;
        }
    }

    /// The watcher has named every radio there was when it started: from here a
    /// device added or removed is news.
    void devicesEnumerated() { devices_settled_ = true; }

    void devicesChanged() {
        if (devices_settled_) findRadios();
    }

    void findRadios() {
        const std::shared_ptr<Relay> relay = relay_;
        const std::shared_ptr<bool> alive = alive_;
        Impl *const self = this;
        try {
            radios::Radio::GetRadiosAsync().Completed(
                [relay, self, alive](IAsyncOperation<IVectorView<radios::Radio>> const &request, AsyncStatus status) {
                    std::vector<radios::Radio> found;
                    if (status == AsyncStatus::Completed) {
                        try {
                            for (const radios::Radio &radio : request.GetResults()) found.push_back(radio);
                        } catch (const winrt::hresult_error &) {
                            found.clear();
                        }
                    }
                    relay->send([self, alive, found = std::move(found)]() mutable {
                        if (*alive) self->adopt(std::move(found));
                    });
                });
        } catch (const winrt::hresult_error &) {
            // No radios to ask after on this system: both switches are off.
            adopt({});
        }
    }

    void adopt(std::vector<radios::Radio> found) {
        radio_changed_.clear();
        radios_ = std::move(found);
        const std::function<void()> changed = bringer(&Impl::tell);
        for (const radios::Radio &radio : radios_) {
            try {
                radio_changed_.push_back(
                    radio.StateChanged(winrt::auto_revoke, [changed](radios::Radio const &, IInspectable const &) { changed(); }));
            } catch (const winrt::hresult_error &) {
                // A radio that went as it was found: its state is read as it is, once.
            }
        }
        radios_known_ = true;
        tell();
    }

    [[nodiscard]] bool on(radios::RadioKind kind) const {
        for (const radios::Radio &radio : radios_) {
            try {
                if (radio.Kind() == kind && radio.State() == radios::RadioState::On) return true;
            } catch (const winrt::hresult_error &) {
                // Gone since it was found.
            }
        }
        return false;
    }

    /// Every switch, told once the radios have been found and then whenever
    /// what would be told differs from what was.
    void tell() {
        if (!radios_known_) return;
        MigoSystemSettingFlags flags = MIGO_SYSTEM_SETTING_FLAG_NONE;
        if (on(radios::RadioKind::WiFi)) flags |= MIGO_SYSTEM_SETTING_FLAG_WIFI_ENABLED;
        if (on(radios::RadioKind::Bluetooth)) flags |= MIGO_SYSTEM_SETTING_FLAG_BLUETOOTH_ENABLED;
        if (location_enabled_) flags |= MIGO_SYSTEM_SETTING_FLAG_LOCATION_ENABLED;
        if (told_.has_value() && *told_ == flags) return;
        told_ = flags;
        report_(flags);
    }

    Report report_;
    std::shared_ptr<Relay> relay_;
    std::shared_ptr<bool> alive_ = std::make_shared<bool>(true);

    access::AppCapability location_{nullptr};
    access::AppCapability::AccessChanged_revoker location_changed_;
    bool location_enabled_ = false;

    enumeration::DeviceWatcher devices_{nullptr};
    enumeration::DeviceWatcher::EnumerationCompleted_revoker devices_enumerated_;
    enumeration::DeviceWatcher::Added_revoker device_added_;
    enumeration::DeviceWatcher::Removed_revoker device_removed_;
    bool devices_settled_ = false;

    std::vector<radios::Radio> radios_;
    std::vector<radios::Radio::StateChanged_revoker> radio_changed_;
    bool radios_known_ = false;

    std::optional<MigoSystemSettingFlags> told_;
};

SystemSwitches::SystemSwitches(Report report, Post post) : impl_(std::make_unique<Impl>(std::move(report), std::move(post))) {}

SystemSwitches::~SystemSwitches() = default;

}  // namespace migo::windows_host
