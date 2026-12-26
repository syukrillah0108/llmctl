cmake_minimum_required(VERSION 3.16)
project(llmctl VERSION 1.1.1 LANGUAGES CXX)
if(WIN32)
  enable_language(RC)
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

include(FetchContent)
set(FETCHCONTENT_UPDATES_DISCONNECTED ON)
set(FTXUI_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(FTXUI_BUILD_DOCS OFF CACHE BOOL "" FORCE)
set(FTXUI_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(FTXUI_ENABLE_INSTALL OFF CACHE BOOL "" FORCE)

# Kalau folder third_party/ftxui ada (paket offline), pakai itu; kalau tidak, unduh dari GitHub.
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/third_party/ftxui/CMakeLists.txt")
  add_subdirectory(third_party/ftxui EXCLUDE_FROM_ALL)
else()
  FetchContent_Declare(ftxui
    GIT_REPOSITORY https://github.com/ArthurSonzogni/FTXUI
    GIT_TAG v6.1.9
    GIT_SHALLOW TRUE)
  FetchContent_MakeAvailable(ftxui)
endif()

find_package(Threads REQUIRED)

add_executable(llmctl src/main.cpp)
if(WIN32)
  target_sources(llmctl PRIVATE src/win_platform.cpp windows/llmctl.rc)
  target_link_libraries(llmctl PRIVATE winhttp ws2_32 iphlpapi pdh dxgi wtsapi32 user32)
  if(MINGW)
    target_link_options(llmctl PRIVATE -static -s)  # satu file exe, tanpa DLL tambahan
  endif()
endif()
target_include_directories(llmctl PRIVATE src)
target_link_libraries(llmctl PRIVATE ftxui::screen ftxui::dom ftxui::component Threads::Threads)
if(MSVC)
  target_compile_options(llmctl PRIVATE /W4 /utf-8)
else()
  target_compile_options(llmctl PRIVATE -Wall -Wextra -O2)
endif()

if(NOT WIN32)  # Windows dipasang dengan windows/install.ps1
  install(TARGETS llmctl RUNTIME DESTINATION bin)
  install(PROGRAMS backend/llm-backend.sh DESTINATION share/llmctl)
endif()
