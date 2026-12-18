cmake_minimum_required(VERSION 3.21)
project(thingy2_windows LANGUAGES CXX RC)

if(NOT WIN32 OR NOT CEF_ROOT)
  message(FATAL_ERROR "Windows and -DCEF_ROOT=<Windows CEF distribution> are required.")
endif()

file(TO_CMAKE_PATH "${CEF_ROOT}" CEF_ROOT)
set(CMAKE_CONFIGURATION_TYPES Debug Release CACHE STRING "" FORCE)
list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)

set(CEF_TARGET thingy2)
SET_CEF_TARGET_OUT_DIR()
ADD_LOGICAL_TARGET("libcef_lib" "${CEF_LIB_DEBUG}" "${CEF_LIB_RELEASE}")

if(USE_SANDBOX)
  add_library(${CEF_TARGET} SHARED main.cc settings.rc)
  SET_LIBRARY_TARGET_PROPERTIES(${CEF_TARGET})
  COPY_SINGLE_FILE(${CEF_TARGET} "${CEF_BINARY_DIR}/bootstrap.exe"
                   "${CEF_TARGET_OUT_DIR}/${CEF_TARGET}.exe")
else()
  add_executable(${CEF_TARGET} WIN32 main.cc settings.rc)
  SET_EXECUTABLE_TARGET_PROPERTIES(${CEF_TARGET})
endif()

add_dependencies(${CEF_TARGET} libcef_dll_wrapper)
target_compile_options(${CEF_TARGET} PRIVATE $<$<COMPILE_LANGUAGE:CXX>:/EHsc>)
target_link_libraries(${CEF_TARGET} libcef_lib libcef_dll_wrapper
                      ${CEF_STANDARD_LIBS} shell32.lib ole32.lib uuid.lib)
COPY_FILES("${CEF_TARGET}" "${CEF_BINARY_FILES}" "${CEF_BINARY_DIR}" "${CEF_TARGET_OUT_DIR}")
COPY_FILES("${CEF_TARGET}" "${CEF_RESOURCE_FILES}" "${CEF_RESOURCE_DIR}" "${CEF_TARGET_OUT_DIR}")
COPY_SINGLE_FILE(${CEF_TARGET} "${CMAKE_CURRENT_SOURCE_DIR}/../mac/offline_downloader.py"
                 "${CEF_TARGET_OUT_DIR}/offline_downloader.py")
if(USE_SANDBOX)
  SET_LPAC_ACLS("${CEF_TARGET}")
endif()
