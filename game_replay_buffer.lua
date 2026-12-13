--[[
  Game-Aware Replay Buffer for OBS (Windows)

  * Starts the replay buffer when a game is running, stops it when the game closes.
  * A game is recognised by any of:
      1. its install location (Steam, Epic, Xbox, EA, Ubisoft, Rockstar, Riot, GOG, Battle.net)
      2. an "exe=Folder" entry in the settings
      3. behaviour: the focused window is fullscreen and the program renders with
         DirectX / Vulkan / OpenGL. Programs that load game-only libraries (Steam API,
         Unity, FMOD, DLSS, anti-cheat...) are confirmed after 5 s; anything else must
         stay fullscreen in front for 60 s. System tools, driver/peripheral software,
         launchers and Microsoft apps (Snipping Tool, Photos...) never qualify on
         behaviour alone. Games found this way are remembered, so next time they are
         picked up even in windowed mode.
  * A detected program only counts while it has a visible window, so background
    services from launchers (EA app, updaters...) never start the buffer.
  * "Not a game" hotkey: stops the buffer and permanently ignores the current program.
  * Saved replays go to <Clips folder>\<Game name>\.
  * The save hotkey (default Ctrl+Shift+S) ignores repeat presses during a cooldown.
  * Small overlay toasts + sounds when the buffer starts/stops and when a clip is saved.

  Audio tracks: 1 = full mix, 2 = game only, 3 = Discord only, 4 = mic only.
]]

obs = obslua
local ffi = require("ffi")

ffi.cdef[[
typedef void* HANDLE;
typedef void* HWND;
typedef void* HMONITOR;
typedef int BOOL;
typedef unsigned long DWORD;
typedef struct { long left, top, right, bottom; } RECT;
typedef struct { DWORD cbSize; RECT rcMonitor; RECT rcWork; DWORD dwFlags; } MONITORINFO;
typedef struct {
  DWORD dwSize; DWORD cntUsage; DWORD th32ProcessID; uintptr_t th32DefaultHeapID;
  DWORD th32ModuleID; DWORD cntThreads; DWORD th32ParentProcessID; long pcPriClassBase;
  DWORD dwFlags; wchar_t szExeFile[260];
} PROCESSENTRY32W;
typedef struct {
  DWORD cb; wchar_t* lpReserved; wchar_t* lpDesktop; wchar_t* lpTitle;
  DWORD dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
  unsigned short wShowWindow, cbReserved2; unsigned char* lpReserved2;
  HANDLE hStdInput, hStdOutput, hStdError;
} STARTUPINFOW;
typedef struct { HANDLE hProcess; HANDLE hThread; DWORD dwProcessId; DWORD dwThreadId; } PROCESS_INFORMATION;

HANDLE CreateToolhelp32Snapshot(DWORD dwFlags, DWORD th32ProcessID);
BOOL Process32FirstW(HANDLE h, PROCESSENTRY32W* pe);
BOOL Process32NextW(HANDLE h, PROCESSENTRY32W* pe);
BOOL CloseHandle(HANDLE h);
HANDLE OpenProcess(DWORD access, BOOL inherit, DWORD pid);
BOOL QueryFullProcessImageNameW(HANDLE h, DWORD flags, wchar_t* buf, DWORD* size);
BOOL K32EnumProcessModulesEx(HANDLE h, void** mods, DWORD cb, DWORD* needed, DWORD filter);
DWORD K32GetModuleBaseNameW(HANDLE h, void* mod, wchar_t* name, DWORD size);
int WideCharToMultiByte(unsigned int cp, DWORD flags, const wchar_t* w, int wl, char* mb, int mbl, const char* def, BOOL* used);
int MultiByteToWideChar(unsigned int cp, DWORD flags, const char* mb, int mbl, wchar_t* w, int wl);
BOOL CreateDirectoryW(const wchar_t* path, void* sa);
BOOL MoveFileExW(const wchar_t* from, const wchar_t* to, DWORD flags);
BOOL CreateProcessW(const wchar_t* app, wchar_t* cmd, void* pa, void* ta, BOOL inherit, DWORD flags,
                    void* env, const wchar_t* cwd, STARTUPINFOW* si, PROCESS_INFORMATION* pi);
HANDLE CreateFileW(const wchar_t* name, DWORD access, DWORD share, void* sa, DWORD disp, DWORD flags, HANDLE tmpl);
BOOL WriteFile(HANDLE h, const char* buf, DWORD len, DWORD* written, void* overlapped);
BOOL WaitNamedPipeW(const wchar_t* name, DWORD timeout);
DWORD GetCurrentProcessId(void);
typedef BOOL (__stdcall *WNDENUMPROC)(HWND, intptr_t);
BOOL EnumWindows(WNDENUMPROC cb, intptr_t lp);
DWORD GetWindowThreadProcessId(HWND h, DWORD* pid);
BOOL IsWindowVisible(HWND h);
HWND GetWindow(HWND h, unsigned int cmd);
int GetWindowTextW(HWND h, wchar_t* buf, int max);
int GetClassNameW(HWND h, wchar_t* buf, int max);
BOOL GetWindowRect(HWND h, RECT* r);
HWND GetForegroundWindow(void);
BOOL IsZoomed(HWND h);
DWORD GetFileAttributesW(const wchar_t* path);
HMONITOR MonitorFromWindow(HWND h, DWORD flags);
BOOL GetMonitorInfoW(HMONITOR m, MONITORINFO* mi);
DWORD GetFileVersionInfoSizeW(const wchar_t* f, DWORD* handle);
BOOL GetFileVersionInfoW(const wchar_t* f, DWORD handle, DWORD len, void* data);
BOOL VerQueryValueW(const void* block, const wchar_t* sub, void** buf, unsigned int* len);
]]

local C = ffi.C
local ver = ffi.load("version")
local CP_UTF8 = 65001

-- ---------------------------------------------------------------- constants
local GAME_CAPTURE_NAME  = "Game Capture"
local GAME_AUDIO_NAME    = "Game Audio"
local DISCORD_AUDIO_NAME = "Discord Audio"
local FULLSCREEN_CONFIRM_SEC  = 5    -- fullscreen + game libraries loaded
local FULLSCREEN_UNSURE_SEC   = 60   -- fullscreen + 3D only (no game libraries seen)

