#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <list>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"

namespace fs = std::filesystem;

static void ShowMessage(NSString* title, NSString* message) {
  NSAlert* alert = [[NSAlert alloc] init];
  alert.messageText = title;
  alert.informativeText = message;
  [alert runModal];
}

static void ShowError(const std::string& message) {
  std::cerr << message << std::endl;
  NSString* text = [NSString stringWithUTF8String:message.c_str()];
  ShowMessage(@"Thingy2 error", text ?: @"An unexpected error occurred.");
}

static fs::path GetDataDir() {
  NSString* home = NSHomeDirectory();
  if (!home.length) {
    ShowError("Could not determine the home directory.");
    return {};
  }
  fs::path dir = fs::path([home fileSystemRepresentation]) / "Thingy2_Data";
  std::error_code error;
  fs::create_directories(dir, error);
  if (error) {
    ShowError("Could not create " + dir.string() + ": " + error.message());
    return {};
  }
  return dir;
}

static bool SaveFile(const fs::path& path, const std::string& contents) {
  NSString* text = [[NSString alloc] initWithBytes:contents.data()
                                           length:contents.size()
                                         encoding:NSUTF8StringEncoding];
  NSError* error = nil;
  NSString* filename = [NSString stringWithUTF8String:path.string().c_str()];
  if (!text || !filename ||
      ![text writeToFile:filename atomically:YES
                encoding:NSUTF8StringEncoding error:&error]) {
    ShowError("Could not save " + path.string() + ": " +
              (error ? error.localizedDescription.UTF8String
                     : "invalid UTF-8 data"));
    return false;
  }
  return true;
}

// Custom shortcut manager for ~/Thingy2_Data/shortcuts.txt.
class ShortcutManager {
 public:
  explicit ShortcutManager(const fs::path& dir)
      : file_path_(dir.empty() ? fs::path() : dir / "shortcuts.txt") {
    shortcuts_['P'] = "https://tigeedev.org";
    Load();
  }

  void Load() {
    if (file_path_.empty()) {
      return;
    }
    std::ifstream file(file_path_);
    if (!file) {
      std::error_code error;
      if (fs::exists(file_path_, error) || error) {
        ShowError("Could not read " + file_path_.string());
      }
      return;
    }
    std::map<char, std::string> loaded;
    std::string line;
    while (std::getline(file, line)) {
      const size_t eq = line.find('=');
      if (eq == 1) {
        const char key =
            static_cast<char>(std::toupper(static_cast<unsigned char>(line[0])));
        std::string url = line.substr(eq + 1);
        if (!url.empty() && url.back() == '\r') {
          url.pop_back();
        }
        if (!url.empty()) {
          loaded[key] = url;
        }
      }
    }
    if (file.bad()) {
      ShowError("Could not read " + file_path_.string());
      return;
    }
    shortcuts_ = std::move(loaded);
  }

  bool Set(char key, const std::string& url) {
    if (file_path_.empty()) {
      ShowError("The shortcuts directory is unavailable.");
      return false;
    }
    key = static_cast<char>(std::toupper(static_cast<unsigned char>(key)));
    auto updated = shortcuts_;
    if (url.empty()) {
      updated.erase(key);
    } else {
      updated[key] = url;
    }
    std::ostringstream contents;
    for (const auto& [saved_key, saved_url] : updated) {
      contents << saved_key << "=" << saved_url << "\n";
    }
    if (!SaveFile(file_path_, contents.str())) {
      return false;
    }
    shortcuts_ = std::move(updated);
    return true;
  }

  std::string Get(char key) const {
    key = static_cast<char>(std::toupper(static_cast<unsigned char>(key)));
    const auto it = shortcuts_.find(key);
    return it != shortcuts_.end() ? it->second : "";
  }

  std::string Describe() const {
    std::ostringstream result;
    for (const auto& [key, url] : shortcuts_) {
      result << "Control+" << key << "  " << url << "\n";
    }
    return result.str();
  }

 private:
  fs::path file_path_;
  std::map<char, std::string> shortcuts_;
};

