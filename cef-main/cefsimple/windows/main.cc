#include <windows.h>
#include <shlobj.h>
#include <shlwapi.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cwctype>
#include <filesystem>
#include <fstream>
#include <functional>
#include <list>
#include <map>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_parser.h"
#include "include/cef_sandbox_win.h"
#include "include/cef_task.h"
#include "include/cef_version_info.h"
#include "resource.h"

extern "C" IMAGE_DOS_HEADER __ImageBase;
namespace fs = std::filesystem;

namespace {

void Message(const std::wstring& text, bool error = false) {
  MessageBoxW(nullptr, text.c_str(), L"Thingy2",
              MB_OK | (error ? MB_ICONERROR : MB_ICONINFORMATION));
}

std::wstring Wide(const std::string& value) {
  return CefString(value).ToWString();
}

std::string Utf8(const std::wstring& value) {
  return CefString(value).ToString();
}

bool IsWebURL(const std::string& url) {
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return false;
  const std::string scheme = CefString(&parts.scheme).ToString();
  return (scheme == "http" || scheme == "https") &&
         !CefString(&parts.host).empty() && CefString(&parts.username).empty() &&
         CefString(&parts.password).empty() &&
         url.find_first_of("\r\n") == std::string::npos;
}

fs::path DataDirectory() {
  PWSTR home = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_Profile, 0, nullptr, &home))) {
    Message(L"Could not determine your home directory.", true);
    return {};
  }
  fs::path result = fs::path(home) / L"Thingy2_Data";
  CoTaskMemFree(home);
  std::error_code error;
  fs::create_directories(result, error);
  if (error) {
    Message(L"Could not create the data directory: " + result.wstring(), true);
    return {};
  }
  return result;
}

