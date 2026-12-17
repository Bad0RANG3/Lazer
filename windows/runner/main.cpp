#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdint>
#include <cwchar>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr wchar_t kMainWindowTitle[] = L"lazer_nextgen";
constexpr wchar_t kMainWindowProperty[] = L"LazerNextGenMainWindow";
constexpr wchar_t kFallbackMutexName[] = L"Local\\LazerSingleInstance";
constexpr wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

std::wstring GetExecutablePath() {
  std::vector<wchar_t> path(260);
  for (;;) {
    const DWORD length =
        ::GetModuleFileNameW(nullptr, path.data(),
                              static_cast<DWORD>(path.size()));
    if (length == 0) {
      return std::wstring();
    }
    if (length < path.size() - 1) {
      return std::wstring(path.data(), length);
    }
    if (path.size() >= 32768) {
      return std::wstring();
    }
    path.resize(path.size() * 2);
  }
}

std::wstring BuildMutexName(const std::wstring& executable_path) {
  if (executable_path.empty()) {
    return kFallbackMutexName;
  }

  // GetModuleFileNameW returns the loaded executable path, so launches made
  // through a shortcut or a symlink use the same name while separate copies
  // installed in different directories do not block one another.
  std::uint64_t hash = 1469598103934665603ULL;
  for (wchar_t character : executable_path) {
    wchar_t normalized = character;
    if (normalized >= L'A' && normalized <= L'Z') {
      normalized = static_cast<wchar_t>(normalized + (L'a' - L'A'));
    }
    hash ^= static_cast<std::uint16_t>(normalized);
    hash *= 1099511628211ULL;
  }

  wchar_t name[64];
  const int result = _snwprintf_s(
      name, sizeof(name) / sizeof(name[0]), _TRUNCATE,
      L"Local\\LazerSingleInstance_%016llX",
      static_cast<unsigned long long>(hash));
  if (result < 0) {
    return kFallbackMutexName;
  }
  return std::wstring(name);
}

bool IsSameExecutable(HWND window, const std::wstring& expected_path) {
  if (expected_path.empty()) {
    return true;
  }

  DWORD process_id = 0;
  if (::GetWindowThreadProcessId(window, &process_id) == 0 ||
      process_id == 0) {
    return false;
  }

  HANDLE process =
      ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process_id);
  if (process == nullptr) {
    return false;
  }

  wchar_t process_path[32768];
  DWORD process_path_length =
      static_cast<DWORD>(sizeof(process_path) / sizeof(process_path[0]));
  const BOOL queried = ::QueryFullProcessImageNameW(
      process, 0, process_path, &process_path_length);
  ::CloseHandle(process);
  if (!queried) {
    return false;
  }

  if (process_path_length >=
      sizeof(process_path) / sizeof(process_path[0])) {
    return false;
  }

  const std::wstring actual_path(process_path, process_path_length);
  return ::CompareStringOrdinal(expected_path.c_str(), -1, actual_path.c_str(),
                                -1, TRUE) == CSTR_EQUAL;
}

struct MainWindowSearch {
  const std::wstring* executable_path;
  bool property_only;
  HWND result = nullptr;
};

BOOL CALLBACK FindMainWindowCallback(HWND window, LPARAM parameter) {
  auto* search = reinterpret_cast<MainWindowSearch*>(parameter);
  if (search == nullptr || !::IsWindow(window)) {
    return TRUE;
  }

  wchar_t class_name[256];
  const int class_length =
      ::GetClassNameW(window, class_name,
                      static_cast<int>(sizeof(class_name) /
                                       sizeof(class_name[0])));
  if (class_length <= 0 ||
      ::CompareStringOrdinal(class_name, class_length, kWindowClassName, -1,
                             FALSE) != CSTR_EQUAL) {
    return TRUE;
  }

  if (!IsSameExecutable(window, *search->executable_path)) {
    return TRUE;
  }

  const bool has_main_property =
      ::GetPropW(window, kMainWindowProperty) != nullptr;
  wchar_t title[256];
  const int title_length =
      ::GetWindowTextW(window, title,
                       static_cast<int>(sizeof(title) / sizeof(title[0])));
  const bool has_main_title =
      title_length > 0 &&
      ::CompareStringOrdinal(title, title_length, kMainWindowTitle, -1,
                             FALSE) == CSTR_EQUAL;

  // The property identifies windows created by this runner. The title is a
  // compatibility fallback for an instance started before this marker was
  // added and for the short interval before SetPropW runs.
  if ((!has_main_property && search->property_only) ||
      (!has_main_property && !has_main_title)) {
    return TRUE;
  }

  search->result = window;
  return FALSE;
}