// Bookmark manager for ~/Thingy2_Data/bookmarks.txt.
class BookmarkManager {
 public:
  explicit BookmarkManager(const fs::path& dir)
      : file_path_(dir.empty() ? fs::path() : dir / "bookmarks.txt") {
    Load();
  }

  void Load() {
    if (file_path_.empty()) {
      return;
    }
    std::ifstream file(file_path_);
    if (!file) {
      std::error_code error;
      if (fs::exists(file_path_, error) || error) {
        ShowError("Could not read " + file_path_.string());
      }
      return;
    }
    std::vector<std::string> loaded;
    std::string line;
    while (std::getline(file, line)) {
      if (!line.empty() && line.back() == '\r') {
        line.pop_back();
      }
      if (!line.empty()) {
        loaded.push_back(line);
      }
    }
    if (file.bad()) {
      ShowError("Could not read " + file_path_.string());
      return;
    }
    bookmarks_ = std::move(loaded);
  }

  void Add(const std::string& url) {
    if (file_path_.empty()) {
      ShowError("The bookmarks directory is unavailable.");
      return;
    }
    if (std::find(bookmarks_.begin(), bookmarks_.end(), url) ==
        bookmarks_.end()) {
      auto updated = bookmarks_;
      updated.push_back(url);
      std::ostringstream contents;
      for (const auto& saved_url : updated) {
        contents << saved_url << "\n";
      }
      if (SaveFile(file_path_, contents.str())) {
        bookmarks_ = std::move(updated);
      }
    }
  }

  std::string Get(size_t index) const {
    return index < bookmarks_.size() ? bookmarks_[index] : "";
  }

 private:
  fs::path file_path_;
  std::vector<std::string> bookmarks_;
};

static bool IsWebURL(const std::string& url) {
  CefURLParts parts;
  if (!CefParseURL(url, parts)) {
    return false;
  }
  const std::string scheme = CefString(&parts.scheme).ToString();
  return (scheme == "http" || scheme == "https") &&
         !CefString(&parts.host).empty() && CefString(&parts.username).empty() &&
         CefString(&parts.password).empty() &&
         url.find_first_of("\r\n") == std::string::npos;
}

static void BookmarkDownloadedPage(NSString* path);

static void DownloadWebsite(const std::string& url, const fs::path& data_dir) {
  if (!IsWebURL(url)) {
    ShowError("Open an HTTP or HTTPS website before starting a download.");
    return;
  }
  if (data_dir.empty()) {
    ShowError("The offline downloads directory is unavailable.");
    return;
  }

  NSString* script = [[NSBundle mainBundle] pathForResource:@"offline_downloader"
                                                     ofType:@"py"];
  NSString* python = @"/usr/bin/python3";
  if (!script || ![[NSFileManager defaultManager] isExecutableFileAtPath:python]) {
    ShowError("The bundled downloader or /usr/bin/python3 is unavailable.");
    return;
  }

  NSAlert* confirmation = [[NSAlert alloc] init];
  confirmation.messageText = @"Download website for offline use?";
  confirmation.informativeText =
      @"Downloads up to 50 same-origin pages, two links deep, and up to 500 "
       "same-origin assets (100 MB total). Login sessions, external resources "
       "and dynamically loaded content are not included.";
  [confirmation addButtonWithTitle:@"Download"];
  [confirmation addButtonWithTitle:@"Cancel"];
  if ([confirmation runModal] != NSAlertFirstButtonReturn) {
    return;
  }

  const fs::path destination =
      data_dir / "OfflineGames" / [[[NSUUID UUID] UUIDString] UTF8String];
  NSString* destination_string =
      [NSString stringWithUTF8String:destination.string().c_str()];
  NSString* url_string = [NSString stringWithUTF8String:url.c_str()];
  if (!destination_string || !url_string) {
    ShowError("The website URL or download path is not valid UTF-8.");
    return;
  }

  NSTask* task = [[NSTask alloc] init];
  NSPipe* pipe = [NSPipe pipe];
  task.executableURL = [NSURL fileURLWithPath:python];
  task.arguments = @[ script, url_string, destination_string ];
  task.standardOutput = pipe;
  task.standardError = pipe;
  NSError* error = nil;
  if (![task launchAndReturnError:&error]) {
    ShowError(std::string("Could not start the downloader: ") +
              error.localizedDescription.UTF8String);
    return;
  }

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSData* output = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    int status = task.terminationStatus;
    dispatch_async(dispatch_get_main_queue(), ^{
      NSString* message = [[NSString alloc] initWithData:output
                                                encoding:NSUTF8StringEncoding];
      if (status != 0) {
        ShowMessage(@"Download failed", message ?: @"Unknown downloader error.");
        return;
      }
      NSError* json_error = nil;
      id result = [NSJSONSerialization JSONObjectWithData:output
                                                   options:0
                                                     error:&json_error];
      if (![result isKindOfClass:[NSDictionary class]] ||
          ![result[@"index"] isKindOfClass:[NSString class]] ||
          ![result[@"warnings"] isKindOfClass:[NSArray class]]) {
        ShowMessage(@"Download failed",
                    @"The downloader returned an invalid result.");
        return;
      }
      NSArray* warnings = result[@"warnings"];
      NSString* summary = [NSString
          stringWithFormat:@"Saved to:\n%@\n\n%@ page requests, %@ asset "
                           "requests. %lu item(s) could not be saved or were "
                           "skipped due to limits.",
                           result[@"index"], result[@"pages"], result[@"assets"],
                           (unsigned long)warnings.count];
      if (warnings.count) {
        summary = [summary stringByAppendingFormat:@"\n\nFirst issue: %@",
                                                    warnings.firstObject];
      }
      BookmarkDownloadedPage(result[@"index"]);
      ShowMessage(@"Offline download finished", summary);
      [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[
        [NSURL fileURLWithPath:result[@"index"]]
      ]];
    });
  });
  ShowMessage(@"Download started", @"The app will notify you when it finishes.");
}

