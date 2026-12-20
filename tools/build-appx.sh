#!/bin/bash
# Build the native Gecko UWP package for stock Mobile or the LTSC hybrid.
#
# The shell is a code-only C++/WinRT XAML app, compiled with MSVC cl.exe: clang
# implements no SEH on 32-bit ARM Windows and C++/WinRT needs C++ exceptions.
# The package carries the ported Gecko binaries from the browser objdir.
#
# MSBuild's appx signing step fails here with APPX0107, so the package is built
# with makeappx and signed separately with signtool.
#
# Every path handed to a Windows tool goes through cygpath: msys2 rewrites
# Unix-looking arguments, and MSYS2_ARG_CONV_EXCL only stops it mangling
# switches, not paths.
set -eo pipefail

source "$(dirname "$0")/env.sh" || exit 1
# This script needs nothing from MozillaBuild, and its msys tools must be the
# ones of the shell running it: env.sh puts MozillaBuild's first, and with
# MSYS2_ARG_CONV_EXCL set below, MozillaBuild's rm, started from Git Bash, does
# not understand /c/... paths -- and rm -f then deletes nothing and says
# nothing.
PATH="/usr/bin:$PATH"
ROOT="$GECKO_W10M_ROOT"
APP="$ROOT/app/GeckoW10m"
# The packaged tree (mach package): two omni.ja archives instead of eight
# thousand loose files, and a preload list ordered by startup use. The raw
# dist/bin is the fallback when it has not been made.
if [ -z "$GECKO_W10M_DIST" ] && [ -f "$GECKO_W10M_OBJ/dist/firefox/omni.ja" ]; then
  GECKO_W10M_DIST="$GECKO_W10M_OBJ/dist/firefox"
fi
DIST="${GECKO_W10M_DIST:-$GECKO_W10M_OBJ/dist/bin}"
# The object directory, for the linker maps the binary patches below need.
# It used to be derived from DIST by stripping /dist/bin, which the packaged
# tree does not end in -- and the thunk patch then silently found no map.
OBJ="$GECKO_W10M_OBJ"
ARCH="$GECKO_W10M_ARCH"
OUT="$ROOT/app/GeckoW10m/AppPackages/$ARCH"

VS="$GECKO_W10M_VC"
SDK="$GECKO_W10M_SDK"
SDKV="$GECKO_W10M_SDK_VERSION"
CL="$VS/bin/Hostx64/$ARCH/cl.exe"
LLVM="$(cygpath -u "$GECKO_W10M_LLVM")"
BIN="$SDK/bin/$SDKV/x64"

export INCLUDE="$VS/include;$SDK/Include/$SDKV/ucrt;$SDK/Include/$SDKV/shared;$SDK/Include/$SDKV/um;$SDK/Include/$SDKV/winrt;$SDK/Include/$SDKV/cppwinrt"
# The umbrella library decides which api-set DLLs the shell imports, and an
# api-set that a newer SDK maps a function to may not exist on an older
# phone: the loader then refuses the whole executable before a line of ours
# runs. Headers stay at the newest SDK (cppwinrt lives only there); the
# libraries can be pinned to the oldest OS the package should start on.
SDKV_LIB="$GECKO_W10M_SDK_LIB"
export LIB="$VS/lib/$ARCH/store;$VS/lib/$ARCH;$SDK/Lib/$SDKV_LIB/ucrt/$ARCH;$SDK/Lib/$SDKV_LIB/um/$ARCH"
echo "    shell links against SDK $SDKV_LIB libraries"
export PATH="$VS/bin/Hostx64/x64:$PATH"
export MSYS2_ARG_CONV_EXCL="*"

