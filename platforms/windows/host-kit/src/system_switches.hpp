#ifndef MIGO_WINDOWS_HOST_KIT_SYSTEM_SWITCHES_HPP_
#define MIGO_WINDOWS_HOST_KIT_SYSTEM_SWITCHES_HPP_

// Internal to the Host Kit, not installed: the system's switches, as Windows
// says they stand.

#include <migo/migo.h>

#include <functional>
#include <memory>

namespace migo::windows_host {

/// The switches getSystemSetting reports -- Wi-Fi, Bluetooth and the location
/// service -- as the system has them, told at once and each time one changes:
///
/// - Wi-Fi and Bluetooth: the machine's radios (Windows.Devices.Radios). A
///   switch is on where a radio of its kind is on; a PC with no such radio, or
///   with it off in Settings or by the aeroplane mode, reports it off. Radios
///   that come and go -- a dongle plugged in -- are looked for again.
/// - The location service: the system's own switch, read as what Windows says
///   of an App's access to location (the capability's access status): off
///   where the system denies it to every App, on otherwise -- whether this
///   App may use it is the privacy settings' answer when content asks, not
///   this switch. A Windows too old to say (before 10, version 2004) reports
///   it off, as an unreported switch reads.
///
/// Nothing here asks the person anything: no consent prompt is raised.
///
/// `report` runs on the thread that made this -- the GUI thread -- with every
/// switch at once (MIGO_SYSTEM_SETTING_FLAG_*); `post` brings the system's
/// news to that thread. What arrives after this object is gone does nothing.
/// GUI thread only.
class SystemSwitches final {
public:
    using Post = std::function<void(std::function<void()>)>;
    using Report = std::function<void(MigoSystemSettingFlags)>;

    SystemSwitches(Report report, Post post);
    ~SystemSwitches();

    SystemSwitches(const SystemSwitches &) = delete;
    SystemSwitches &operator=(const SystemSwitches &) = delete;

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace migo::windows_host

#endif  // MIGO_WINDOWS_HOST_KIT_SYSTEM_SWITCHES_HPP_