// Browser handler for shortcuts, bookmarks, and browser lifecycle.
class CustomBrowserHandler : public CefClient,
                             public CefLifeSpanHandler,
                             public CefKeyboardHandler {
 public:
  CustomBrowserHandler()
      : data_dir_(GetDataDir()), shortcuts_(data_dir_), bookmarks_(data_dir_) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }

  void CloseAllBrowsers() {
    CEF_REQUIRE_UI_THREAD();
    const auto browsers = browser_list_;
    for (const auto& browser : browsers) {
      browser->GetHost()->CloseBrowser(false);
    }
    if (browsers.empty()) {
      CefQuitMessageLoop();
    }
  }

  void AddDownloadedPage(NSString* path) {
    bookmarks_.Load();
    NSString* url = [NSURL fileURLWithPath:path].absoluteString;
    if (url) {
      bookmarks_.Add(url.UTF8String);
    } else {
      ShowError("Could not create a URL for the downloaded page.");
    }
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    browser_list_.push_back(browser);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    for (auto it = browser_list_.begin(); it != browser_list_.end(); ++it) {
      if ((*it)->IsSame(browser)) {
        browser_list_.erase(it);
        break;
      }
    }
    if (browser_list_.empty()) {
      CefQuitMessageLoop();
    }
  }

  bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser,
                     const CefKeyEvent& event,
                     CefEventHandle os_event,
                     bool* is_keyboard_shortcut) override {
    if (event.type != KEYEVENT_RAWKEYDOWN) {
      return false;
    }

    const bool cmd_mod = (event.modifiers & EVENTFLAG_COMMAND_DOWN) != 0;
    const bool ctrl_mod = (event.modifiers & EVENTFLAG_CONTROL_DOWN) != 0;
    const bool shift_mod = (event.modifiers & EVENTFLAG_SHIFT_DOWN) != 0;
    const bool alt_mod = (event.modifiers & EVENTFLAG_ALT_DOWN) != 0;
    const auto now = std::chrono::steady_clock::now();

    if (awaiting_menu_key_) {
      if (event.windows_key_code == 'Q' && ctrl_mod &&
          (event.modifiers & EVENTFLAG_IS_REPEAT)) {
        return true;
      }
      awaiting_menu_key_ = false;
      if (now < menu_deadline_ && event.windows_key_code == 'P' &&
          !cmd_mod && !alt_mod && !shift_mod) {
        CefRefPtr<CustomBrowserHandler> self(this);
        dispatch_async(dispatch_get_main_queue(), ^{
          if (browser->IsValid()) {
            self->ShowShortcutMenu(browser);
          }
        });
        return true;
      }
    }

    if (ctrl_mod && !cmd_mod && !alt_mod && !shift_mod) {
      if (event.windows_key_code == 'Q') {
        awaiting_menu_key_ = true;
        menu_deadline_ = now + std::chrono::seconds(3);
        return true;
      }
      if (event.windows_key_code >= 'A' && event.windows_key_code <= 'Z') {
        const std::string target_url =
            shortcuts_.Get(static_cast<char>(event.windows_key_code));
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        if (!target_url.empty() && frame) {
          frame->LoadURL(target_url);
          return true;
        }
      }
    }

    // Cmd+[ / Cmd+] navigate backward and forward.
    if (cmd_mod && event.windows_key_code == 0xDB) {
      if (browser->CanGoBack()) {
        browser->GoBack();
      }
      return true;
    }
    if (cmd_mod && event.windows_key_code == 0xDD) {
      if (browser->CanGoForward()) {
        browser->GoForward();
      }
      return true;
    }

    if (cmd_mod) {
      // Cmd+Shift+[A-Z] binds the current page to that key.
      if (shift_mod && event.windows_key_code >= 'A' &&
          event.windows_key_code <= 'Z') {
        const char key = static_cast<char>(event.windows_key_code);
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        if (frame && IsWebURL(frame->GetURL().ToString())) {
          shortcuts_.Set(key, frame->GetURL().ToString());
        } else {
          ShowError("Open an HTTP or HTTPS page before binding a shortcut.");
        }
        return true;
      }

      // Cmd+R reloads shortcuts and bookmarks, then refreshes the page.
      if (event.windows_key_code == 'R') {
        shortcuts_.Load();
        bookmarks_.Load();
        browser->Reload();
        return true;
      }

      // Cmd+B bookmarks the current URL.
      if (event.windows_key_code == 'B') {
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        if (frame && !frame->GetURL().empty()) {
          bookmarks_.Add(frame->GetURL().ToString());
        }
        return true;
      }

      // Cmd+S downloads an offline copy of the current website.
      if (event.windows_key_code == 'S') {
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        if (frame) {
          const std::string url = frame->GetURL().ToString();
          const fs::path dir = data_dir_;
          dispatch_async(dispatch_get_main_queue(), ^{
            DownloadWebsite(url, dir);
          });
        }
        return true;
      }

      // Cmd+[A-Z] opens the shortcut bound to that key.
      if (event.windows_key_code >= 'A' && event.windows_key_code <= 'Z') {
        const char key = static_cast<char>(event.windows_key_code);
        const std::string target_url = shortcuts_.Get(key);
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        if (!target_url.empty() && frame) {
          frame->LoadURL(target_url);
          return true;
        }
      }

      // Cmd+1..9 opens bookmark #1..#9.
      if (event.windows_key_code >= '1' && event.windows_key_code <= '9') {
        const size_t index =
            static_cast<size_t>(event.windows_key_code - '1');
        const std::string saved_url = bookmarks_.Get(index);
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        if (!saved_url.empty() && frame) {
          frame->LoadURL(saved_url);
        }
        return true;
      }
    }

    return false;
  }

 private:
  void ShowShortcutMenu(CefRefPtr<CefBrowser> browser) {
    CEF_REQUIRE_UI_THREAD();
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = @"Customize Control shortcuts";
    const std::string bindings = shortcuts_.Describe();
    NSString* description = [NSString stringWithUTF8String:bindings.c_str()];
    alert.informativeText = [NSString
        stringWithFormat:@"Enter a letter and an HTTP(S) URL. Control+Q is "
                         "reserved for this menu.\n\nCurrent shortcuts:\n%@",
                         description.length ? description : @"None"];

    NSView* fields = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 76)];
    NSTextField* key = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 42, 400, 24)];
    key.placeholderString = @"Letter (A-Z)";
    NSTextField* url = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 8, 400, 24)];
    url.placeholderString = @"https://example.com";
    [fields addSubview:key];
    [fields addSubview:url];
    alert.accessoryView = fields;
    [alert addButtonWithTitle:@"Save"];
    [alert addButtonWithTitle:@"Remove"];
    [alert addButtonWithTitle:@"Download current site"];
    [alert addButtonWithTitle:@"Cancel"];
    NSModalResponse result = [alert runModal];
    if (result == NSAlertThirdButtonReturn) {
      if (browser->IsValid()) {
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        if (frame) {
          DownloadWebsite(frame->GetURL().ToString(), data_dir_);
        }
      }
      return;
    }
    if (result != NSAlertFirstButtonReturn && result != NSAlertSecondButtonReturn) {
      return;
    }

    std::string letter = key.stringValue.UTF8String ?: "";
    if (letter.size() != 1 || !std::isalpha(static_cast<unsigned char>(letter[0])) ||
        static_cast<unsigned char>(letter[0]) > 127) {
      ShowError("Enter one letter from A to Z.");
      return;
    }
    const char selected =
        static_cast<char>(std::toupper(static_cast<unsigned char>(letter[0])));
    if (selected == 'Q') {
      ShowError("Control+Q is reserved for opening this menu.");
      return;
    }
    const std::string target = url.stringValue.UTF8String ?: "";
    if (result == NSAlertFirstButtonReturn && !IsWebURL(target)) {
      ShowError("Enter a valid HTTP or HTTPS URL without credentials.");
      return;
    }
    shortcuts_.Set(selected, result == NSAlertFirstButtonReturn ? target : "");
  }

  fs::path data_dir_;
  std::list<CefRefPtr<CefBrowser>> browser_list_;
  ShortcutManager shortcuts_;
  BookmarkManager bookmarks_;
  bool awaiting_menu_key_ = false;
  std::chrono::steady_clock::time_point menu_deadline_;
  IMPLEMENT_REFCOUNTING(CustomBrowserHandler);
};

