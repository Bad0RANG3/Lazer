# Use the compiler-enabled C API. The smaller "min" library only accepts
# precompiled code, which cannot be trusted when the module is user supplied.
include(FetchContent)
set(WASMTIME_VERSION v48.0.11)
set(WASMTIME_ARCHIVE "wasmtime-${WASMTIME_VERSION}-x86_64-windows-c-api.zip")
set(WASMTIME_URL "https://github.com/bytecodealliance/wasmtime/releases/download/${WASMTIME_VERSION}/${WASMTIME_ARCHIVE}")
if(EXISTS "${CMAKE_BINARY_DIR}/../${WASMTIME_ARCHIVE}")
  set(WASMTIME_URL "${CMAKE_BINARY_DIR}/../${WASMTIME_ARCHIVE}")
endif()
FetchContent_Declare(wasmtime
  URL "${WASMTIME_URL}"
  URL_HASH SHA256=ac85fed2dc7cfed8daab447afc436968e1ac18028a03ae39fd4d33ebd4c4c06d
)
FetchContent_MakeAvailable(wasmtime)

add_library(lazer-wasm SHARED canvas_wasm.cpp)
target_compile_features(lazer-wasm PRIVATE cxx_std_17)
target_compile_options(lazer-wasm PRIVATE /utf-8)
target_include_directories(lazer-wasm PRIVATE "${wasmtime_SOURCE_DIR}/include")
target_link_libraries(lazer-wasm PRIVATE "${wasmtime_SOURCE_DIR}/lib/wasmtime.dll.lib")
add_dependencies(${BINARY_NAME} lazer-wasm)
install(TARGETS lazer-wasm RUNTIME DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
install(FILES "${wasmtime_SOURCE_DIR}/lib/wasmtime.dll"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
install(FILES "${wasmtime_SOURCE_DIR}/LICENSE"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" RENAME wasmtime-LICENSE.txt COMPONENT Runtime)