local DEFAULT_MAP = table.concat({
  "GTA5.exe=GTA 5", "GTA5_Enhanced.exe=GTA 5", "GTA5_BE.exe=GTA 5",
}, "\n")

local DEFAULT_IGNORE = table.concat({
  "wallpaper32.exe", "wallpaper64.exe", "PlayGTAV.exe",
}, "\n")

-- Programs that can be fullscreen + GPU accelerated but are not games.
local NON_GAMES = {}
for _, e in ipairs({
  "obs64.exe", "explorer.exe", "steam.exe", "steamwebhelper.exe", "epicgameslauncher.exe",
  "chrome.exe", "msedge.exe", "firefox.exe", "opera.exe", "opera_gx.exe", "brave.exe",
  "vivaldi.exe", "arc.exe", "iexplore.exe", "zen.exe", "librewolf.exe", "floorp.exe",
  "waterfox.exe", "thorium.exe", "chromium.exe", "browser.exe", "duckduckgo.exe", "sidekick.exe", "discord.exe", "discordptb.exe", "discordcanary.exe",
  "spotify.exe", "vlc.exe", "mpc-hc64.exe", "mpc-hc.exe", "mpc-be64.exe", "potplayermini64.exe",
  "potplayer64.exe", "wmplayer.exe", "video.ui.exe", "microsoft.media.player.exe",
  "microsoft.photos.exe", "photos.exe", "applicationframehost.exe", "powerpnt.exe",
  "teams.exe", "ms-teams.exe", "zoom.exe", "slack.exe", "code.exe", "devenv.exe",
  "claude.exe", "mstsc.exe", "vmware.exe", "vmconnect.exe", "virtualboxvm.exe",
  "parsecd.exe", "moonlight.exe", "nvidia app.exe", "nvcontainer.exe", "medal.exe",
  "battle.net.exe", "eadesktop.exe", "upc.exe", "riotclientux.exe", "galaxyclient.exe",
  "plex.exe", "netflix.exe", "kodi.exe", "blender.exe", "unity.exe", "unrealeditor.exe",
  "photoshop.exe", "resolve.exe", "premiere pro.exe", "afterfx.exe",
  -- screenshot / capture tools (fullscreen overlays while you pick a region)
  "snippingtool.exe", "screenclippinghost.exe", "screensketch.exe", "sharex.exe",
  "greenshot.exe", "lightshot.exe", "flameshot.exe", "picpick.exe", "snagit32.exe",
  "snagiteditor.exe", "powertoys.exe", "powertoys.screenruler.exe",
  -- GPU / peripheral software and overlays
  "radeonsoftware.exe", "amdrssrcext.exe", "amdrsserv.exe", "nvidia overlay.exe",
  "nvidia share.exe", "nvidia web helper.exe", "lghub.exe", "icue.exe", "razer synapse.exe",
  "steelseriesgg.exe", "msiafterburner.exe", "rtss.exe", "gamebar.exe", "gamebarftserver.exe",
  -- launchers / front-ends
  "xboxpcapp.exe", "xboxappservices.exe", "playnite.desktopapp.exe",
  "playnite.fullscreenapp.exe", "heroic.exe", "launcher.exe", "rockstarservice.exe",
  "socialclubhelper.exe", "eabackgroundservice.exe", "ealauncher.exe", "origin.exe",
  "leagueclient.exe", "leagueclientux.exe", "riotclientservices.exe", "upc.exe",
  "ubisoftconnect.exe", "bethesda.net_launcher.exe", "paradox launcher.exe", "dowser.exe",
  "amazon games ui.exe", "itch.exe", "gog galaxy.exe", "steamvr.exe", "vrmonitor.exe",
  "vrserver.exe", "oculusclient.exe", "lossless scaling.exe", "losslessscaling.exe",
}) do NON_GAMES[e] = true end

-- Libraries (almost) only games load. Matched against the start of each loaded DLL name.
-- Generic ones like d3d11, xinput or dinput8 are left out: Explorer, Steam, Snipping Tool
-- and GPU software load those too.
local GAME_DLL_PREFIXES = {
  "steam_api", "gameoverlayrenderer", "eossdk-", "galaxy64.dll", "galaxy.dll",
  "discord_game_sdk", "unityplayer.dll", "gameassembly.dll", "mono-2.0-bdwgc",
  "fmod", "aksoundengine", "bink", "nvngx_dlss", "sl.interposer", "amd_fidelityfx",
  "ffx_", "libxess", "physx", "phys3d", "easyanticheat", "beclient", "xaudio2_7.dll",
  "x3daudio1_7.dll", "d3dx9_", "d3dx10_", "d3dx11_", "openvr_api", "libovrrt",
  "sdl2.dll", "sdl3.dll", "glfw", "allegro", "lwjgl",
}

-- Packaged/system app folders: only games if they also load game libraries.
local SYSTEM_PATH_PATTERNS = {
  "\\windowsapps\\microsoft%.", "\\windowsapps\\microsoftwindows%.", "\\systemapps\\",
  "\\immersivecontrolpanel\\", "\\program files\\nvidia", "\\program files\\amd\\",
  "\\program files\\intel\\", "\\program files\\windowsapps\\[^\\]*clipchamp",
}

-- Publishers of tools, drivers and peripherals: only games if they load game libraries.
local TOOL_PUBLISHERS = {
  "microsoft", "nvidia", "advanced micro devices", "intel", "realtek", "logitech",
  "razer", "corsair", "steelseries", "playnite",
}

local IGNORE_FOLDERS = {
  ["steamworks shared"] = true, ["steamvr"] = true, ["wallpaper_engine"] = true,
  ["steam controller configs"] = true, ["launcher"] = true, ["riot client"] = true,
  ["epic online services"] = true, ["directx"] = true, ["_commonredist"] = true,
  ["ea desktop"] = true, ["ea app"] = true, ["origin"] = true, ["social club"] = true,
  ["rockstar games launcher"] = true, ["ubisoft connect"] = true,
  ["lossless scaling"] = true, ["soundpad"] = true, ["fpsvr"] = true,
  ["ovr advanced settings"] = true, ["ovr toolkit"] = true, ["desktop+"] = true,
  ["blender"] = true, ["obs studio"] = true, ["spacedesk"] = true,
}

