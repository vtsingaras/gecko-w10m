#include "CrashProbe.h"

#include <windows.h>

namespace gecko_w10m::engine {

// The development CrashProbe decodes Thumb instructions and installs hooks.
// Packages use the existing application log and the OS crash reporting path.
void InstallProcessProbes(const std::wstring&) {}
void InstallEngineProbes() {}
void StartLastLocationSampler(void* thread) { ::CloseHandle(thread); }
void StartHeartbeat() {}
void NoteUiFrame() {}
void MakeSecondD3DDevice() {}
void SetProbeSurfaceSize(int, int) {}
void LogMemoryMap() {}

}  // namespace gecko_w10m::engine\n