static CefRefPtr<CustomBrowserHandler> g_browser_handler;

static void BookmarkDownloadedPage(NSString* path) {
  if (g_browser_handler) {
    g_browser_handler->AddDownloadedPage(path);
  }
}

// CEF app and browser-process configuration.
class CustomBrowserApp : public CefApp, public CefBrowserProcessHandler {
 public:
  void OnBeforeCommandLineProcessing(
      const CefString& process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    if (process_type.empty()) {
      // Force direct connections, including when system settings specify a PAC.
      command_line->AppendSwitch("no-proxy-server");
    }
  }

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }

  void OnContextInitialized() override {
    CEF_REQUIRE_UI_THREAD();

    CefWindowInfo window_info;
    CefBrowserSettings browser_settings;
    g_browser_handler = new CustomBrowserHandler();
    if (!CefBrowserHost::CreateBrowser(window_info, g_browser_handler,
                                       "https://tigeedev.org", browser_settings,
                                       nullptr, nullptr)) {
      ShowError("Could not create the browser window.");
      CefQuitMessageLoop();
    }
  }

 private:
  IMPLEMENT_REFCOUNTING(CustomBrowserApp);
};

@interface CustomApplication : NSApplication <CefAppProtocol> {
 @private
  BOOL handlingSendEvent_;
}
@end

@implementation CustomApplication
- (BOOL)isHandlingSendEvent {
  return handlingSendEvent_;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  handlingSendEvent_ = handlingSendEvent;
}

- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}

- (void)terminate:(id)sender {
  if (g_browser_handler) {
    g_browser_handler->CloseAllBrowsers();
  } else {
    CefQuitMessageLoop();
  }
}
@end

int main(int argc, char* argv[]) {
  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInMain()) {
    return 1;
  }

  const CefMainArgs main_args(argc, argv);
  @autoreleasepool {
    [CustomApplication sharedApplication];

    CefSettings settings;
    settings.no_sandbox = true;

    CefRefPtr<CustomBrowserApp> app(new CustomBrowserApp());
    if (!CefInitialize(main_args, settings, app, nullptr)) {
      return CefGetExitCode();
    }

    CefRunMessageLoop();
    g_browser_handler = nullptr;
    CefShutdown();
  }
  return 0;
}