local IGNORE_EXE_PATTERNS = {
  "crash", "report", "launcher", "setup", "install", "redist", "updater",
  "unins", "easyanticheat", "battleye", "beservice", "eac_", "helper",
  "cefprocess", "webhelper", "dxsetup", "prereq", "dotnet", "overlay",
  "vcredist", "vc_redist", "server", "benchmark", "config",
}

local LIBRARY_PATTERNS = {
  "\\steamapps\\common\\()[^\\]+()\\",
  "\\epic games\\()[^\\]+()\\",
  "\\xboxgames\\()[^\\]+()\\",
  "\\ea games\\()[^\\]+()\\",
  "\\electronic arts\\()[^\\]+()\\",
  "\\ubisoft game launcher\\games\\()[^\\]+()\\",
  "\\rockstar games\\()[^\\]+()\\",
  "\\riot games\\()[^\\]+()\\",
  "\\gog galaxy\\games\\()[^\\]+()\\",
  "\\battle.net\\games\\()[^\\]+()\\",
}

local GFX_DLLS = {
  ["d3d9.dll"] = true, ["d3d10.dll"] = true, ["d3d10_1.dll"] = true, ["d3d11.dll"] = true,
  ["d3d12.dll"] = true, ["vulkan-1.dll"] = true, ["opengl32.dll"] = true,
}

-- Browser engines: anything that loads these is a browser or a browser-based app.
local BROWSER_DLLS = {
  ["xul.dll"] = true, ["mozglue.dll"] = true,                        -- Firefox, Zen, LibreWolf, Floorp...
  ["chrome.dll"] = true, ["chrome_elf.dll"] = true,                  -- Chrome, Brave, Vivaldi, Opera, Arc...
  ["msedge.dll"] = true, ["msedge_elf.dll"] = true,                  -- Edge
  ["libcef.dll"] = true,                                             -- CEF apps
  ["qt5webenginecore.dll"] = true, ["qt6webenginecore.dll"] = true,  -- Qt WebEngine apps
}

-- Folder names to skip when deriving a game name from its install path.
local GENERIC_DIRS = {}
for _, d in ipairs({ "binaries", "win64", "win32", "bin", "bin64", "bin32", "x64", "x86", "game",
  "games", "retail", "_retail_", "live", "shipping", "release", "client", "windows",
  "windowsnoeditor", "program files", "program files (x86)", "common", "app", "data" }) do
  GENERIC_DIRS[d] = true
end

-- ---------------------------------------------------------------- state
local cfg = {
  clips_root  = (os.getenv("USERPROFILE") or "C:") .. "\\Videos\\Clips",
  poll_ms     = 2000,
  grace_sec   = 15,
  cooldown    = 8,
  toasts      = true,
  sounds      = true,
  detect_fs   = true,
  exe_map     = {},
  learned     = {},   -- lower exe -> { exe = "Original.exe", name = "Folder" }
  ignore_exes = {},
}

local proc_cache      = {}   -- pid -> { exe, path, game }
local active          = nil
local last_game       = nil
local missing_since   = nil
local we_started_rb   = false
local pending_moves   = {}
local setup_done      = false
local script_settings = nil
local hotkey_id       = obs.OBS_INVALID_HOTKEY_ID
local notgame_id      = obs.OBS_INVALID_HOTKEY_ID
local last_save_press = -1e9
local cand_pid, cand_since = nil, 0

local function log(msg) obs.script_log(obs.LOG_INFO, msg) end
local function warn(msg) obs.script_log(obs.LOG_WARNING, msg) end
local function now_sec() return obs.os_gettime_ns() / 1e9 end

-- ---------------------------------------------------------------- utf helpers
local function w2u(w, len)
  len = len or -1
  local n = C.WideCharToMultiByte(CP_UTF8, 0, w, len, nil, 0, nil, nil)
  if n <= 0 then return "" end
  local buf = ffi.new("char[?]", n + 1)
  C.WideCharToMultiByte(CP_UTF8, 0, w, len, buf, n, nil, nil)
  return ffi.string(buf)
end

local function u2w(s)
  local n = C.MultiByteToWideChar(CP_UTF8, 0, s, -1, nil, 0)
  local buf = ffi.new("wchar_t[?]", n + 1)
  C.MultiByteToWideChar(CP_UTF8, 0, s, -1, buf, n)
  return buf
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function sanitize(name) return trim((name:gsub('[<>:"/\\|%?%*%c]', "_"))) end

-- ---------------------------------------------------------------- toasts
-- ClipToast.exe runs next to OBS as a small server (started on script load, exits with OBS).
-- Toasts are sent to it over a named pipe, so they appear instantly.
local PIPE_W = u2w("\\\\.\\pipe\\OBSClipToast")
local toast_queue = {}
local server_started_at = -1e9

local function start_toast_server()
  if now_sec() - server_started_at < 3 then return end
  server_started_at = now_sec()
  local exe = (script_path():gsub("/", "\\")) .. "ClipToast.exe"
  local cmd = '"' .. exe .. '" --server ' .. tonumber(C.GetCurrentProcessId())
  local si = ffi.new("STARTUPINFOW")
  si.cb = ffi.sizeof("STARTUPINFOW")
  local pi = ffi.new("PROCESS_INFORMATION")
  if C.CreateProcessW(nil, u2w(cmd), nil, nil, 0, 0x08000000, nil, nil, si, pi) ~= 0 then
    C.CloseHandle(pi.hThread)
    C.CloseHandle(pi.hProcess)
  else
    warn("Could not start ClipToast.exe")
  end
end

