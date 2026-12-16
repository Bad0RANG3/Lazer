#include <wasmtime.h>

#include <cstdint>
#include <cstring>
#include <memory>
#include <new>

namespace {
constexpr int32_t kMessageLimit = 256 * 1024;
constexpr int32_t kModuleLimit = 3584 * 1024;

// The owner retains this object until the worker isolate's exit notification.
// Only epoch interruption can occur concurrently with the worker.
struct Session {
  wasm_engine_t* engine = nullptr;
  wasmtime_store_t* store = nullptr;
  wasmtime_context_t* context = nullptr;
  wasmtime_memory_t memory{};
  wasmtime_func_t alloc{}, call{}, result_len{};
  std::unique_ptr<uint8_t[]> buffer;
  int32_t capacity = 0;

  ~Session() {
    if (store) wasmtime_store_delete(store);
    if (engine) wasm_engine_delete(engine);
  }

  uint8_t* Range(int32_t offset, int32_t length) const {
    const auto size = wasmtime_memory_data_size(context, &memory);
    if (offset < 0 || length < 0 || size > 16 * 1024 * 1024 ||
        static_cast<size_t>(offset) > size ||
        static_cast<size_t>(length) > size - offset) {
      return nullptr;
    }
    return wasmtime_memory_data(context, &memory) + offset;
  }
};

bool Succeeded(wasmtime_error_t* error, wasm_trap_t* trap) {
  if (error) wasmtime_error_delete(error);
  if (trap) wasm_trap_delete(trap);
  return !error && !trap;
}

int32_t Invoke(Session* session, const wasmtime_func_t& function,
               const wasmtime_val_t* args, size_t count) {
  wasm_trap_t* trap = nullptr;
  wasmtime_val_t result{};
  auto* error = wasmtime_func_call(session->context, &function, args, count,
                                   &result, 1, &trap);
  if (!Succeeded(error, trap) || result.kind != WASMTIME_I32) return -1;
  return result.of.i32;
}
}  // namespace

#define CANVAS_API extern "C" __declspec(dllexport)

CANVAS_API Session* lazer_wasm_create() {
  std::unique_ptr<Session> session(new (std::nothrow) Session());
  if (!session) return nullptr;
  auto* config = wasm_config_new();
  if (!config) return nullptr;
  wasmtime_config_epoch_interruption_set(config, true);
  session->engine = wasm_engine_new_with_config(config);
  if (!session->engine) return nullptr;
  session->store = wasmtime_store_new(session->engine, nullptr, nullptr);
  if (!session->store) return nullptr;
  wasmtime_store_limiter(session->store, 16 * 1024 * 1024, 4096, 1, 1, 1);
  session->context = wasmtime_store_context(session->store);
  wasmtime_context_set_epoch_deadline(session->context, 1);
  return session.release();
}

CANVAS_API void lazer_wasm_interrupt(Session* session) {
  wasmtime_engine_increment_epoch(session->engine);
}

CANVAS_API void lazer_wasm_destroy(Session* session) { delete session; }

CANVAS_API uint8_t* lazer_wasm_buffer(Session* session, int32_t size) {
  if (size <= 0 || size > kModuleLimit) return nullptr;
  if (size > session->capacity) {
    session->buffer.reset(new (std::nothrow) uint8_t[size]);
    session->capacity = session->buffer ? size : 0;
  }
  return session->buffer.get();
}

CANVAS_API int32_t lazer_wasm_open(Session* session, int32_t size) {
  if (size <= 0 || size > session->capacity) return -1;
  wasmtime_module_t* module = nullptr;
  auto* error = wasmtime_module_new(session->engine, session->buffer.get(),
                                    size, &module);
  if (!Succeeded(error, nullptr)) return -1;
  // There is deliberately no linker, WASI, or host import in a canvas worker.
  wasmtime_instance_t instance{};
  wasm_trap_t* trap = nullptr;
  error = wasmtime_instance_new(session->context, module, nullptr, 0, &instance,
                                &trap);
  wasmtime_module_delete(module);
  if (!Succeeded(error, trap)) return -1;

  auto get = [&](const char* name, wasmtime_func_t* function) {
    wasmtime_extern_t value{};
    if (!wasmtime_instance_export_get(session->context, &instance, name,
                                      std::strlen(name), &value)) return false;
    const bool ok = value.kind == (function ? WASMTIME_EXTERN_FUNC
                                             : WASMTIME_EXTERN_MEMORY);
    if (ok) {
      if (function) *function = value.of.func;
      else session->memory = value.of.memory;
    }
    wasmtime_extern_delete(&value);
    return ok;
  };
  if (!get("memory", nullptr) || !get("lazer_alloc", &session->alloc) ||
      !get("lazer_call", &session->call) ||
      !get("lazer_result_len", &session->result_len)) return -1;
  return lazer_wasm_buffer(session, kMessageLimit) ? 0 : -1;
}

CANVAS_API int32_t lazer_wasm_call(Session* session, int32_t size) {
  if (size <= 0 || size > kMessageLimit || session->capacity < kMessageLimit)
    return -1;
  wasmtime_val_t args[2]{};
  args[0].kind = args[1].kind = WASMTIME_I32;
  args[1].of.i32 = size;
  const auto ptr = Invoke(session, session->alloc, &args[1], 1);
  auto* input = session->Range(ptr, size);
  if (!input) return -1;
  std::memcpy(input, session->buffer.get(), size);
  args[0].of.i32 = ptr;
  const auto output = Invoke(session, session->call, args, 2);
  if (output < 0) return -1;
  const auto count = Invoke(session, session->result_len, nullptr, 0);
  if (count <= 0 || count > kMessageLimit) return -1;
  // Any of the exports may grow memory, so acquire the result view last.
  const auto* bytes = session->Range(output, count);
  if (!bytes) return -1;
  std::memcpy(session->buffer.get(), bytes, count);
  return count;
}