HWND FindExistingMainWindow(const std::wstring& executable_path) {
  MainWindowSearch search{&executable_path, true};
  ::EnumWindows(FindMainWindowCallback,
                reinterpret_cast<LPARAM>(&search));
  if (search.result != nullptr) {
    return search.result;
  }

  search.property_only = false;
  ::EnumWindows(FindMainWindowCallback,
                reinterpret_cast<LPARAM>(&search));
  return search.result;
}

void ActivateMainWindow(HWND window) {
  if (window == nullptr || !::IsWindow(window)) {
    return;
  }
  if (::IsIconic(window)) {
    ::ShowWindow(window, SW_RESTORE);
  } else {
    ::ShowWindow(window, SW_SHOW);
  }
  ::BringWindowToTop(window);
  ::SetForegroundWindow(window);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  const bool is_multi_window_child =
      !command_line_arguments.empty() &&
      command_line_arguments.front() == "multi_window";

  HANDLE single_instance_mutex = nullptr;
  bool owns_single_instance_mutex = false;
  const std::wstring executable_path = GetExecutablePath();

  if (!is_multi_window_child) {
    const std::wstring mutex_name = BuildMutexName(executable_path);
    single_instance_mutex =
        ::CreateMutexW(nullptr, TRUE, mutex_name.c_str());
    if (single_instance_mutex == nullptr) {
      return EXIT_FAILURE;
    }

    const DWORD mutex_error = ::GetLastError();
    owns_single_instance_mutex = mutex_error != ERROR_ALREADY_EXISTS;
    if (!owns_single_instance_mutex) {
      // A normal second launch should activate the already-created main
      // window. During shutdown the window may already be gone while the
      // first process still owns the mutex, so briefly allow that process to
      // finish and take ownership if it exits.
      constexpr DWORD kStartupWaitMilliseconds = 5000;
      constexpr DWORD kPollMilliseconds = 50;
      const DWORD poll_count =
          kStartupWaitMilliseconds / kPollMilliseconds;
      for (DWORD attempt = 0; attempt < poll_count; ++attempt) {
        HWND existing_window = FindExistingMainWindow(executable_path);
        if (existing_window != nullptr) {
          ActivateMainWindow(existing_window);
          ::CloseHandle(single_instance_mutex);
          return EXIT_SUCCESS;
        }

        const DWORD wait_result =
            ::WaitForSingleObject(single_instance_mutex, kPollMilliseconds);
        if (wait_result == WAIT_OBJECT_0 || wait_result == WAIT_ABANDONED) {
          owns_single_instance_mutex = true;
          break;
        }
        if (wait_result != WAIT_TIMEOUT) {
          break;
        }
      }

      if (!owns_single_instance_mutex) {
        ::CloseHandle(single_instance_mutex);
        return EXIT_FAILURE;
      }
    }
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins. Only call CoUninitialize when this call established a COM
  // initialization for the current thread.
  const HRESULT com_result =
      ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  const bool com_initialized = SUCCEEDED(com_result);

  int exit_code = EXIT_SUCCESS;
  {
    flutter::DartProject project(L"data");
    project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

    FlutterWindow window(project);
    Win32Window::Point origin(10, 10);
    Win32Window::Size size(1280, 720);
    if (!window.Create(kMainWindowTitle, origin, size)) {
      exit_code = EXIT_FAILURE;
    } else {
      if (!is_multi_window_child) {
        // Mark only the primary window. desktop_multi_window children use the
        // same Win32 class but must never be treated as the primary instance.
        ::SetPropW(window.GetHandle(), kMainWindowProperty,
                   reinterpret_cast<HANDLE>(static_cast<INT_PTR>(1)));
      }
      window.SetQuitOnClose(true);

      MSG message;
      int message_result = 0;
      while ((message_result = ::GetMessage(&message, nullptr, 0, 0)) > 0) {
        ::TranslateMessage(&message);
        ::DispatchMessage(&message);
      }
      if (message_result == -1) {
        exit_code = EXIT_FAILURE;
      }
    }
  }

  if (com_initialized) {
    ::CoUninitialize();
  }
  if (single_instance_mutex != nullptr) {
    if (owns_single_instance_mutex) {
      ::ReleaseMutex(single_instance_mutex);
    }
    ::CloseHandle(single_instance_mutex);
  }
  return exit_code;
}