local function pipe_write(msg)
  for attempt = 1, 2 do
    local h = C.CreateFileW(PIPE_W, 0x40000000, 0, nil, 3, 0, nil) -- GENERIC_WRITE, OPEN_EXISTING
    if ffi.cast("intptr_t", h) ~= -1 then
      local written = ffi.new("DWORD[1]")
      local ok = C.WriteFile(h, msg, #msg, written, nil)
      C.CloseHandle(h)
      return ok ~= 0
    end
    -- busy (another toast being delivered) -> wait briefly; not running -> give up
    if attempt == 1 and C.WaitNamedPipeW(PIPE_W, 250) == 0 then return false end
  end
  return false
end

local function flush_toasts()
  while #toast_queue > 0 and pipe_write(toast_queue[1]) do table.remove(toast_queue, 1) end
  if #toast_queue == 0 or now_sec() - server_started_at > 5 then
    toast_queue = {}
    obs.timer_remove(flush_toasts)
  end
end

-- silent = true skips the sound (used when "saving" already played one)
local function toast(kind, title, sub, silent)
  local sound = (cfg.sounds and not silent) and "1" or "0"
  local show = cfg.toasts and "1" or "0"
  if sound == "0" and show == "0" then return end
  local msg = table.concat({ kind, title or "", sub or "", sound, show }, "\31")
  if #toast_queue == 0 and pipe_write(msg) then return end
  -- server not running (first use, or it was closed): start it and deliver shortly
  start_toast_server()
  toast_queue[#toast_queue + 1] = msg
  obs.timer_remove(flush_toasts)
  obs.timer_add(flush_toasts, 100)
end

-- ---------------------------------------------------------------- processes
local function process_path(pid)
  local h = C.OpenProcess(0x1000, 0, pid) -- PROCESS_QUERY_LIMITED_INFORMATION
  if h == nil then return nil end
  local buf = ffi.new("wchar_t[1024]")
  local sz = ffi.new("DWORD[1]", 1024)
  local ok = C.QueryFullProcessImageNameW(h, 0, buf, sz)
  C.CloseHandle(h)
  if ok == 0 then return nil end
  return w2u(buf, sz[0])
end

local function list_processes()
  local out = {}
  local snap = C.CreateToolhelp32Snapshot(0x2, 0)
  if ffi.cast("intptr_t", snap) == -1 then return out end
  local pe = ffi.new("PROCESSENTRY32W")
  pe.dwSize = ffi.sizeof("PROCESSENTRY32W")
  if C.Process32FirstW(snap, pe) ~= 0 then
    repeat
      out[#out + 1] = { pid = tonumber(pe.th32ProcessID), exe = w2u(pe.szExeFile) }
    until C.Process32NextW(snap, pe) == 0
  end
  C.CloseHandle(snap)
  return out
end

local function is_game_dll(m)
  for _, pre in ipairs(GAME_DLL_PREFIXES) do
    if m:sub(1, #pre) == pre then return true end
  end
  return false
end

-- Inspects loaded DLLs. Returns uses3d, is_browser, game_libs:
--   uses3d: true / false, or nil when the process can't be inspected (e.g. anti-cheat)
--   is_browser: built on a browser engine (Firefox/Chromium/CEF/Qt WebEngine)
--   game_libs: loads a library that (almost) only games use (Steam API, Unity, FMOD...)
local function inspect_modules(pid)
  local h = C.OpenProcess(0x0410, 0, pid) -- QUERY_INFORMATION | VM_READ
  if h == nil then return nil, false, false end
  local mods = ffi.new("void*[1024]")
  local needed = ffi.new("DWORD[1]")
  local uses3d, browser, game_libs = nil, false, false
  if C.K32EnumProcessModulesEx(h, mods, ffi.sizeof(mods), needed, 0x03) ~= 0 then
    uses3d = false
    local n = math.min(tonumber(needed[0]) / ffi.sizeof("void*"), 1024)
    local name = ffi.new("wchar_t[260]")
    for i = 0, n - 1 do
      if C.K32GetModuleBaseNameW(h, mods[i], name, 260) > 0 then
        local m = w2u(name):lower()
        if GFX_DLLS[m] then uses3d = true end
        if BROWSER_DLLS[m] then browser = true break end
        if not game_libs and is_game_dll(m) then game_libs = true end
      end
    end
  end
  C.CloseHandle(h)
  return uses3d, browser, game_libs
end

local function file_exists(path)
  return C.GetFileAttributesW(u2w(path)) ~= 0xFFFFFFFF
end

-- Electron / browser apps keep their engine files next to the exe.
local function looks_like_app_shell(path)
  local dir = path and path:match("^(.*)\\[^\\]+$")
  if not dir then return false end
  return file_exists(dir .. "\\resources\\app.asar") or file_exists(dir .. "\\xul.dll")
      or file_exists(dir .. "\\chrome_100_percent.pak") or file_exists(dir .. "\\libcef.dll")
end

local function version_string(path, key)
  local wp = u2w(path)
  local size = ver.GetFileVersionInfoSizeW(wp, nil)
  if size == 0 then return nil end
  local data = ffi.new("uint8_t[?]", size)
  if ver.GetFileVersionInfoW(wp, 0, size, data) == 0 then return nil end
  local p, l = ffi.new("void*[1]"), ffi.new("unsigned int[1]")
  local langs = {}
  if ver.VerQueryValueW(data, u2w("\\VarFileInfo\\Translation"), p, l) ~= 0 and l[0] >= 4 then
    local t = ffi.cast("uint16_t*", p[0])
    langs[#langs + 1] = string.format("%04x%04x", t[0], t[1])
  end
  langs[#langs + 1] = "040904b0"
  langs[#langs + 1] = "040904e4"
  for _, lang in ipairs(langs) do
    if ver.VerQueryValueW(data, u2w("\\StringFileInfo\\" .. lang .. "\\" .. key), p, l) ~= 0 and l[0] > 1 then
      local v = trim(w2u(ffi.cast("wchar_t*", p[0])))
      if v ~= "" then return v end
    end
  end
  return nil
end

local function is_generic_name(n)
  local l = n:lower()
  return l == "" or l:find("unreal", 1, true) or l:find("unity", 1, true) or l:find("godot", 1, true)
      or l:find("engine", 1, true) or l:find("bootstrap", 1, true) or l:find("microsoft", 1, true)
      or l == "game" or l == "launcher" or #n > 60
end

-- Best human-readable name for an unknown game.
local function friendly_name(path, exe)
  if path then
    for _, key in ipairs({ "ProductName", "FileDescription" }) do
      local v = version_string(path, key)
      if v and not is_generic_name(v) then return sanitize(v) end
    end
    local dirs = {}
    for part in path:gmatch("[^\\]+") do dirs[#dirs + 1] = part end
    for i = #dirs - 1, 2, -1 do
      if not GENERIC_DIRS[dirs[i]:lower()] then return sanitize(dirs[i]) end
    end
  end
  return sanitize((exe:gsub("%.[eE][xX][eE]$", "")))
end

local function has_bad_exe_pattern(lexe)
  for _, bad in ipairs(IGNORE_EXE_PATTERNS) do
    if lexe:find(bad, 1, true) then return true end
  end
  return false
end

local function is_system_path(lpath)
  if lpath:find("^%a:\\windows\\") then return true end
  for _, pat in ipairs(SYSTEM_PATH_PATTERNS) do
    if lpath:find(pat) then return true end
  end
  return false
end

local function is_tool_publisher(path)
  local company = path and version_string(path, "CompanyName")
  if not company then return false end
  company = company:lower()
  for _, pub in ipairs(TOOL_PUBLISHERS) do
    if company:find(pub, 1, true) then return true end
  end
  return false
end

-- Order matters: your ignore list beats everything, your exe=Folder list beats the
-- built-in non-game list, and the non-game list beats remembered games (so a tool that
-- was wrongly learned in an older version stops triggering).
local function classify(exe, path)
  local lexe = exe:lower()
  if cfg.ignore_exes[lexe] then return false end
  if cfg.exe_map[lexe] then return cfg.exe_map[lexe] end
  if NON_GAMES[lexe] then return false end
  if cfg.learned[lexe] then return cfg.learned[lexe].name end
  if not path then return false end

  local lpath = path:lower()
  for _, pat in ipairs(LIBRARY_PATTERNS) do
    local s, _, p1, p2 = lpath:find(pat)
    if s then
      local folder = path:sub(p1, p2 - 1)
      if IGNORE_FOLDERS[folder:lower()] then return false end
      if has_bad_exe_pattern(lexe) then return false end
      return folder
    end
  end
  return false
end

-- ---------------------------------------------------------------- learned games
local function learned_to_string()
  local keys = {}
  for k in pairs(cfg.learned) do keys[#keys + 1] = k end
  table.sort(keys)
  local lines = {}
  for _, k in ipairs(keys) do lines[#lines + 1] = cfg.learned[k].exe .. "=" .. cfg.learned[k].name end
  return table.concat(lines, "\n")
end

local function learn(c)
  local name = friendly_name(c.path, c.exe)
  cfg.learned[c.exe:lower()] = { exe = c.exe, name = name }
  c.game = name
  if script_settings ~= nil then
    obs.obs_data_set_string(script_settings, "learned", learned_to_string())
  end
  log("Learned new game from fullscreen detection: " .. c.exe .. " -> " .. name)
end

-- ---------------------------------------------------------------- windows
local enum_pid, enum_best, enum_area = 0, nil, -1
local function enum_proc(hwnd, _)
  local pid = ffi.new("DWORD[1]")
  C.GetWindowThreadProcessId(hwnd, pid)
  if pid[0] == enum_pid and C.IsWindowVisible(hwnd) ~= 0 and C.GetWindow(hwnd, 4) == nil then
    local r = ffi.new("RECT")
    C.GetWindowRect(hwnd, r)
    local a = (r.right - r.left) * (r.bottom - r.top)
    if a > enum_area then enum_area, enum_best = a, hwnd end
  end
  return 1
end
jit.off(enum_proc)
local enum_cb = ffi.cast("WNDENUMPROC", enum_proc)

-- pids that own a visible top-level window (minimized counts as visible)
local window_pids = {}
local function collect_proc(hwnd, _)
  if C.IsWindowVisible(hwnd) ~= 0 and C.GetWindow(hwnd, 4) == nil then
    local pid = ffi.new("DWORD[1]")
    C.GetWindowThreadProcessId(hwnd, pid)
    window_pids[tonumber(pid[0])] = true
  end
  return 1
end
jit.off(collect_proc)
local collect_cb = ffi.cast("WNDENUMPROC", collect_proc)

local function refresh_window_pids()
  window_pids = {}
  C.EnumWindows(collect_cb, 0)
end
jit.off(refresh_window_pids)

local function encode(s) return (s:gsub("#", "#22"):gsub(":", "#3A")) end

local function window_string_for(pid, exe)
  enum_pid, enum_best, enum_area = pid, nil, -1
  C.EnumWindows(enum_cb, 0)
  if enum_best == nil then return "::" .. encode(exe), false end
  local tbuf, cbuf = ffi.new("wchar_t[512]"), ffi.new("wchar_t[256]")
  C.GetWindowTextW(enum_best, tbuf, 512)
  C.GetClassNameW(enum_best, cbuf, 256)
  return encode(w2u(tbuf)) .. ":" .. encode(w2u(cbuf)) .. ":" .. encode(exe), true
end
jit.off(window_string_for)

local function foreground()
  local h = C.GetForegroundWindow()
  if h == nil then return nil, nil end
  local pid = ffi.new("DWORD[1]")
  C.GetWindowThreadProcessId(h, pid)
  return h, tonumber(pid[0])
end

local function is_fullscreen(hwnd)
  local mon = C.MonitorFromWindow(hwnd, 2) -- MONITOR_DEFAULTTONEAREST
  if mon == nil then return false end
  local mi = ffi.new("MONITORINFO")
  mi.cbSize = ffi.sizeof("MONITORINFO")
  if C.GetMonitorInfoW(mon, mi) == 0 then return false end
  -- a maximized window can cover a monitor that has no taskbar; that's not a fullscreen game
  if C.IsZoomed(hwnd) ~= 0 then return false end
  local r = ffi.new("RECT")
  if C.GetWindowRect(hwnd, r) == 0 then return false end
  local m = mi.rcMonitor
  return r.left <= m.left and r.top <= m.top and r.right >= m.right and r.bottom >= m.bottom
end

-- Behaviour-based detection for games installed anywhere.
local function check_foreground()
  if not cfg.detect_fs then return nil end
  local hwnd, pid = foreground()
  local c = pid and proc_cache[pid]
  if not c or c.game then cand_pid = nil return nil end

  local lexe = c.exe:lower()
  local lpath = (c.path or ""):lower()
  if cfg.ignore_exes[lexe] or NON_GAMES[lexe] or has_bad_exe_pattern(lexe) then
    cand_pid = nil return nil
  end
  local cls = ffi.new("wchar_t[256]")
  C.GetClassNameW(hwnd, cls, 256)
  local clsname = w2u(cls)
  if clsname == "Progman" or clsname == "WorkerW" or not is_fullscreen(hwnd) then
    cand_pid = nil return nil
  end
  if looks_like_app_shell(c.path) then cand_pid = nil return nil end
  local uses3d, browser, game_libs = inspect_modules(pid)
  if uses3d == false or browser then cand_pid = nil return nil end

  -- Windows components, Microsoft Store apps, driver/peripheral tools: only with game libraries.
  -- Checked once per process (the version-info lookup reads the exe from disk).
  if c.tool == nil then c.tool = is_system_path(lpath) or is_tool_publisher(c.path) end
  if c.tool and not game_libs then cand_pid = nil return nil end

  local t = now_sec()
  if cand_pid ~= pid then cand_pid, cand_since = pid, t return nil end
  -- game libraries: quick confirm. 3D only (or uninspectable, e.g. anti-cheat): must stay
  -- fullscreen in front much longer, which overlays like Snipping Tool never do.
  local need = game_libs and FULLSCREEN_CONFIRM_SEC or FULLSCREEN_UNSURE_SEC
  if t - cand_since < need then return nil end
  cand_pid = nil
  learn(c)
  log(game_libs and "  (game libraries loaded)" or "  (fullscreen 3D for " .. need .. "s, no game libraries seen)")
  return { pid = pid, exe = c.exe, game = c.game }
end

-- ---------------------------------------------------------------- sources
local function retarget(source_name, window_str, is_game_capture)
  local src = obs.obs_get_source_by_name(source_name)
  if src == nil then return end
  local s = obs.obs_data_create()
  if is_game_capture then obs.obs_data_set_string(s, "capture_mode", "window") end
  obs.obs_data_set_string(s, "window", window_str)
  obs.obs_data_set_int(s, "priority", 2)
  obs.obs_source_update(src, s)
  obs.obs_data_release(s)
  obs.obs_source_release(src)
end

local function point_sources_at(pid, exe)
  local win, found = window_string_for(pid, exe)
  retarget(GAME_CAPTURE_NAME, win, true)
  retarget(GAME_AUDIO_NAME, win, false)
  return found
end

local function create_in_scene(scene, id, name, settings_tbl, mixers, fit)
  local existing = obs.obs_get_source_by_name(name)
  if existing ~= nil then obs.obs_source_release(existing) return end
  local s = obs.obs_data_create()
  for k, v in pairs(settings_tbl) do
    if type(v) == "number" then obs.obs_data_set_int(s, k, v)
    elseif type(v) == "boolean" then obs.obs_data_set_bool(s, k, v)
    else obs.obs_data_set_string(s, k, v) end
  end
  local src = obs.obs_source_create(id, name, s, nil)
  obs.obs_data_release(s)
  if src == nil then warn("Could not create source " .. name) return end
  if mixers then obs.obs_source_set_audio_mixers(src, mixers) end
  local item = obs.obs_scene_add(scene, src)
  if fit and item ~= nil then
    local ovi = obs.obs_video_info()
    obs.obs_get_video_info(ovi)
    local b = obs.vec2()
    b.x, b.y = ovi.base_width, ovi.base_height
    obs.obs_sceneitem_set_bounds_type(item, obs.OBS_BOUNDS_SCALE_INNER)
    obs.obs_sceneitem_set_bounds(item, b)
  end
  obs.obs_source_release(src)
  log("Created source: " .. name)
end

local function set_channel_mixers(channel, mixers)
  local src = obs.obs_get_output_source(channel)
  if src ~= nil then
    obs.obs_source_set_audio_mixers(src, mixers)
    obs.obs_source_release(src)
  end
end

local function first_time_setup()
  local scene_src = obs.obs_frontend_get_current_scene()
  if scene_src == nil then return false end
  local scene = obs.obs_scene_from_source(scene_src)
  create_in_scene(scene, "game_capture", GAME_CAPTURE_NAME,
    { capture_mode = "any_fullscreen", priority = 2 }, nil, true)
  create_in_scene(scene, "wasapi_process_output_capture", GAME_AUDIO_NAME,
    { window = "", priority = 2 }, 2, false)
  create_in_scene(scene, "wasapi_process_output_capture", DISCORD_AUDIO_NAME,
    { window = "Discord:Chrome_WidgetWin_1:Discord.exe", priority = 2 }, 4, false)
  obs.obs_source_release(scene_src)
  set_channel_mixers(1, 1)
  set_channel_mixers(3, 1 + 8)
  if script_settings ~= nil then obs.obs_data_set_bool(script_settings, "setup_done", true) end
  log("First-time setup done (sources + audio tracks).")
  return true
end

-- ---------------------------------------------------------------- clips
local function ensure_dir(path)
  local acc = ""
  for part in path:gmatch("[^\\]+") do
    acc = (acc == "") and part or (acc .. "\\" .. part)
    if not acc:match("^%a:$") then C.CreateDirectoryW(u2w(acc), nil) end
  end
end

local function try_moves()
  local remaining = {}
  for _, m in ipairs(pending_moves) do
    if C.MoveFileExW(u2w(m.src), u2w(m.dst), 0x2 + 0x8) ~= 0 then
      log("Clip saved to " .. m.dst)
      toast("saved", "Clip saved", "Clips\\" .. m.folder, true)
    else
      m.tries = m.tries + 1
      if m.tries < 20 then remaining[#remaining + 1] = m
      else
        warn("Gave up moving " .. m.src)
        toast("warn", "Clip saved (not sorted)", "Left in the default recording folder")
      end
    end
  end
  pending_moves = remaining
  if #pending_moves == 0 then obs.timer_remove(try_moves) end
end

local function on_replay_saved()
  local path = obs.obs_frontend_get_last_replay()
  if path == nil or path == "" then return end
  path = path:gsub("/", "\\")
  local game = (active and active.game) or last_game or "Desktop"
  local folder = sanitize(game)
  local dir = cfg.clips_root:gsub("/", "\\"):gsub("\\+$", "") .. "\\" .. folder
  ensure_dir(dir)
  local file = path:match("([^\\]+)$")
  pending_moves[#pending_moves + 1] = { src = path, dst = dir .. "\\" .. file, tries = 0, game = game, folder = folder }
  obs.timer_remove(try_moves)
  obs.timer_add(try_moves, 300)
end

-- Spam-protected save, bound to the hotkey.
local function save_pressed(pressed)
  if not pressed then return end
  local t = now_sec()
  if t - last_save_press < cfg.cooldown then
    log("Save ignored (cooldown)")
    return
  end
  last_save_press = t
  if not obs.obs_frontend_replay_buffer_active() then
    toast("warn", "Replay buffer is off", "Start a game to begin buffering")
    return
  end
  -- instant feedback; turns into "Clip saved" once the file is in its game folder
  toast("saving", "Saving clip…", (active and active.game) or last_game or "")
  obs.obs_frontend_replay_buffer_save()
end

-- ---------------------------------------------------------------- main loop
local function start_rb()
  if not obs.obs_frontend_replay_buffer_active() then
    obs.obs_frontend_replay_buffer_start()
    we_started_rb = true
    log("Replay buffer started")
  end
end

local function stop_rb()
  if we_started_rb and obs.obs_frontend_replay_buffer_active() then
    obs.obs_frontend_replay_buffer_stop()
    log("Replay buffer stopped")
  end
  we_started_rb = false
end

-- "Not a game" hotkey: forget the current detection and never treat that exe as a game again.
local function not_a_game_pressed(pressed)
  if not pressed then return end
  if not active then
    toast("warn", "No game detected", "Nothing to ignore")
    return
  end
  local exe, game, lexe = active.exe, active.game, active.exe:lower()
  cfg.ignore_exes[lexe] = true
  cfg.learned[lexe] = nil
  for _, c in pairs(proc_cache) do
    if c.exe:lower() == lexe then c.game = false end
  end
  if script_settings ~= nil then
    local ign = obs.obs_data_get_string(script_settings, "ignore") or ""
    if ign ~= "" and not ign:match("\n$") then ign = ign .. "\n" end
    obs.obs_data_set_string(script_settings, "ignore", ign .. exe)
    obs.obs_data_set_string(script_settings, "learned", learned_to_string())
  end
  log("Marked as not a game: " .. exe .. " (" .. game .. ")")
  active, missing_since, last_game = nil, nil, nil
  stop_rb()
  toast("warn", "Ignored " .. exe, "Won't be treated as a game again")
end

local function poll()
  if not setup_done then setup_done = first_time_setup() end

  local procs = list_processes()
  refresh_window_pids()
  local alive, games = {}, {}
  for _, p in ipairs(procs) do
    alive[p.pid] = true
    local c = proc_cache[p.pid]
    if c == nil or c.exe ~= p.exe then
      local path = process_path(p.pid)
      c = { exe = p.exe, path = path, game = classify(p.exe, path) }
      proc_cache[p.pid] = c
    end
    -- Games have a window. Background processes (launcher services, updaters, tray tools)
    -- don't count. The active game is kept while alive, so loading screens and
    -- fullscreen/windowed switches that briefly drop the window don't stop the buffer.
    if c.game and (window_pids[p.pid] or (active and active.pid == p.pid)) then
      games[#games + 1] = { pid = p.pid, exe = c.exe, game = c.game }
    end
  end
  for pid in pairs(proc_cache) do if not alive[pid] then proc_cache[pid] = nil end end

  local learned_now = check_foreground()
  if learned_now then games[#games + 1] = learned_now end

  local chosen = nil
  if active then
    for _, g in ipairs(games) do if g.pid == active.pid then chosen = active end end
  end
  if not chosen and #games > 0 then
    local _, fg = foreground()
    chosen = games[1]
    for _, g in ipairs(games) do if g.pid == fg then chosen = g end end
  end

  if chosen then
    missing_since = nil
    if chosen ~= active then
      active = { pid = chosen.pid, exe = chosen.exe, game = chosen.game, window_found = false }
      last_game = active.game
      log("Game detected: " .. active.game .. " (" .. active.exe .. ")")
    end
    if not active.window_found then
      active.window_found = point_sources_at(active.pid, active.exe)
    end
    start_rb()
  elseif active then
    missing_since = missing_since or now_sec()
    if now_sec() - missing_since >= cfg.grace_sec then
      log("Game closed: " .. active.game)
      active, missing_since = nil, nil
      stop_rb()
    end
  end
end

local function rb_seconds()
  local ok, secs = pcall(function()
    local pc = obs.obs_frontend_get_profile_config()
    local mode = obs.config_get_string(pc, "Output", "Mode")
    return obs.config_get_int(pc, mode == "Advanced" and "AdvOut" or "SimpleOutput", "RecRBTime")
  end)
  return (ok and secs and secs > 0) and secs or nil
end

local function on_event(event)
  if event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVED then
    on_replay_saved()
  elseif event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STARTED then
    local secs = rb_seconds()
    local sub = (active and active.game or "Manual start") ..
                (secs and ("  ·  keeping the last " .. secs .. "s") or "")
    toast("start", "Replay buffer on", sub)
  elseif event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPED then
    we_started_rb = false
    toast("stop", "Replay buffer off", last_game and (last_game .. " closed") or "")
  end
end

-- ---------------------------------------------------------------- OBS hooks
local function parse_lines(text, fn)
  for line in ((text or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    line = trim(line)
    if line ~= "" then fn(line) end
  end
end

function script_description()
  return [[<b>Game-Aware Replay Buffer</b><br>
Starts the replay buffer while a game runs, files clips into a folder per game,
shows a toast on start / stop / save and ignores repeat presses of the save hotkey.<br>
Save hotkey: <i>Settings → Hotkeys → "Save Replay (game clip)"</i> (default Ctrl+Shift+S).<br>
Tracks: 1 = full mix, 2 = game, 3 = Discord, 4 = mic.]]
end

function script_properties()
  local p = obs.obs_properties_create()
  obs.obs_properties_add_path(p, "clips_root", "Clips folder", obs.OBS_PATH_DIRECTORY, nil, nil)
  obs.obs_properties_add_int(p, "cooldown", "Ignore repeat saves for (seconds)", 0, 120, 1)
  obs.obs_properties_add_bool(p, "toasts", "Show on-screen toasts")
  obs.obs_properties_add_bool(p, "sounds", "Play sounds")
  obs.obs_properties_add_bool(p, "detect_fs", "Detect games anywhere (fullscreen + 3D)")
  obs.obs_properties_add_text(p, "exe_map", "Game names (exe=Folder, one per line)", obs.OBS_TEXT_MULTILINE)
  obs.obs_properties_add_text(p, "learned", "Auto-detected games (edit or delete lines)", obs.OBS_TEXT_MULTILINE)
  obs.obs_properties_add_text(p, "ignore", "Never treat as game (exe, one per line)", obs.OBS_TEXT_MULTILINE)
  obs.obs_properties_add_int(p, "grace_sec", "Seconds to wait after game closes", 0, 300, 1)
  return p
end

function script_defaults(s)
  obs.obs_data_set_default_string(s, "clips_root", cfg.clips_root)
  obs.obs_data_set_default_string(s, "exe_map", DEFAULT_MAP)
  obs.obs_data_set_default_string(s, "ignore", DEFAULT_IGNORE)
  obs.obs_data_set_default_string(s, "learned", "")
  obs.obs_data_set_default_int(s, "grace_sec", 15)
  obs.obs_data_set_default_int(s, "cooldown", 8)
  obs.obs_data_set_default_bool(s, "toasts", true)
  obs.obs_data_set_default_bool(s, "sounds", true)
  obs.obs_data_set_default_bool(s, "detect_fs", true)
end

function script_update(s)
  script_settings = s
  cfg.clips_root = obs.obs_data_get_string(s, "clips_root")
  cfg.grace_sec  = obs.obs_data_get_int(s, "grace_sec")
  cfg.cooldown   = obs.obs_data_get_int(s, "cooldown")
  cfg.toasts     = obs.obs_data_get_bool(s, "toasts")
  cfg.sounds     = obs.obs_data_get_bool(s, "sounds")
  cfg.detect_fs  = obs.obs_data_get_bool(s, "detect_fs")
  cfg.exe_map, cfg.ignore_exes, cfg.learned = {}, {}, {}
  parse_lines(obs.obs_data_get_string(s, "exe_map"), function(line)
    local k, v = line:match("^(.-)%s*=%s*(.-)$")
    if k and k ~= "" and v ~= "" then cfg.exe_map[k:lower()] = v end
  end)
  local dropped = {}
  parse_lines(obs.obs_data_get_string(s, "learned"), function(line)
    local k, v = line:match("^(.-)%s*=%s*(.-)$")
    if k and k ~= "" and v ~= "" then
      -- drop tools an older version wrongly learned (e.g. Snipping Tool)
      if NON_GAMES[k:lower()] then dropped[#dropped + 1] = k
      else cfg.learned[k:lower()] = { exe = k, name = v } end
    end
  end)
  if #dropped > 0 then
    obs.obs_data_set_string(s, "learned", learned_to_string())
    log("Removed non-games from auto-detected list: " .. table.concat(dropped, ", "))
  end
  parse_lines(obs.obs_data_get_string(s, "ignore"), function(line)
    cfg.ignore_exes[line:lower()] = true
  end)
  proc_cache = {}
  setup_done = setup_done or obs.obs_data_get_bool(s, "setup_done")
end

function script_save(s)
  if hotkey_id ~= obs.OBS_INVALID_HOTKEY_ID then
    local arr = obs.obs_hotkey_save(hotkey_id)
    obs.obs_data_set_array(s, "save_hotkey", arr)
    obs.obs_data_array_release(arr)
  end
  if notgame_id ~= obs.OBS_INVALID_HOTKEY_ID then
    local arr = obs.obs_hotkey_save(notgame_id)
    obs.obs_data_set_array(s, "notgame_hotkey", arr)
    obs.obs_data_array_release(arr)
  end
end

function script_load(s)
  script_settings = s
  hotkey_id = obs.obs_hotkey_register_frontend("game_replay_buffer.save",
    "Save Replay (game clip)", save_pressed)
  notgame_id = obs.obs_hotkey_register_frontend("game_replay_buffer.not_a_game",
    "Not a game (stop buffer + ignore this program)", not_a_game_pressed)
  local ng = obs.obs_data_get_array(s, "notgame_hotkey")
  if ng ~= nil then
    obs.obs_hotkey_load(notgame_id, ng)
    obs.obs_data_array_release(ng)
  end

  local arr
  if obs.obs_data_get_bool(s, "hotkey_init") then
    arr = obs.obs_data_get_array(s, "save_hotkey")
  else
    arr = obs.obs_data_array_create()
    local k = obs.obs_data_create()
    obs.obs_data_set_string(k, "key", "OBS_KEY_S")
    obs.obs_data_set_bool(k, "control", true)
    obs.obs_data_set_bool(k, "shift", true)
    obs.obs_data_array_push_back(arr, k)
    obs.obs_data_release(k)
    obs.obs_data_set_bool(s, "hotkey_init", true)
  end
  if arr ~= nil then
    obs.obs_hotkey_load(hotkey_id, arr)
    obs.obs_data_array_release(arr)
  end

  obs.obs_frontend_add_event_callback(on_event)
  obs.timer_add(poll, cfg.poll_ms)
  start_toast_server()
  log("Game-Aware Replay Buffer loaded")
end

function script_unload()
  obs.timer_remove(poll)
  obs.timer_remove(try_moves)
  obs.timer_remove(flush_toasts)
  pipe_write("quit")
  if enum_cb then enum_cb:free() enum_cb = nil end
  if collect_cb then collect_cb:free() collect_cb = nil end
end