bool SaveFile(const fs::path& path, const std::string& contents) {
  if (path.empty()) {
    Message(L"The data directory is unavailable.", true);
    return false;
  }
  fs::path temp = path;
  temp += L".tmp";
  std::ofstream file(temp, std::ios::binary | std::ios::trunc);
  file.write(contents.data(), static_cast<std::streamsize>(contents.size()));
  file.close();
  if (!file || !MoveFileExW(temp.c_str(), path.c_str(),
                            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
    Message(L"Could not save " + path.wstring(), true);
    return false;
  }
  return true;
}

class Storage {
 public:
  explicit Storage(const fs::path& dir)
      : shortcuts_path_(dir.empty() ? fs::path() : dir / L"shortcuts.txt"),
        bookmarks_path_(dir.empty() ? fs::path() : dir / L"bookmarks.txt") {
    shortcuts_['P'] = "https://tigeedev.org";
    Load();
  }

  void Load() {
    Read(shortcuts_path_, [this](const std::vector<std::string>& lines) {
      std::map<char, std::string> loaded;
      for (const auto& line : lines) {
        if (line.size() > 2 && line[1] == '=') {
          char key = static_cast<char>(std::toupper(static_cast<unsigned char>(line[0])));
          if (key >= 'A' && key <= 'Z') loaded[key] = line.substr(2);
        }
      }
      shortcuts_ = std::move(loaded);
    });
    Read(bookmarks_path_, [this](const std::vector<std::string>& lines) {
      bookmarks_ = lines;
    });
  }

  std::string Shortcut(char key) const {
    auto it = shortcuts_.find(key);
    return it == shortcuts_.end() ? "" : it->second;
  }

  std::string Bookmark(size_t index) const {
    return index < bookmarks_.size() ? bookmarks_[index] : "";
  }

  std::wstring Describe() const {
    std::wstring result;
    for (const auto& [key, url] : shortcuts_) {
      result += L"Ctrl+";
      result += static_cast<wchar_t>(key);
      result += L"  " + Wide(url) + L"\r\n";
    }
    return result.empty() ? L"None" : result;
  }

  void Set(char key, const std::string& url) {
    auto updated = shortcuts_;
    if (url.empty()) updated.erase(key);
    else updated[key] = url;
    std::ostringstream data;
    for (const auto& [letter, target] : updated) data << letter << '=' << target << '\n';
    if (SaveFile(shortcuts_path_, data.str())) shortcuts_ = std::move(updated);
  }

  void AddBookmark(const std::string& url) {
    if (url.empty() || url.find_first_of("\r\n") != std::string::npos ||
        std::find(bookmarks_.begin(), bookmarks_.end(), url) != bookmarks_.end()) return;
    auto updated = bookmarks_;
    updated.push_back(url);
    std::ostringstream data;
    for (const auto& item : updated) data << item << '\n';
    if (SaveFile(bookmarks_path_, data.str())) bookmarks_ = std::move(updated);
  }

 private:
  static void Read(const fs::path& path,
                   const std::function<void(const std::vector<std::string>&)>& apply) {
    if (path.empty()) return;
    std::ifstream file(path, std::ios::binary);
    if (!file) {
      std::error_code error;
      if (fs::exists(path, error) || error) Message(L"Could not read " + path.wstring(), true);
      return;
    }
    std::vector<std::string> lines;
    std::string line;
    while (std::getline(file, line)) {
      if (!line.empty() && line.back() == '\r') line.pop_back();
      if (!line.empty()) lines.push_back(line);
    }
    if (file.bad()) Message(L"Could not read " + path.wstring(), true);
    else apply(lines);
  }

  fs::path shortcuts_path_;
  fs::path bookmarks_path_;
  std::map<char, std::string> shortcuts_;
  std::vector<std::string> bookmarks_;
};

class FunctionTask : public CefTask {
 public:
  explicit FunctionTask(std::function<void()> function) : function_(std::move(function)) {}
  void Execute() override { function_(); }
 private:
  std::function<void()> function_;
  IMPLEMENT_REFCOUNTING(FunctionTask);
};

// Quote a single argument according to the Windows command-line parsing rules.
std::wstring Quote(const std::wstring& value) {
  std::wstring result = L"\"";
  size_t slashes = 0;
  for (wchar_t c : value) {
    if (c == L'\\') {
      ++slashes;
    } else {
      result.append(c == L'"' ? 2 * slashes + 1 : slashes, L'\\');
      slashes = 0;
      result += c;
    }
  }
  result.append(2 * slashes, L'\\');
  return result + L"\"";
}

std::wstring ControlText(HWND dialog, int id) {
  const int length = GetWindowTextLengthW(GetDlgItem(dialog, id));
  std::wstring result(static_cast<size_t>(length) + 1, L'\0');
  GetDlgItemTextW(dialog, id, result.data(), length + 1);
  result.resize(static_cast<size_t>(length));
  return result;
}

struct DialogData {
  Storage* storage;
  char key = 0;
  std::string url;
};

INT_PTR CALLBACK SettingsDialog(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam) {
  auto* data = reinterpret_cast<DialogData*>(GetWindowLongPtrW(dialog, DWLP_USER));
  if (message == WM_INITDIALOG) {
    data = reinterpret_cast<DialogData*>(lparam);
    SetWindowLongPtrW(dialog, DWLP_USER, reinterpret_cast<LONG_PTR>(data));
    SetDlgItemTextW(dialog, IDC_BINDINGS, data->storage->Describe().c_str());
    SendDlgItemMessageW(dialog, IDC_KEY, EM_SETLIMITTEXT, 1, 0);
    return TRUE;
  }
  if (message != WM_COMMAND || !data) return FALSE;
  const int id = LOWORD(wparam);
  if (id == IDCANCEL || id == IDC_DOWNLOAD) {
    EndDialog(dialog, id);
    return TRUE;
  }
  if (id != IDOK && id != IDC_REMOVE) return FALSE;
  std::wstring key = ControlText(dialog, IDC_KEY);
  if (key.size() != 1 || !((key[0] >= L'A' && key[0] <= L'Z') ||
                           (key[0] >= L'a' && key[0] <= L'z'))) {
    Message(L"Enter one letter from A to Z.", true);
    return TRUE;
  }
  data->key = static_cast<char>(towupper(key[0]));
  if (data->key == 'Q') {
    Message(L"Ctrl+Q is reserved for opening this menu.", true);
    return TRUE;
  }
  data->url = Utf8(ControlText(dialog, IDC_URL));
  if (id == IDOK && !IsWebURL(data->url)) {
    Message(L"Enter a valid HTTP or HTTPS URL without credentials.", true);
    return TRUE;
  }
  EndDialog(dialog, id);
  return TRUE;
}

struct DownloadResult {
  DWORD exit_code = 1;
  std::string output;
};

DownloadResult RunDownloader(const std::wstring& url, const fs::path& destination,
                             const fs::path& script) {
  DownloadResult result;
  wchar_t launcher[32768];
  if (!SearchPathW(nullptr, L"py.exe", nullptr, 32768, launcher, nullptr)) {
    result.output = "Python launcher not found. Install Python 3 and the Windows Python launcher.";
    return result;
  }
  SECURITY_ATTRIBUTES security{sizeof(security), nullptr, TRUE};
  HANDLE read_pipe = nullptr;
  HANDLE write_pipe = nullptr;
  if (!CreatePipe(&read_pipe, &write_pipe, &security, 0)) {
    result.output = "Could not create the downloader output pipe.";
    return result;
  }
  SetHandleInformation(read_pipe, HANDLE_FLAG_INHERIT, 0);
  std::wstring command = Quote(launcher) + L" -3 " + Quote(script.wstring()) +
                         L" " + Quote(url) + L" " + Quote(destination.wstring());
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  startup.dwFlags = STARTF_USESTDHANDLES;
  startup.hStdOutput = write_pipe;
  startup.hStdError = write_pipe;
  startup.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
  PROCESS_INFORMATION process{};
  const BOOL started = CreateProcessW(launcher, command.data(), nullptr, nullptr, TRUE,
                                      CREATE_NO_WINDOW, nullptr, nullptr, &startup, &process);
  CloseHandle(write_pipe);
  if (!started) {
    CloseHandle(read_pipe);
    result.output = "Could not start Python. Check that Python 3 is installed.";
    return result;
  }
  char buffer[4096];
  DWORD count = 0;
  while (ReadFile(read_pipe, buffer, sizeof(buffer), &count, nullptr) && count) {
    result.output.append(buffer, count);
  }
  CloseHandle(read_pipe);
  WaitForSingleObject(process.hProcess, INFINITE);
  GetExitCodeProcess(process.hProcess, &result.exit_code);
  CloseHandle(process.hThread);
  CloseHandle(process.hProcess);
  return result;
}

class BrowserHandler : public CefClient,
                       public CefLifeSpanHandler,
                       public CefKeyboardHandler {
 public:
  BrowserHandler() : data_dir_(DataDirectory()), storage_(data_dir_) {}
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    browsers_.push_back(browser);
  }
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    browsers_.remove_if([&browser](const CefRefPtr<CefBrowser>& item) {
      return item->IsSame(browser);
    });
    if (browsers_.empty()) CefQuitMessageLoop();
  }
  void JoinDownloads() {
    for (auto& thread : downloads_) if (thread.joinable()) thread.join();
  }
  bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser, const CefKeyEvent& event,
                     CefEventHandle, bool*) override {
    if (event.type != KEYEVENT_RAWKEYDOWN) return false;
    const bool ctrl = (event.modifiers & EVENTFLAG_CONTROL_DOWN) != 0;
    const bool alt = (event.modifiers & EVENTFLAG_ALT_DOWN) != 0;
    const bool shift = (event.modifiers & EVENTFLAG_SHIFT_DOWN) != 0;
    const bool command = (event.modifiers & EVENTFLAG_COMMAND_DOWN) != 0;
    const int key = event.windows_key_code;
    const auto now = std::chrono::steady_clock::now();
    if (awaiting_menu_) {
      if (ctrl && key == 'Q' && (event.modifiers & EVENTFLAG_IS_REPEAT)) return true;
      awaiting_menu_ = false;
      if (now < deadline_ && key == 'P' && !alt && !shift && !command) {
        CefRefPtr<BrowserHandler> self(this);
        if (!CefPostTask(TID_UI, new FunctionTask([self, browser]() {
              if (browser->IsValid()) self->ShowSettings(browser);
            }))) Message(L"Could not open shortcut settings.", true);
        return true;
      }
    }
    if (ctrl && !alt && !shift && !command) {
      if (key == 'Q') {
        awaiting_menu_ = true;
        deadline_ = now + std::chrono::seconds(3);
        return true;
      }
      if (key >= 'A' && key <= 'Z') return Navigate(browser, storage_.Shortcut(static_cast<char>(key)));
    }
    if (!ctrl || !alt || command) return false;
    auto frame = browser->GetMainFrame();
    if (shift && key >= 'A' && key <= 'Z') {
      if (key == 'Q') Message(L"Ctrl+Q is reserved for settings.", true);
      else if (frame && IsWebURL(frame->GetURL().ToString()))
        storage_.Set(static_cast<char>(key), frame->GetURL().ToString());
      else Message(L"Open an HTTP or HTTPS page first.", true);
      return true;
    }
    if (shift) return false;
    if (key == 0xDB) { if (browser->CanGoBack()) browser->GoBack(); return true; }
    if (key == 0xDD) { if (browser->CanGoForward()) browser->GoForward(); return true; }
    if (key == 'R') { storage_.Load(); browser->Reload(); return true; }
    if (key == 'B') { if (frame) storage_.AddBookmark(frame->GetURL().ToString()); return true; }
    if (key == 'S') { if (frame) Download(frame->GetURL().ToString()); return true; }
    if (key >= '1' && key <= '9') {
      Navigate(browser, storage_.Bookmark(static_cast<size_t>(key - '1')));
      return true;
    }
    if (key >= 'A' && key <= 'Z') return Navigate(browser, storage_.Shortcut(static_cast<char>(key)));
    return false;
  }

 private:
  static bool Navigate(CefRefPtr<CefBrowser> browser, const std::string& url) {
    auto frame = browser->GetMainFrame();
    if (!frame || url.empty()) return false;
    frame->LoadURL(url);
    return true;
  }

  void ShowSettings(CefRefPtr<CefBrowser> browser) {
    DialogData data{&storage_};
    auto module = reinterpret_cast<HINSTANCE>(&__ImageBase);
    const INT_PTR result = DialogBoxParamW(module, MAKEINTRESOURCEW(IDD_SETTINGS),
                                           nullptr, SettingsDialog,
                                           reinterpret_cast<LPARAM>(&data));
    if (result == -1) Message(L"Could not open shortcut settings.", true);
    else if (result == IDOK) storage_.Set(data.key, data.url);
    else if (result == IDC_REMOVE) storage_.Set(data.key, "");
    else if (result == IDC_DOWNLOAD && browser->IsValid()) {
      auto frame = browser->GetMainFrame();
      if (frame) Download(frame->GetURL().ToString());
    }
  }

  void Download(const std::string& url) {
    if (!IsWebURL(url) || data_dir_.empty()) {
      Message(L"Open an HTTP or HTTPS site and check the data directory.", true);
      return;
    }
    if (MessageBoxW(nullptr,
        L"Download up to 50 same-origin pages and 500 assets (100 MB total)? "
        L"Login sessions, external resources and dynamic content are not included.",
        L"Download website", MB_OKCANCEL | MB_ICONQUESTION) != IDOK) return;
    wchar_t exe[32768];
    DWORD length = GetModuleFileNameW(nullptr, exe, 32768);
    if (!length || length >= 32768) {
      Message(L"Could not locate the downloader script.", true);
      return;
    }
    fs::path script = fs::path(exe).parent_path() / L"offline_downloader.py";
    std::error_code script_error;
    if (!fs::exists(script, script_error) || script_error) {
      Message(L"The bundled offline downloader is missing.", true);
      return;
    }
    GUID id;
    wchar_t id_text[40];
    if (FAILED(CoCreateGuid(&id)) || !StringFromGUID2(id, id_text, 40)) {
      Message(L"Could not create a download directory.", true);
      return;
    }
    fs::path destination = data_dir_ / L"OfflineGames" / id_text;
    CefRefPtr<BrowserHandler> self(this);
    downloads_.emplace_back([self, url, destination, script]() {
      DownloadResult result = RunDownloader(Wide(url), destination, script);
      if (!CefPostTask(TID_UI, new FunctionTask([self, result]() {
            self->DownloadFinished(result);
          }))) {
        OutputDebugStringW(L"Thingy2: could not report download result.\n");
      }
    });
    Message(L"Download started. You will be notified when it finishes.");
  }

  void DownloadFinished(const DownloadResult& result) {
    if (result.exit_code != 0) {
      Message(L"Download failed:\n" + Wide(result.output), true);
      return;
    }
    auto json = CefParseJSON(result.output, JSON_PARSER_RFC);
    if (!json || json->GetType() != VTYPE_DICTIONARY) {
      Message(L"The downloader returned an invalid result.", true);
      return;
    }
    auto values = json->GetDictionary();
    if (values->GetType("index") != VTYPE_STRING ||
        values->GetType("warnings") != VTYPE_LIST) {
      Message(L"The downloader returned an invalid result.", true);
      return;
    }
    std::wstring path = values->GetString("index").ToWString();
    wchar_t url[32768];
    DWORD size = 32768;
    if (FAILED(UrlCreateFromPathW(path.c_str(), url, &size, 0))) {
      Message(L"Download succeeded, but the saved page could not be bookmarked:\n" + path, true);
      return;
    }
    storage_.Load();
    storage_.AddBookmark(Utf8(url));
    auto warnings = values->GetList("warnings");
    std::wstring summary = L"Saved to:\n" + path + L"\n\n" +
        std::to_wstring(values->GetInt("pages")) + L" page requests, " +
        std::to_wstring(values->GetInt("assets")) + L" asset requests. " +
        std::to_wstring(warnings->GetSize()) + L" item(s) skipped or failed.";
    if (warnings->GetSize()) summary += L"\n\nFirst issue: " + warnings->GetString(0).ToWString();
    Message(summary);
  }

  fs::path data_dir_;
  Storage storage_;
  std::list<CefRefPtr<CefBrowser>> browsers_;
  std::vector<std::thread> downloads_;
  bool awaiting_menu_ = false;
  std::chrono::steady_clock::time_point deadline_;
  IMPLEMENT_REFCOUNTING(BrowserHandler);
};

