"""Start Live Translator 2 on this PC without taking the keyboard, and list its windows.

Usage, from the repository root:
  py -3.12 -I -X utf8 app/tool/win_app.py list     the app's processes and windows (read-only)
  py -3.12 -I -X utf8 app/tool/win_app.py start    start the release build shown but not activated

The start is for the coordinator's own silent device check: the window appears without
becoming the active window, so whatever the owner is typing in keeps the keyboard.
"""
import ctypes
import ctypes.wintypes as wt
import pathlib
import subprocess
import sys
import time

user32 = ctypes.windll.user32
ROOT = pathlib.Path(__file__).resolve().parents[2]
EXE = ROOT / "app" / "build" / "windows" / "x64" / "runner" / "Release" / "live_translator_2.exe"
SW_SHOWNOACTIVATE = 4


def app_pids():
    out = subprocess.run(
        ["tasklist", "/FI", "IMAGENAME eq live_translator_2.exe", "/FO", "CSV", "/NH"],
        capture_output=True, text=True).stdout
    pids = []
    for line in out.splitlines():
        parts = [p.strip('"') for p in line.split('","')]
        if len(parts) > 1 and parts[1].isdigit():
            pids.append(int(parts[1]))
    return pids


def list_windows():
    pids = app_pids()
    print("processes:", pids)
    rows = []

    @ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
    def each(hwnd, _):
        pid = wt.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value in pids and user32.IsWindowVisible(hwnd):
            title = ctypes.create_unicode_buffer(200)
            user32.GetWindowTextW(hwnd, title, 200)
            cls = ctypes.create_unicode_buffer(200)
            user32.GetClassNameW(hwnd, cls, 200)
            rect = wt.RECT()
            user32.GetWindowRect(hwnd, ctypes.byref(rect))
            rows.append((pid.value, hwnd, bool(user32.IsIconic(hwnd)), rect.left, rect.top,
                         rect.right - rect.left, rect.bottom - rect.top, cls.value, title.value))
        return True

    user32.EnumWindows(each, 0)
    for r in rows:
        print("pid=%d hwnd=%d minimized=%s at=%d,%d size=%dx%d class=%s title=%s" % r)
    print("active window hwnd:", user32.GetForegroundWindow())


def start():
    if app_pids():
        print("already running; not started again")
        return
    info = subprocess.STARTUPINFO()
    info.dwFlags = subprocess.STARTF_USESHOWWINDOW
    info.wShowWindow = SW_SHOWNOACTIVATE
    before = user32.GetForegroundWindow()
    proc = subprocess.Popen([str(EXE)], cwd=str(ROOT), startupinfo=info)
    print("started pid", proc.pid, "active window before:", before)
    # The Flutter runner activates its window all the same (seen 8 Dec 2026). So: watch for the
    # window, and the moment it is the active one, minimize it (Windows then gives the keyboard
    # back to the window that had it), show it again without activating, and put it behind the rest.
    # It must not stay minimized: Flutter draws no frames then.
    for _ in range(400):
        time.sleep(0.03)
        hwnd = user32.FindWindowW("FLUTTER_RUNNER_WIN32_WINDOW", "Live Translator 2")
        if hwnd and user32.IsWindowVisible(hwnd) and user32.GetForegroundWindow() == hwnd:
            user32.ShowWindow(hwnd, 6)
            time.sleep(0.3)
            user32.ShowWindow(hwnd, SW_SHOWNOACTIVATE)
            user32.SetWindowPos(hwnd, 1, 0, 0, 0, 0, 0x0010 | 0x0002 | 0x0001)
            print("window", hwnd, "put behind; active window now:", user32.GetForegroundWindow())
            return
    print("the window did not become the active one within 12 s; nothing changed")


if __name__ == "__main__":
    what = sys.argv[1] if len(sys.argv) > 1 else "list"
    if what == "start":
        start()
    else:
        list_windows()