# The version is UniWeb's own, not the engine's: the first three fields come
# from app/GeckoW10m/version.txt (set by hand: "1.0.0"), and say nothing about
# which Firefox the package carries -- the user agent and about:support do.
#
# The fourth field depends on what the package is for:
#  - a development or sideload build gets the build number, which goes up on
#    every build, is never reset and never reused. That is what makes "shell
#    starting, version ..." in a device log name one package, and what makes
#    installing over the previous one always work -- Windows accepts only a
#    strictly higher version.
#  - a Store upload (GECKO_W10M_STORE_UPLOAD=1) gets 0, which the Store
#    requires, and leaves the build number alone.
#  - GECKO_W10M_VERSION, four numbers, overrides both.
mkdir -p "$OUT"
COUNTER="$OUT/build-number.txt"
[ -f "$COUNTER" ] || echo 0 > "$COUNTER"
BASE="$(tr -d ' \r\n' < "$APP/version.txt")"
if ! [[ "$BASE" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "app/GeckoW10m/version.txt must be three numbers (1.0.0), not '$BASE'" >&2
  exit 1
fi
if [ -n "${GECKO_W10M_VERSION:-}" ]; then
  if ! [[ "$GECKO_W10M_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "GECKO_W10M_VERSION must be four numbers, not '$GECKO_W10M_VERSION'" >&2
    exit 1
  fi
  VERSION="$GECKO_W10M_VERSION"
  BUILD="${VERSION##*.}"
elif [ "${GECKO_W10M_STORE_UPLOAD:-}" = 1 ]; then
  BUILD=0
  VERSION="$BASE.0"
else
  BUILD="$(( $(tr -cd '0-9' < "$COUNTER") + 1 ))"
  echo "$BUILD" > "$COUNTER"
  VERSION="$BASE.$BUILD"
fi
echo "=== version $VERSION (build $BUILD) ==="
FLAVOUR="${GECKO_W10M_FLAVOUR:-store}"
if [ "$FLAVOUR" != store ]; then
  echo "This build targets Mobile 15254 or LTSC 19044 using native UWP APIs." >&2
  exit 1
fi
PKG="$OUT/UniWeb_${VERSION}_${ARCH}.appx"
VCLIBS="${GECKO_W10M_VCLIBS:-C:/Program Files (x86)/Microsoft SDKs/Windows Kits/10/ExtensionSDKs/Microsoft.VCLibs/14.0/Appx/Retail/${ARCH^^}/Microsoft.VCLibs.$ARCH.14.00.appx}"
for required in "$DIST/xul.dll" "$DIST/mozglue.dll" "$DIST/omni.ja" "$VCLIBS"; do
  [ -f "$required" ] || { echo "Missing input: $required" >&2; exit 1; }
done
STAGE="$(mktemp -d "$OUT/stage.XXXXXX")"
mkdir -p "$OUT/obj"
"$BIN/signtool.exe" verify /pa "$(cygpath -w "$VCLIBS")"
cd "$APP"

STAGE_W="$(cygpath -w "$STAGE")"
OBJDIR_W="$(cygpath -w "$OUT/obj")"

echo "=== compile the shell (cl.exe, ARM, C++/WinRT) ==="
SRCS="pch.cpp App.cpp MainPage.cpp client/BrowserPreferences.cpp client/CaptureConsent.cpp client/ClipboardBridge.cpp client/DrmBridge.cpp client/EngineView.cpp client/FileBridge.cpp client/Log.cpp client/SearchEngines.cpp client/StoreBridge.cpp client/TabManager.cpp engine/PackageDiagnostics.cpp engine/OverlayProbe.cpp engine/GeckoEngine.cpp engine/GeckoRuntimeHost.cpp engine/gecko_capi_stub.cpp"
OBJS=()
for s in $SRCS; do
  name="$(echo "$s" | tr '/' '_' | sed 's/\.cpp$/.obj/')"
  "$CL" /nologo /c "$(cygpath -w "$APP/$s")" "/Fo:$OBJDIR_W\\$name" \
        /std:c++20 /MD /EHsc /GR- /O2 /utf-8 \
        /DGECKO_W10M_USE_ENGINE_STUB /DGECKO_W10M_NO_JIT "/D$GECKO_W10M_CPU_DEFINE" /DWIN32 /D_WIN32 /DNOMINMAX \
        /DUNICODE /D_UNICODE /DWINAPI_FAMILY=WINAPI_FAMILY_APP \
        "/I$(cygpath -w "$APP")" "/I$(cygpath -w "$SDK/Include/$SDKV/cppwinrt")"
  OBJS+=("$OBJDIR_W\\$name")
done

echo "=== compile the Gecko bootstrap (clang-cl, ARM) ==="
# This one translation unit includes Gecko headers, and that decides its
# compiler. mfbt uses clang builtins cl.exe does not have (__builtin_unreachable
# among them), so it must be clang-cl -- and clang emits no C++ exception
# handling at all on 32-bit ARM Windows, so exceptions must be off. Gecko is
# built without them anyway. The rest of the shell is the mirror image: cl.exe
# with exceptions on, because C++/WinRT requires both. The two halves meet at a
# plain C boundary in gecko_bootstrap.h.
#
# gecko_w10m_arm_intrin.h fills in the MSVC ARM intrinsics the STL calls and clang
# does not provide; the engine build force-includes it for the same reason.
BOOTSTRAP_ARCH_FLAGS=()
if [ "$ARCH" = arm ]; then BOOTSTRAP_ARCH_FLAGS+=(-FIgecko_w10m_arm_intrin.h); fi
"$LLVM/clang-cl.exe" --target="$GECKO_W10M_CLANG_TARGET" /nologo /c \
  "$(cygpath -w "$APP/engine/gecko_bootstrap.cpp")" \
  "/Fo:$OBJDIR_W\\engine_gecko_bootstrap.obj" \
  /std:c++20 /MD /EHs-c- /GR- /O2 /utf-8 "${BOOTSTRAP_ARCH_FLAGS[@]}" \
  /DWIN32 /D_WIN32 /DNOMINMAX /DUNICODE /D_UNICODE \
  /DWINAPI_FAMILY=WINAPI_FAMILY_DESKTOP_APP /DXP_WIN /DGECKO_W10M=1 \
  "/I$(cygpath -w "$DIST/../include")" \
  "/I$(cygpath -w "$ROOT/engine/firefox/toolkit/components/startup")"
OBJS+=("$OBJDIR_W\\engine_gecko_bootstrap.obj")

echo "=== compat stubs ==="
# Windows 10 Mobile does not carry every desktop module xul.dll imports, and a
# single missing one stops the whole engine from loading. Each stub here stands
# in for one such module; see the source for what it replaces and why failing
# is the right answer. They are linked /NODEFAULTLIB against kernel32 alone so
# a stub never drags in a runtime of its own.
mobile_stubs=()
if [ "$ARCH" = arm ]; then mobile_stubs+=(ktmw32); fi
for stub in "${mobile_stubs[@]}"; do
  "$CL" /nologo /c "$(cygpath -w "$APP/compat/$stub.c")" \
        "/Fo:$OBJDIR_W\\$stub.obj" /O2 /MT /GS- \
        "/D$GECKO_W10M_CPU_DEFINE" /DWIN32 /D_WIN32 /DWINAPI_FAMILY=WINAPI_FAMILY_DESKTOP_APP
  "$LLVM/lld-link.exe" "$OBJDIR_W\\$stub.obj" /DLL /APPCONTAINER \
    /MACHINE:$ARCH /NODEFAULTLIB /ENTRY:DllMain \
    "/DEF:$(cygpath -w "$APP/compat/$stub.def")" \
    "/OUT:$STAGE_W\\$stub.dll" \
    kernel32.lib
  echo "    $stub.dll ($(stat -c%s "$STAGE/$stub.dll") bytes)"
done

echo "=== link Gecko.exe ==="
# mozglue.lib supplies moz_xmalloc and the rest of Gecko's allocator, which the
# bootstrap unit reaches through the mfbt headers. mozglue.dll already ships in
# the package, so this adds an import and no new payload.
"$LLVM/lld-link.exe" "${OBJS[@]}" "/OUT:$STAGE_W\\Gecko.exe" /APPCONTAINER \
  /SUBSYSTEM:WINDOWS,10.0 /ENTRY:wWinMainCRTStartup /MACHINE:$ARCH \
  "/MAP:$OBJDIR_W\\Gecko.map" \
  "/LIBPATH:$(cygpath -w "$DIST/../lib")" mozglue.lib \
  WindowsApp.lib OneCoreUap.lib   /DELAYLOAD:oleaut32.dll /DELAYLOAD:mozglue.dll delayimp.lib
# mozglue.dll delay-loaded as well: it was the shell's only remaining static
# import, and with it gone the executable starts with nothing but system
# DLLs -- so a launch that still dies before the first log line dies in the
# executable, the CRT or XAML, and one that reaches the log and dies at the
# first allocator call dies in mozglue's own dependencies.
# oleaut32.dll is the one static import of the shell that is neither ours nor
# OneCore: C++/WinRT reaches SysAllocString/SysFreeString/SysStringLen and
# Get/SetErrorInfo through it, on error paths only. A phone whose OS does
# not carry oleaut32 refuses the whole executable before wWinMain -- which is
# what a Lumia 650 does on 1511 and 1607 while the Elite X3 on 1709 runs.
# Delay-loaded, it is resolved on first use, not at launch.
# OneCoreUap.lib after WindowsApp.lib: the 1607 SDK's WindowsApp.lib lacks
# SetErrorInfo/GetErrorInfo, which C++/WinRT's hresult_error needs; the
# OneCore umbrella of the same SDK has them. WindowsApp.lib still resolves
# first, so nothing else changes.
echo "    $(stat -c%s "$STAGE/Gecko.exe") bytes"

echo "=== stage the package ==="
publisher="${GECKO_W10M_PUBLISHER:-CN=UniWeb Lumia Lab}"
python "$(cygpath -w "$ROOT/tools/stage-manifest.py")" \
  "$(cygpath -w "$APP/Package.appxmanifest")" "$(cygpath -w "$STAGE/AppxManifest.xml")" \
  "$(cygpath -w "$VCLIBS")" "$ARCH" "$VERSION" "$publisher"
mkdir -p "$STAGE/Assets"
cp "$APP/Assets/"*.png "$STAGE/Assets/"
# The ported engine.
if [ -d "$DIST" ]; then
  # Without the desktop .exes and the toast COM server (see the check before
  # pack): never copying them avoids racing the antivirus on deletion.
  # Gecko.exe is linked into the stage above, not taken from dist.
  (cd "$DIST" && tar cf - --exclude='*.exe' --exclude='./notificationserver.dll' --exclude='[Mm][Ss][Vv][Cc][Pp]140*.dll' --exclude='[Vv][Cc][Rr][Uu][Nn][Tt][Ii][Mm][Ee]140*.dll' .) | (cd "$STAGE" && tar xf -)
  tar_status=("${PIPESTATUS[@]}")
  [ "${tar_status[0]}" -eq 0 ] && [ "${tar_status[1]}" -eq 0 ] || { echo "staging dist failed" >&2; exit 1; }
  # UniWeb branding over the engine's Nightly names and Firefox logos, in
  # the staged omni.ja copies only (the obj dir keeps Mozilla's).
  python "$(cygpath -w "$ROOT/tools/rebrand-omni.py")" "$(cygpath -w "$STAGE")" | sed 's/^/    /'
  [ "${PIPESTATUS[0]}" -eq 0 ] || { echo "rebrand-omni.py failed" >&2; exit 1; }
  # mobile-config-firefox: autoconfig at the root (the GRE directory, where
  # general.config.filename is looked for), modules and themes beside it,
  # policies in the app's distribution directory.
  MCF="$ROOT/vendor/mobile-config-firefox"
  if [ -d "$MCF" ]; then
    cp "$MCF/mobile-config-autoconfig.js" "$STAGE/mobile-config-autoconfig.js"
    mkdir -p "$STAGE/mobile-config-firefox" "$STAGE/browser/distribution"
    cp -r "$MCF/modules/." "$STAGE/mobile-config-firefox/"
    mkdir -p "$STAGE/mobile-config-firefox/themes"
    cp -r "$MCF/themes/." "$STAGE/mobile-config-firefox/themes/"
    cp "$MCF/policies.json" "$STAGE/browser/distribution/policies.json"
    echo "    mobile-config-firefox staged"
  fi
  echo "    engine payload from $DIST"
  # resource:/// and chrome://browser/ resolve against the directory holding
  # the application.ini that XRE_main is given, and for a browser build that
  # directory is browser/. The packaged tree has no application.ini there --
  # firefox.exe never needs one, it passes static app data instead -- so put
  # the root copy in place for the shell to point at.
  if [ -f "$STAGE/application.ini" ] && [ -d "$STAGE/browser" ]; then
    cp "$STAGE/application.ini" "$STAGE/browser/application.ini"
    echo "    application.ini staged into browser/ as the app directory"
  fi
  # Application default preferences for this port. The only one that matters
  # so far decides whether anything can be seen at all: the hardware
  # compositors present to a surface, and a headless widget has none, so the
  # software one -- which paints into a buffer the shell reads back -- is the
  # only one that reaches the screen here.
  # In the packaged tree the defaults live inside browser/omni.ja; the loose
  # directory is still read, and is ours to fill.
  mkdir -p "$STAGE/browser/defaults/preferences"
  if [ -d "$STAGE/browser/defaults/preferences" ]; then
    # THE NAME MATTERS. Gecko sorts this directory REVERSE-alphabetically and
    # applies the files in that order, so the alphabetically FIRST name is
    # applied LAST and wins (modules/libpref/Preferences.cpp,
    # pref_CompareFileNames). As "gecko_w10m.js" this file was applied before
    # firefox.js, which then quietly put its own defaults back: the home page,
    # the start page, first-run behaviour, resume-from-crash and
    # close-window-with-last-tab were all set here and none of them counted.
    # A leading "00-" puts this last in the queue and first in authority.
    cat > "$STAGE/browser/defaults/preferences/00-gecko.js" <<PREFS
// Gecko, Windows 10 Mobile. See tools/build-appx.sh.
// Back on. The control experiment answered: with the GPU path switched off
// entirely the window was still hidden, so nothing about the swap chain hides
// it -- but the software build died of its own separate fault on the way, in
// CompositorD3D11::Initialize, which is the line below.
// Software WebRender, hardware compositing left on. This is the one
// configuration that has never run to first paint: the earlier software
// control died in CompositorD3D11 before it got there, and that path is now
// closed by the pref below. The window is hidden at first paint with no
// panel, no swap chain and no GPU frame -- and the one thing every dying run
// has that every living run lacked is ANGLE and EGL coming up. With this true
// they never do: RenderCompositor::Create takes the software branch and
// falls through to RenderCompositorSWGL, while gfxConfig still says hardware
// compositing is on and the D3D11 device is still made. If the window lives,
// the hider is inside ANGLE's initialisation and the hardware path has one
// file to fix. If it is hidden anyway, it is the gfx configuration itself.
pref("gfx.webrender.software", false);

// Software WebRender composited by D3D11, for phones whose GPU stops at
// feature level 9_3 (Lumia 550/650/950): hardware WebRender needs GLES3 and
// ANGLE there offers only GLES2, so the tiles are drawn on the CPU -- but they
// are put together and presented on the GPU, into the same XAML
// SwapChainPanel ANGLE uses on the bigger phones, instead of being copied out
// through main memory into an Image every frame.
//
// This was false because CompositorD3D11::Initialize reached through the
// widget for an HWND the headless widget does not have and read 0x1c out of
// a null pointer. It no longer asks: with no HWND it makes a composition swap
// chain and hands it to the panel (gfx/layers/d3d11/GeckoW10mPanelSwapChain.cpp).
// Phones that run hardware WebRender never reach it; if it cannot start, the
// software branch falls through to RenderCompositorSWGL as before.
pref("gfx.webrender.software.d3d11", true);
// ...and the pixels of that software WebRender shaded on the GPU as well.
// SWGL keeps running WebRender's vertex shaders on the CPU -- a 9_3 GPU has
// no vertex texture fetch, which is why hardware WebRender cannot run there
// -- but the quads go to the compositor's Direct3D 11 device, which shades
// them straight into the compositor's tiles with pixel shaders built for
// ps_4_0_level_9_3 (gfx/wr/swgl/src/gpu_d3d11.h). Programs and blend modes
// that do not fit stay on the CPU; text is greyscale-antialiased, since
// subpixel text needs dual-source blending.
pref("gfx.webrender.software.d3d11.gpu-shading", true);
// The pixel shader probe for GPU shading: some seconds after the first
// GPU-shaded frame, at idle, the 9_3 pixel shaders no draw has needed yet are
// created between frames, so a program's first draw no longer creates its
// shader inside a frame (gfx/webrender_bindings/RenderCompositorD3D11SWGL.cpp).
// These are the defaults. warmup 0 turns the probe off for an A/B run; 1 only
// tests the shaders and releases what the device accepts.
// pref("gfx.webrender.software.d3d11.gpu-shading.warmup", 2);
// pref("gfx.webrender.software.d3d11.gpu-shading.warmup-delay-ms", 4000);
// Closing the last tab opens a fresh one instead of quitting the browser: on a
// phone a quit is a black screen and a relaunch, not something anyone asked for.
pref("browser.tabs.closeWindowWithLastTab", false);
// The Library (downloads, history, bookmarks) in tabs, not in a window of its
// own: the shell shows only the browser window, and another window took every
// tap while staying out of sight (browser-commands.js, browser-places.js).
pref("gecko.places.inTab", true);
// Calls (Discord, WhatsApp Web). The sharing indicator is a second,
// always-on-top dialog window; an open dialog takes every tap here, so while
// the microphone was live nothing under it could be touched
// (browser/modules/webrtcUI.sys.mjs).
pref("gecko.webrtc.globalIndicator.disabled", true);
// A call's sound as media, on the loudspeaker: voice routing opens it on the
// communications endpoint, which a phone may send to the earpiece.
pref("media.cubeb.output_voice_routing", false);
pref("media.peerconnection.enabled", true);
pref("media.navigator.enabled", true);
// WebAssembly: on by default, said here so it stays so.
pref("javascript.options.wasm", true);
// Every window a page opens is a tab, the sized ones included: sign-in windows
// (Google, VK and the like) call window.open with a width and a height, and
// Firefox makes those a window of their own -- which this port never shows, so
// the sign-in did nothing. As a tab it is selected at once, keeps its opener
// (the result gets back to the site), and window.close() returns to the tab
// that opened it.
pref("browser.link.open_newwindow", 3);
pref("browser.link.open_newwindow.restriction", 0);

// The start page. A default, so Settings > Home can change it and the change
// sticks in the profile.
pref("browser.startup.homepage", "https://google.com");

// UniWeb's own version (app/GeckoW10m/version.txt), which Settings > About
// and the About dialog show; the Gecko engine's version is shown beside it.
pref("gecko.port.version", "$VERSION");
// Settings > About > Verbose logs for debugging. Off: the shell writes what a
// crash needs and Gecko's own logging stays off. The shell reads the user's
// choice out of prefs.js at launch, so it takes effect after a restart.
pref("gecko.debug.verbose_logs", false);
// 0: the first tab is blank. Every launch used to begin with google.com,
// and on a network where it does not answer the handshake sat in front of the
// whole startup with the browser deaf to taps until it gave up. The home
// button still goes to the home page above; startup just does not wait for
// the network. (1 to start on the home page again.)
pref("browser.startup.page", 0);
// Firefox's automatic Safe Mode is off. It counts a launch that ends in its
// first minute as a startup crash -- here a kill during a slow start, or the
// phone ending a suspended app, counts -- and after three it quits so as to
// restart in Safe Mode. An app on the phone cannot start itself again, so the
// quit was all that happened, at every launch, until six hours passed without
// one: the browser seemed to hang on start as if its profile were broken.
pref("toolkit.startup.max_resumed_crashes", -1);
// On a brand new profile Firefox skips the home page on purpose, because it
// normally shows its onboarding tour instead -- and that is off here, so the
// first launch after installing landed on about:blank. Do not skip it.
pref("browser.startup.firstrunSkipsHomepage", false);

// No gamepads on a phone, and looking for them is not free: the raw input
// calls the service uses are absent from this device's USER32, so it ended up
// allocating an array for an uninitialised device count and aborting the
// browser. Fixed in the stub as well; this switches off a service that has
// nothing to do here anyway.
pref("dom.gamepad.enabled", false);
pref("dom.gamepad.extensions.enabled", false);
pref("dom.gamepad.haptic_feedback.enabled", false);

// A phone suspends an app and then kills it, which Firefox cannot tell from a
// crash -- so it restored the previous session on every launch and the start
// page above was never reached. Start fresh instead. To keep tabs across a
// suspend instead of seeing the start page, set this back to true and
// browser.startup.page to 3.
pref("browser.sessionstore.resume_from_crash", false);

// Nothing else opens a tab of its own on a first run: no privacy-notice tab
// (that is the second tab that used to appear), no onboarding, no what's-new
// page after an update.
pref("datareporting.policy.firstRunURL", "");
pref("startup.homepage_welcome_url", "");
pref("startup.homepage_welcome_url.additional", "");
pref("startup.homepage_override_url", "");
pref("browser.aboutwelcome.enabled", false);
pref("browser.startup.upgradeDialog.enabled", false);

// No Firefox promotions. The app menu opened on a "Make Nightly your primary
// browser" card: ASRouter's MENU_MESSAGE_DEFAULT_CTA, which comes from the
// local onboarding provider, so that provider is switched off here along with
// the remote ones (CFR, experiments, message groups). The default-browser
// check and its notification bar go too; the phone has no default browser to
// set. Sync can't sign in from here, and its menu rows went only on phones
// with 1.5 GB or less (mobile-config-autoconfig.js), so it is off for all.
pref("browser.shell.checkDefaultBrowser", false);
pref("browser.shell.skipDefaultBrowserCheckOnFirstRun", true);
pref("browser.shell.didSkipDefaultBrowserCheckOnFirstRun", true);
pref("browser.shell.defaultBrowserCheckCount", 99);
pref("browser.defaultbrowser.notificationbar", false);
pref("browser.newtabpage.activity-stream.asrouter.providers.onboarding", "{\"id\":\"onboarding\",\"type\":\"local\",\"localProvider\":\"OnboardingMessageProvider\",\"enabled\":false,\"exclude\":[]}");
pref("browser.newtabpage.activity-stream.asrouter.providers.cfr", "{\"id\":\"cfr\",\"enabled\":false,\"type\":\"remote-settings\",\"collection\":\"cfr\",\"updateCycleInMs\":3600000}");
pref("browser.newtabpage.activity-stream.asrouter.providers.messaging-experiments", "{\"id\":\"messaging-experiments\",\"enabled\":false,\"type\":\"remote-experiments\",\"updateCycleInMs\":3600000}");
pref("browser.newtabpage.activity-stream.asrouter.providers.message-groups", "{\"id\":\"message-groups\",\"enabled\":false,\"type\":\"remote-settings\",\"collection\":\"message-groups\",\"updateCycleInMs\":3600000}");
pref("browser.newtabpage.activity-stream.asrouter.userprefs.cfr.features", false);
pref("browser.newtabpage.activity-stream.asrouter.userprefs.cfr.addons", false);
pref("messaging-system.askForFeedback", false);
pref("identity.fxaccounts.enabled", false);

// Settings: no "More from Mozilla" page (Mozilla's other products). The rest
// of Settings' Mozilla services are hidden in the theme (w10m-touch.css), and
// the Nightly name, Firefox logo and nightly.mozilla.org links are replaced
// in omni.ja by tools/rebrand-omni.py.
pref("browser.preferences.moreFromMozilla", false);

// No underlined access-key letters (the G of Google, the B of Bing) in menus and popups: they
// are a cue for a desktop keyboard's Alt key. toolkit/content/widgets/text.js
// underlines them only while this is non-zero, and 0 also stops Alt from
// opening the menu bar, which a phone does not have.
pref("ui.key.menuAccessKey", 0);
// Memory. The engine's defaults are a desktop's; these are the values Firefox
// for Android ships for phones of this class, where the cache sizes below
// were sized for a machine with a swap file. The phone gives an app a fixed
// ceiling and ends it past that.
//
// Decoded images kept around: 128 MB, not two gigabytes.
pref("image.mem.surfacecache.max_size_kb", 131072);
// Pages kept alive for back/forward: two, not a count worked out from the
// RAM present. Each one is a whole document held in memory.
pref("browser.sessionhistory.max_total_viewers", 2);
// The in-memory network cache: 16 MB, not sized from the RAM present.
pref("browser.cache.memory.capacity", 16384);
// The JS nursery: 16 MB, not 64.
pref("javascript.options.mem.nursery.max_kb", 16384);
// How far the JS heap may grow between collections on a phone with more than
// 1.5 GB, where the engine's desktop sizes let a heap triple while a page
// allocates hard and it is the address space that pays (the autoconfig,
// gecko_gc_economy). 0: the engine's own sizes. 1: less growth for a heap
// that keeps more than 40 MB. 2: that, and twice instead of three times for a
// smaller one. 3: the collector settings of the small phones, to see what
// they cost. The autoconfig reads it once per launch, so a change takes a
// restart; phones with 1.5 GB or less have their own table and ignore it.
pref("gecko.gc.economy", 1);
// The line "gecko: gc (...)" in the note log once a minute: what collection
// cost in that minute, so that two runs can be compared. Read once per launch
// too.
pref("gecko.gc.note", true);
// Video a page has handed to Media Source Extensions -- every HLS and DASH
// player, rutube's included -- is kept until a source buffer holds 150 MB of
// it, and 20 MB of audio beside that. On a 390 MB ceiling that is the whole
// app: the Lumia 650 was ended on rutube.ru at 475 MB with the heap doubling
// in the last minute. 24 MB of video is still half a minute of 720p ahead of
// the playhead; the player simply asks for the next segment sooner.
pref("media.mediasource.eviction_threshold.video", 25165824);
pref("media.mediasource.eviction_threshold.audio", 4194304);
// The in-memory media cache for plain <video src>: 4 MB per stream instead of
// 8, and all of them together no more than 24 MB.
pref("media.memory_cache_max_size", 4096);
pref("media.memory_caches_combined_limit_kb", 24576);
// Does nothing on this port as it stands: Firefox unloads a background tab
// only when the tab runs in a process of its own, and here they all share
// one; and the watcher that would ask for it is not started
// (xpcom/base/AvailableMemoryWatcherWin.cpp). The phone's limit on the app
// reaches the engine through gecko_w10m_memory_pressure and unloads nothing.
pref("browser.tabs.unloadOnLowMemory", true);
// While memory stays critical (the phone at High or over its limit) the
// engine is told again every thirty seconds: a fresh low-memory and another
// shrinking GC when that is cheap and pays for itself, the cache purge of
// low-memory-ongoing otherwise. And the address space is watched: when its
// largest free piece falls under 96 MB the engine is put under pressure for
// a short while -- one collection, the caches dropped -- and again only once
// the piece has been back above 144 MB
// (widget/headless/GeckoW10mMemoryPressure.cpp). These are the defaults;
// 0 turns either off.
// pref("memory.gecko-w10m.pressure-rearm-ms", 30000);
// pref("memory.gecko-w10m.address-space.low-mb", 96);
// Connection pool sized as on Android.
pref("network.http.max-connections", 128);
// Twenty seconds before a script is called slow, as on Android: the CPU is a
// phone's, and the dialog offering to stop it cannot be answered here yet.
pref("dom.max_script_run_time", 20);
// CSS error reporting is work done for a console nobody opens.
pref("layout.css.report_errors", false);
// The session file every ten seconds rather than fifteen: it is what survives
// the app being ended, which is how every session ends here.
pref("browser.sessionstore.interval", 10000);

// Local ML models -- translation, alt text, the chat sidebar -- are not
// something this phone will run, and the inference runtime is not shipped.
pref("browser.ml.enable", false);
pref("browser.ml.chat.enabled", false);
pref("browser.ml.linkPreview.enabled", false);
// And every other AI feature, the way Firefox's own AI controls block them:
// "Block AI enhancements" for all of them (browser.ai.control.default), each
// feature's control blocked, and the prefs behind them off -- what the
// AIControls enterprise policy writes. Translations is one of the blocked
// features (it runs a downloaded model); nothing here downloads a model or
// runs inference. The AI controls pane is hidden in Settings
// (w10m-touch.css).
pref("browser.ai.control.default", "blocked");
pref("browser.ai.control.translations", "blocked");
pref("browser.ai.control.pdfjsAltText", "blocked");
pref("browser.ai.control.smartTabGroups", "blocked");
pref("browser.ai.control.linkPreviewKeyPoints", "blocked");
pref("browser.ai.control.sidebarChatbot", "blocked");
pref("browser.ai.control.smartWindow", "blocked");
pref("browser.ml.chat.page", false);
pref("browser.ml.chat.sidebar", false);
pref("browser.ml.pageAssist.enabled", false);
pref("browser.ml.linkPreview.optin", false);
pref("browser.translations.enable", false);
pref("browser.translations.automaticallyPopup", false);
pref("browser.translations.select.enable", false);
pref("pdfjs.enableAltText", false);
pref("browser.tabs.groups.smart.enabled", false);
pref("browser.tabs.groups.smart.userEnabled", false);
pref("browser.smartwindow.enabled", false);
pref("extensions.ml.enabled", false);
pref("browser.urlbar.quicksuggest.mlEnabled", false);
pref("places.semanticHistory.featureGate", false);
pref("browser.search.visualSearch.featureGate", false);
// No "AI controls" category: with this false the pane's visible() is false and
// setting-pane removes both the pane and its nav button, so Settings search
// cannot find it either (preferences.js, setting-pane.mjs handleVisibility).
pref("browser.preferences.aiControls", false);
// The DevTools client is not built (MOZ_DEVTOOLS=server in the mozconfig).
// The policy pref is what every entry point checks -- the context menu's
// Inspect, the urlbar's inspector and colour-picker actions, session restore,
// DevToolsShim -- so locked on, nothing reaches for the missing client.
pref("devtools.policy.disabled", true, locked);
// Settings no longer focuses its search box on load (findInPage.js): on a
// phone that raised the keyboard over the category list every time.
pref("browser.preferences.search.focusOnLoad", false);
// Quarter-size shared texture-cache pages: 4 MB each instead of 16. See the
// pref's entry in StaticPrefList.yaml.
pref("gfx.webrender.texture-cache.small", true);

// The intermediate-certificate preload and CRLite revocation filters: a
// 15 MB store loaded at every start (explicit/cert-storage/storage) and
// refreshed from Remote Settings, which this build does not reach anyway.
// Certificates are still verified; the chain is fetched from the site (AIA)
// and revocation falls back to OCSP as it did before CRLite.
pref("security.remote_settings.intermediates.enabled", false);
pref("security.remote_settings.crlite_filters.enabled", false);
pref("security.pki.crlite_mode", 0);
// Breach alerts and the trust panel that shows them: the Rust store behind
// them fails to open its file in the container on every start ("Access is
// denied" from RustBreachAlerts) and nothing here needs them.
pref("signon.management.page.breach-alerts.enabled", false);
pref("browser.urlbar.trustPanel.featureGate", false);

// No HTTP/3: QUIC over UDP on this phone's stack is an unknown, and a stuck
// QUIC attempt looks exactly like a page that never loads.
pref("network.http.http3.enable", false);

// mobile-config-firefox (postmarketOS): a phone-shaped chrome for desktop
// Firefox. Autoconfig loads its modules from mobile-config-firefox/ under the
// engine directory; see vendor/mobile-config-firefox/README-PORT.md.
pref("general.config.filename", "mobile-config-autoconfig.js");
pref("general.config.obscure_value", 0);
pref("general.config.sandbox_enabled", false);
pref("browser.uidensity", 2);
// A phone: touch events on, mobile viewport handling on, pinch zoom on.
pref("dom.w3c_touch_events.enabled", 1);
pref("dom.meta-viewport.enabled", true);
pref("apz.allow_zooming", true);
pref("apz.allow_double_tap_zooming", true);
// Text on pages laid out for a desktop -- no meta viewport, 980 CSS px zoomed
// out to the phone's width -- came out tiny. Font inflation, as Firefox for
// Android does it: 120 twips (a twelfth of an inch on the glass) is the value
// GeckoView sets when inflation is on. Pages made for phones (a viewport of
// width=device-width) are left as they are, and so is text-size-adjust: none.
pref("font.size.inflation.minTwips", 120);
pref("ui.touch.radius.enabled", true);
// The touch radius had kept the desktop defaults -- 12 mm above the finger, 8
// to either side -- and it decides where touchstart, pointerdown and (through
// implicit capture) every later touch and pointer event of that finger go. A
// page that draws clickable marks where you tap, a captcha asking for figures
// in order, got its later taps pulled onto the marks already there. Firefox
// for Android's values, as for the mouse below.
pref("ui.touch.radius.topmm", 2);
pref("ui.touch.radius.rightmm", 3);
pref("ui.touch.radius.bottommm", 2);
pref("ui.touch.radius.leftmm", 3);
// A fling no faster than a finger goes: Firefox for Android's ceiling, about
// 35 device pixels a millisecond here. Moves that waited behind a loading
// page used to reach APZ in a burst and read as a flick fast enough to reach
// the bottom of a feed; they now carry the time they were made
// (gecko_w10m_input_touch), and this bounds whatever error is left.
pref("apz.max_velocity_inches_per_ms", "0.07");
// No Escape key to hold on a phone, as on Firefox for Android: a page that
// locks the keyboard in fullscreen would otherwise keep the back button from
// taking it out.
pref("dom.fullscreen.keyboard_lock.enabled", false);
// The back button closes a tab a page opened and goes back to the tab that
// opened it, once the opened tab has no history of its own (gecko_back_button
// in mobile-config-autoconfig.js).
pref("gecko.back.closes_opened_tab", true);
// The same for the click a tap becomes: without it a tap must land inside the
// element, and desktop-sized controls -- a menu item, the buttons of a dialog
// in the settings -- are a few millimetres tall at this density. These are
// Firefox for Android's values; the desktop ones reach 12 mm and pick the
// wrong neighbour.
pref("ui.mouse.radius.enabled", true);
pref("ui.mouse.radius.topmm", 2);
pref("ui.mouse.radius.rightmm", 3);
pref("ui.mouse.radius.bottommm", 2);
pref("ui.mouse.radius.leftmm", 3);
pref("ui.mouse.radius.reposition", true);

// The XAML compositor dies about two and a half seconds after these load, and
// the last thing in the log before it is always the same run: mozavcodec,
// mfplat, mf, dxva2, evr -- the media stack with hardware decoding, and the gfx
// sanity test trying to decode a video. The same libraries loaded in every
// software build and nothing happened; the difference now is that D3D11 is on,
// so DXVA takes a device.
//
// So this build does not ask. Hardware video decoding was already reported off
// as a feature, which did not stop the probe from happening.
// Hardware video decoding. Without it every frame above 360p is decoded by
// four phone cores and then converted from YV12 to RGB by the same cores,
// which is why 720p stuttered: the log said "wmf H264 codec software video
// decoder - no DXVA, yv12". With DXVA the Adreno decodes H.264 -- the one
// codec it has a decoder for here -- into an NV12 texture. At feature level
// 10 and above the compositor samples that texture directly; at 9_3 the
// video processor first converts it to BGRA on the GPU.
// force-enabled skips the blocklist, which has nothing to say about a phone
// GPU it has never heard of.
pref("media.hardware-video-decoding.enabled", true);
pref("media.hardware-video-decoding.force-enabled", true);
pref("media.wmf.dxva.enabled", true);
pref("media.wmf.dxva.d3d11.enabled", true);
pref("media.sanity-test.disabled", true);

// The Adreno in this phone decodes H.264 and nothing else: Windows 10 Mobile
// ships no VP9 or AV1 decoder, so those codecs land on the CPU, where four
// ARM32 cores manage about 360p. Sites that offer a choice -- YouTube offers
// VP9 first -- have to be told we cannot take it.
//
// Not by switching the codecs off browser-wide, though (media.av1.enabled,
// media.webm.enabled): that takes them, and WebM audio, from every site,
// including ones with nothing else to fall back to. The two Media Source
// prefs below are not browser-wide switches. Under GECKO_W10M they act only
// on Media Source players (dom/media/mediasource/MediaSource.cpp):
// isTypeSupported, addSourceBuffer, changeType and decodingInfo for
// media-source turn VP9 and AV1 down on every site, and the site plays the
// H.264 ladder it carries for Safari and older phones anyway. Plain
// <video src>, canPlayType and WebRTC keep both codecs, and a phone with no
// H.264 decoder at all keeps them in Media Source too. VP9 off in Media
// Source is Firefox for Android's own default. Always the pair, and in the
// same appx as the engine change: VP9 off with AV1 on would move sites that
// offer AV1 from VP9 to the heavier codec.
//
// The YouTube page hook stays, on gecko.h264ify.hosts: h264ify without the
// extension, answering no to VP8, VP9 and AV1 inside the page before the
// engine is asked. It carries the 720p30 ceiling and the fullscreen gear fix,
// and it still steers with privacy.resistFingerprinting on, where the engine
// stays quiet.
pref("media.mediasource.vp9.enabled", false);
pref("media.mediasource.av1.enabled", false);
pref("gecko.h264ify.hosts", "youtube.com,youtube-nocookie.com");
// PlayReady through the phone, offered to these hosts only: their page
// script sees a com.microsoft.playready key system whose license exchange
// runs on the phone's own PlayReady (see gecko_spotify in the autoconfig and
// client/DrmBridge.cpp in the shell). Stage one, license acquisition only.
// Off on master: the experiment lives on the drm-playready-experiment branch.
pref("gecko.spotify.hosts", "");

// Fingerprinting protection, minus the part that lies about the screen.
//
// The console says it plainly on every YouTube load: "Fingerprinting
// Protection is altering screen.availWidth and screen.availHeight". A video
// player works out which controls to build by comparing the window it has
// against the screen it thinks exists, and in fullscreen the settings menu is
// the one piece of that decision that comes out wrong here -- the click lands
// on the gear and the page builds nothing at all. ScreenRect, ScreenAvailRect
// and WindowOuterSize are the three it alters; the rest of the protection
// stays on.
pref("privacy.fingerprintingProtection.overrides",
     "-ScreenRect,-ScreenAvailRect,-WindowOuterSize");

// One hardware-decoded video at a time. The pre-roll ad on vkvideo.ru is a
// second <video> with a decoder of its own, and 16 ms after the second DXVA
// session was configured the Adreno's D3D11 driver went into an endless
// recursion and blew its stack -- 0xc00000fd, qcdx11um8996.dll+0x73503
// calling +0x71b73 calling +0x73503, all the way down. Upstream allows eight
// at once; this phone manages one. The ad is 360p and the CPU has never had
// trouble with 360p, so the one that gets the GPU is the one that needs it.
pref("media.wmf.dxva.max-videos", 1);

// And whatever decoders there are share a single D3D11 device instead of
// making one each. Firefox does this on Windows already; the blocklist is
// what kept it off here, and the blocklist has never heard of this GPU.
pref("gfx.direct3d11.reuse-decoder-device", true);
pref("gfx.direct3d11.reuse-decoder-device.force-enabled", true);
// Old frames flashing up in video on the Lumias (feature level 9_3: decoded
// and converted on the compositor's own device, nothing shared). 2 makes the
// decoder's thread wait for the decode before the video processor reads the
// NV12 surface, as well as for the conversion after it; 1 waits for the
// conversion only (the earlier builds); 0 waits for nothing -- a diagnostic,
// the old frames come back. To compare: 2 against 1 with
// gfx.webrender.gecko-w10m.video-whole-window true first, then
// media.wmf.low-latency.enabled false if the notes say frames came out of
// order ("came out earlier than one before them" above 0).
pref("media.wmf.gecko-w10m.frame-sync", 2);
// Partial redraw while a video plays: WebRender's dirty area plus the video's
// rect, instead of the whole window on every video frame. True goes back to
// the whole window.
pref("gfx.webrender.gecko-w10m.video-whole-window", false);

// The URL classifier's local database. The browser went silent for 79 seconds
// shortly after a cold start -- render thread included, taps queuing up and
// arriving all at once when it came back -- and the last thing in the engine
// log before the silence was "Classifier Update #1", writing and SHA-hashing
// several hundred files in a row. That is Safe Browsing keeping a multi-
// megabyte blocklist up to date, which a desktop does not notice and this
// phone's storage plainly does.
//
// It costs the warning page for known phishing and malware sites. Nothing
// else: certificates, mixed content, tracking protection and the permission
// prompts are all untouched.
pref("browser.safebrowsing.malware.enabled", false);
pref("browser.safebrowsing.phishing.enabled", false);
pref("browser.safebrowsing.downloads.enabled", false);
pref("browser.safebrowsing.provider.google4.updateURL", "");
pref("browser.safebrowsing.provider.google4.gethashURL", "");
pref("browser.safebrowsing.provider.mozilla.updateURL", "");
pref("browser.safebrowsing.provider.mozilla.gethashURL", "");
pref("urlclassifier.trackingTable", "");
// ...except that tracking protection needs the Mozilla provider's lists to
// block anything at all. The autoconfig (gecko_tracking_protection) puts the
// Mozilla provider and the tracking table back and picks Strict once;
// gecko.etp.lists = false leaves everything above as it is.
pref("gecko.etp.lists", true);

// Location comes from the Windows location service (geo.provider.use_winrt).
// Gecko's fallback is Google's network geolocation service, which this build
// has no API key for: it could only fail, after sending the request. No URL,
// no fallback request (PRIVACY.md says so).
pref("geo.provider.network.url", "");

// Script bytecode cache: saved on a script's second load rather than its
// fourth (autoconfig, gecko_bytecode_cache). -2 is off, 0 upstream.
pref("gecko.bytecode.strategy", 1);

// Text smoothing. SPI_GETFONTSMOOTHING fails in the app container like the
// metrics call below, and upstream took the failure for "smoothing off" and
// drew every glyph aliased -- the soft, ragged text. The engine patch
// (0115) uses greyscale when the system will not say; this pref overrides
// it: -1 ask the system, 0 aliased (the old behaviour), 1 greyscale,
// 2 ClearType (greyscale anyway under software WebRender). Restart.
pref("gfx.font_rendering.gecko-w10m.text-quality", -1);

// And the rest of what a fresh profile does over the network while the person
// is waiting for their first page: studies, experiments, telemetry pings.
pref("app.normandy.enabled", false);
pref("app.normandy.api_url", "");
pref("app.shield.optoutstudies.enabled", false);
pref("datareporting.healthreport.uploadEnabled", false);
pref("datareporting.policy.dataSubmissionEnabled", false);
pref("toolkit.telemetry.unified", false);
pref("toolkit.telemetry.archive.enabled", false);

// One typeface across the app: Segoe UI, the phone's own. The browser chrome
// takes its system fonts from the native look and feel, whose
// SystemParametersInfoW(SPI_GETNONCLIENTMETRICS) fails in the app container,
// so with nothing else it had no UI font at all and drew menus, the address
// bar and the panels in Times New Roman. nsXPLookAndFeel::GetFontValue reads
// these ui.font.* prefs before it asks the system: a name each (one family,
// not a list) and a size in CSS px, a string read as a float; without the size
// it is 16. 15 px is the phone's body text (BodyTextBlockStyle).
pref("ui.font.caption", "Segoe UI");
pref("ui.font.caption.size", "15");
pref("ui.font.icon", "Segoe UI");
pref("ui.font.icon.size", "15");
pref("ui.font.menu", "Segoe UI");
pref("ui.font.menu.size", "15");
pref("ui.font.message-box", "Segoe UI");
pref("ui.font.message-box.size", "15");
pref("ui.font.small-caption", "Segoe UI");
pref("ui.font.small-caption.size", "15");
pref("ui.font.status-bar", "Segoe UI");
pref("ui.font.status-bar.size", "15");
pref("ui.font.-moz-pull-down-menu", "Segoe UI");
pref("ui.font.-moz-pull-down-menu.size", "15");
pref("ui.font.-moz-button", "Segoe UI");
pref("ui.font.-moz-button.size", "15");
pref("ui.font.-moz-list", "Segoe UI");
pref("ui.font.-moz-list.size", "15");
pref("ui.font.-moz-field", "Segoe UI");
pref("ui.font.-moz-field.size", "15");
// And pages that name no font, or only a generic one, in the same face:
// serif included, so an unstyled page matches the chrome around it.
// Monospace keeps the platform default (Courier New / Consolas, both on W10M).
pref("font.default.x-western", "sans-serif");
pref("font.name.sans-serif.x-western", "Segoe UI");
pref("font.name.serif.x-western", "Segoe UI");
pref("font.default.x-unicode", "sans-serif");
pref("font.name.sans-serif.x-unicode", "Segoe UI");
pref("font.name.serif.x-unicode", "Segoe UI");

// Canvas 2D was drawing on the CPU for a reason that does not apply here:
// upstream only accelerates it in the GPU process, and there is none, so the
// feature reported "Disabled by GPU Process disabled". allow-in-parent is the
// switch upstream added for exactly this case; force-enabled is again for the
// blocklist, which does not know this GPU.
// Partial present: WebRender redraws and presents only what changed, which is
// what keeps scrolling and video cheap here, and it stays on. 0 is whole
// frames (RenderCompositorEGL.cpp), a comparison to make in about:config --
// restart after changing it -- when looking for specks on a page. The white
// specks once blamed on partial present were seen while every frame was drawn
// and presented whole (ANGLE has no buffer age), so it is not the cause it was
// taken for; with gecko.debug.magenta_backdrop true the background under the
// page is magenta, which tells see-through pixels from drawn ones, and
// gfx.webrender.gecko-w10m.tile-partial-update is the other comparison.
pref("gfx.webrender.max-partial-present-rects", 1);
pref("gfx.webrender.allow-partial-present-buffer-age", false);
// The swap chain's buffers made once (hardware WebRender, the X3). The
// keyboard and the system's bars change the room's size all the time, and
// each change had the three buffers made again, 13-14 MB apiece in one piece,
// which the phone's address space can refuse. 1: the buffers are the size of
// the whole window and only how much of them is shown changes
// (IDXGISwapChain2::SetSourceSize). 0: buffers the size of the room, made
// again with it, as before. 2: like 1, with a transform that undoes a stretch
// of the shown part -- the one to try if 1 shows the page too tall and cut
// off at the bottom. The shell reads the user's choice out of prefs.js before
// the engine exists and hands it to ANGLE, so it takes effect at the next
// start. When the picture is too broken to get to about:config, a file
// swap-chain-capacity-N.txt in LocalState decides instead by its name
// (tools/phone.py swapchain N puts it there). 0 is the default since build
// 183: on an HP Elite x3 mode 1 showed the page stretched over the whole
// buffers, its foot under the system's bar.
pref("gecko.swapchain.capacity", 0);

// The sidebar's launcher strip is off. It is the vertical bar down the left
// edge with the tab list and the settings cog, and on a phone it is a column
// of chrome in front of the page.
pref("sidebar.revamp", false);
pref("sidebar.visibility", "hide-on-close");
pref("sidebar.verticalTabs", false);

// Accelerated canvas 2D. In this single-process build the flag decides
// nothing: CanvasRenderingContext2D only accelerates in a content process,
// and there is none, so the engine log says "ON (inert: single process)".
// The prefs stay for the day there is one. At Direct3D feature level 9_3
// (Lumia 550, 650, 950) the engine turns the feature off itself, since it
// draws through WebGL 2 and ANGLE offers only ES 2 there.
pref("gfx.canvas.accelerated", true);
pref("gfx.canvas.accelerated.allow-in-parent", true);
pref("gfx.canvas.accelerated.force-enabled", true);

// A page that asks for WebGL with failIfMajorPerformanceCaveat gets an
// honest "no" when the compositor is software WebRender -- the Lumias at
// feature level 9_3 -- decided in the page's process, before any IPC and
// with nothing loaded. Upstream ignores the flag by default. The X3
// composites in hardware and is not affected.
pref("webgl.disable-fail-if-major-performance-caveat", false);

// A cap on live WebGL contexts, against the 390 MB ceiling: each one holds
// its own buffers (about 28 MB for a full-screen canvas at 9_3). Upstream
// allows 1000, 300 per site.
pref("webgl.max-contexts", 16);
pref("webgl.max-contexts-per-principal", 8);

// Prompts with no window of their own (the downloads' "launch this
// executable?", the primary password) in the browser window's dialog box:
// a window of their own is a headless dialog that was sized to one line of
// text and cut to the screen, its buttons out of reach. See Prompter.sys.mjs.
pref("prompts.windowPromptSubDialog.parentless", true);

// App packages go to the system's own installer, which asks before anything
// is installed; Firefox's executable warning before it was one question too
// many. The system's launcher refuses the types that run code directly.
pref("browser.download.launchWithoutPrompt.extensions", "appx,appxbundle,msix,msixbundle,appinstaller,xap");
PREFS
    echo "    app default preferences staged"
  fi
  # A startup cache captured on a device (app/GeckoW10m/seed/, untracked):
  # scriptCache.bin, urlCache.bin, startupCache.4.little and the profile's
  # compatibility.ini from the run that made them. The shell copies them
  # into a brand-new profile, so the first launch after installing starts
  # the way a second launch does. Compiled chrome is only valid for the
  # engine build that compiled it, so the seed ships only when its build id
  # is this package's; otherwise it is left out and said so.
  SEED="$APP/seed"
  if [ -f "$SEED/compatibility.ini" ]; then
    seed_id=$(grep -o "LastVersion=[^/]*" "$SEED/compatibility.ini" | sed 's/.*_//')
    our_id=$(grep -o "^BuildID=.*" "$STAGE/browser/application.ini" | cut -d= -f2 | tr -d '\r')
    if [ -n "$seed_id" ] && [ "$seed_id" = "$our_id" ]; then
      mkdir -p "$STAGE/seed"
      for f in compatibility.ini scriptCache.bin urlCache.bin startupCache.4.little; do
        [ -f "$SEED/$f" ] && cp "$SEED/$f" "$STAGE/seed/$f"
      done
      echo "    startup cache seed staged (build $our_id): $(ls "$STAGE/seed" | tr '\n' ' ')"
    else
      echo "    startup cache seed NOT staged: it is for build ${seed_id:-?}, this is $our_id" >&2
    fi
  fi

  # resources.pri: every packaged XAML app carries one and this one did not.
  # The XAML runtime on 1709 tolerated its absence; older ones are not known
  # to. Built from the manifest and the Assets alone, in a scratch tree, so
  # makepri does not index the 250 MB of engine files.
  PRITMP="$OUT/pri"
  rm -rf "$PRITMP" && mkdir -p "$PRITMP/Assets"
  cp "$STAGE/AppxManifest.xml" "$PRITMP/" && cp "$STAGE/Assets/"* "$PRITMP/Assets/"
  if "$SDK/bin/$SDKV/x64/makepri.exe" createconfig /cf "$(cygpath -w "$PRITMP/priconfig.xml")" /dq en-US /pv 10.0.0 /o >/dev/null 2>&1      && "$SDK/bin/$SDKV/x64/makepri.exe" new /pr "$(cygpath -w "$PRITMP")" /cf "$(cygpath -w "$PRITMP/priconfig.xml")"           /mn "$(cygpath -w "$PRITMP/AppxManifest.xml")" /of "$(cygpath -w "$STAGE/resources.pri")" /o >/dev/null 2>&1; then
    echo "    resources.pri built ($(stat -c %s "$STAGE/resources.pri") bytes)"
  else
    echo "    WARNING: makepri failed, no resources.pri" >&2
  fi
  rm -rf "$PRITMP"

  if [ "$ARCH" = arm ]; then
    thumb_targets=()
    for engine_dll in xul.dll mozglue.dll nss3.dll freebl3.dll softokn3.dll gkcodecs.dll \
                      mozavcodec.dll mozavutil.dll libEGL.dll libGLESv2.dll lgpllibs.dll \
                      gmp-clearkey/0.1/clearkey.dll; do
      [ ! -f "$STAGE/$engine_dll" ] || thumb_targets+=("$(cygpath -w "$STAGE/$engine_dll")")
    done
  # lld-link synthesises the __imp_ pointer for a dllimport-declared symbol that
  # turns out to live in the same image, and on 32-bit ARM it synthesises it
  # without the Thumb bit -- so the indirect call through it lands in ARM state.
  # nss3.dll died at PR_CallOnce that way. See tools/fix-thumb-pointers.py.
  python "$(cygpath -w "$ROOT/tools/fix-thumb-pointers.py")" "${thumb_targets[@]}"     | sed 's/^/    /'
  [ "${PIPESTATUS[0]}" -eq 0 ] || { echo "fix-thumb-pointers.py failed" >&2; exit 1; }
  # clang's 32-bit ARM virtual-call thunks tail-jump through r1, the first
  # argument register, so every pointer-to-member call on a virtual function
  # arrives with its first argument destroyed. The linker map is what finds
  # them: clang allocates registers differently from one thunk to the next, so
  # their bytes vary while the map names every one. See
  # tools/patch-vcall-thunks.py.
  python "$(cygpath -w "$ROOT/tools/patch-vcall-thunks.py")"     "$(cygpath -w "$STAGE/xul.dll")"     "$(cygpath -w "$OBJ/toolkit/library/build/xul.map")"     | sed 's/^/    /'
  # ANGLE's two DLLs have the same thunks and, until 0.2.4.6, no map -- so they
  # went unpatched, and every glUniform* reached the D3D backend with the
  # location replaced by the thunk's address (a fast fail under the hardened
  # STL, and the reason hardware WebRender never survived its first frame).
  for angle in libGLESv2 libEGL; do
    map="$OBJ/third_party/angle/${angle}_gn/${angle}.map"
    if [ -f "$map" ]; then
      python "$(cygpath -w "$ROOT/tools/patch-vcall-thunks.py")"         "$(cygpath -w "$STAGE/${angle}.dll")"         "$(cygpath -w "$map")"         | sed 's/^/    /'
    else
      echo "    WARNING: no linker map for ${angle}.dll -- its virtual-call thunks stay broken" >&2
    fi
  done
  fi
fi
find "$STAGE" -name "*.pdb" -delete 2>/dev/null || true
# The engine's desktop executables (firefox.exe, plugin-container.exe,
# pingsender.exe, ...) are never run: Gecko.exe is the only process, xul.dll
# in-process, no content processes. Store certification rejects packages that
# ship desktop .exes. Retried because a file copied a moment ago can still be
# held open by the antivirus, and then only marked for deletion.
for try in 1 2 3 4 5; do
  find "$STAGE" -name '*.exe' ! -path "$STAGE/Gecko.exe" -delete 2>/dev/null
  # The desktop toast-notification COM server (registered by the Firefox
  # installer, never by a package) is dead weight too.
  rm -f "$STAGE/notificationserver.dll" 2>/dev/null
  [ -z "$(find "$STAGE" -name '*.exe' ! -path "$STAGE/Gecko.exe")" ] && [ ! -e "$STAGE/notificationserver.dll" ] && break
  sleep 2
done
if [ -n "$(find "$STAGE" -name '*.exe' ! -path "$STAGE/Gecko.exe")" ] || [ -e "$STAGE/notificationserver.dll" ]; then
  echo "desktop executables left in $STAGE:" >&2
  find "$STAGE" -name '*.exe' ! -path "$STAGE/Gecko.exe" -o -name notificationserver.dll >&2
  exit 1
fi
echo "    staged $(find "$STAGE" -type f | wc -l) files, $(du -sm "$STAGE" | cut -f1) MB"

python "$(cygpath -w "$ROOT/tools/check-uwp-payload.py")" \
  "$(cygpath -w "$STAGE")" "$(cygpath -w "$VCLIBS")" "$ARCH"
cp "$VCLIBS" "$OUT/"
echo "=== pack ==="
rm -f "$PKG"
"$BIN/makeappx.exe" pack /d "$STAGE_W" /p "$(cygpath -w "$PKG")" /o

echo "=== sign ==="
# Signing runs through PowerShell because msys2 leaves TEMP and TMP empty in
# the environment it hands to children, and signtool needs a temp directory to
# repack an appx. See tools/sign-appx.ps1.
# The signer's subject must be exactly the manifest's Publisher or the package
# will not install. app/GeckoW10m/UniWeb.pfx (not tracked) is used when it is
# there; otherwise sign-appx.ps1 makes a self-signed certificate for that
# Publisher. UniWeb.cer beside it is the certificate to trust on the phone.
CERT="${GECKO_W10M_CERT:-$OUT/UniWeb.pfx}"
PUBLISHER="$publisher"
powershell.exe -NoProfile -ExecutionPolicy Bypass \
  -File "$(cygpath -w "$ROOT/tools/sign-appx.ps1")" \
  -Package "$(cygpath -w "$PKG")" \
  -Certificate "$(cygpath -w "$CERT")" \
  -Subject "$PUBLISHER" \
  -SdkBin "$(cygpath -w "$BIN")"

# The certificate the package is signed with. A phone will not install a
# sideloaded package whose signer it does not trust, so this travels with it.
if [ -f "${CERT%.*}.cer" ] && [ "${CERT%.*}.cer" != "$OUT/UniWeb.cer" ]; then
  cp "${CERT%.*}.cer" "$OUT/UniWeb.cer"
fi

echo
echo "PACKAGE: $PKG"
ls -la "$PKG" | awk '{printf "  %.1f MB\n", $5/1048576}'

# What Partner Center takes: GECKO_W10M_STORE_UPLOAD=1 also bundles the
# package and wraps the bundle in an .appxupload. The Store signs what it
# publishes itself. No .appxsym: the engine and the shell are built without
# PDBs. The Store wants versions ending in .0 (GECKO_W10M_VERSION).
if [ "${GECKO_W10M_STORE_UPLOAD:-}" = 1 ]; then
  [ "$FLAVOUR" = store ] || { echo "a Store upload is made from the store flavour only" >&2; exit 1; }
  [ "${VERSION##*.}" = 0 ] || echo "    WARNING: the Store refuses a version not ending in .0 ($VERSION)" >&2
  echo "=== store upload ==="
  BUNDLE="$OUT/UniWeb_${VERSION}_ARM.appxbundle"
  UPLOAD="$OUT/UniWeb_${VERSION}_ARM.appxupload"
  BUNDLE_DIR="$OUT/bundle-$VERSION"
  rm -rf "$BUNDLE_DIR" "$BUNDLE" "$UPLOAD"
  mkdir -p "$BUNDLE_DIR"
  cp "$PKG" "$BUNDLE_DIR/"
  "$BIN/makeappx.exe" bundle /d "$(cygpath -w "$BUNDLE_DIR")" /p "$(cygpath -w "$BUNDLE")" /bv "$VERSION" /o
  rm -rf "$BUNDLE_DIR"
  # The Store re-signs it, but the same bundle is handy to sideload, and an
  # unsigned bundle fails there as an untrusted certificate.
  powershell.exe -NoProfile -ExecutionPolicy Bypass \
    -File "$(cygpath -w "$ROOT/tools/sign-appx.ps1")" \
    -Package "$(cygpath -w "$BUNDLE")" \
    -Certificate "$(cygpath -w "$CERT")" \
    -Subject "$PUBLISHER" \
    -SdkBin "$(cygpath -w "$BIN")"
  python - "$(cygpath -w "$UPLOAD")" "$(cygpath -w "$BUNDLE")" <<'PY'
import os, sys, zipfile
upload, bundle = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(upload, "w", zipfile.ZIP_STORED) as z:
    z.write(bundle, os.path.basename(bundle))
PY
  echo "BUNDLE: $BUNDLE"
  echo "UPLOAD: $UPLOAD"
fi