class BrowserApp : public CefApp, public CefBrowserProcessHandler {
 public:
  void OnBeforeCommandLineProcessing(
      const CefString& process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    if (process_type.empty()) {
      // Force direct connections, including when system settings specify a PAC.
      command_line->AppendSwitch("no-proxy-server");
    }
  }

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  CefRefPtr<CefClient> GetDefaultClient() override { return handler_; }
  void OnContextInitialized() override {
    handler_ = new BrowserHandler();
    CefWindowInfo window;
    window.SetAsPopup(nullptr, L"Thingy2");
    if (!CefBrowserHost::CreateBrowser(window, handler_, "https://tigeedev.org",
                                      CefBrowserSettings(), nullptr, nullptr)) {
      Message(L"Could not create the browser window.", true);
      CefQuitMessageLoop();
    }
  }
  void JoinDownloads() { if (handler_) handler_->JoinDownloads(); }
 private:
  CefRefPtr<BrowserHandler> handler_;
  IMPLEMENT_REFCOUNTING(BrowserApp);
};

int RunMain(HINSTANCE instance, void* sandbox_info) {
  CefMainArgs args(instance);
  int exit_code = CefExecuteProcess(args, nullptr, sandbox_info);
  if (exit_code >= 0) return exit_code;
  CefSettings settings;
  if (!sandbox_info) settings.no_sandbox = true;
  CefRefPtr<BrowserApp> app = new BrowserApp();
  if (!CefInitialize(args, settings, app, sandbox_info)) return CefGetExitCode();
  CefRunMessageLoop();
  app->JoinDownloads();
  app = nullptr;
  CefShutdown();
  return 0;
}

}  // namespace

#if defined(CEF_USE_BOOTSTRAP)
CEF_BOOTSTRAP_EXPORT int RunWinMain(HINSTANCE instance, LPWSTR, int,
                                    void* sandbox_info, cef_version_info_t*) {
  return RunMain(instance, sandbox_info);
}
#else
int APIENTRY wWinMain(HINSTANCE instance, HINSTANCE, LPWSTR, int) {
  return RunMain(instance, nullptr);
}
#endif
