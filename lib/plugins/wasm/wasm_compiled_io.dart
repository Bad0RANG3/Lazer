import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import 'wasm_module_policy.dart';

typedef _Operation = Int32 Function(Pointer<Void>, Int32);
typedef _DartOperation = int Function(Pointer<Void>, int);
typedef _Lifecycle = Void Function(Pointer<Void>);
typedef _DartLifecycle = void Function(Pointer<Void>);

/// The owner interrupts the engine on cancellation and frees it after onExit.
/// Only the worker touches the guest or its reusable transfer buffer.
final class CompiledCanvas {
  CompiledCanvas._(this._session);
  CompiledCanvas.attach(int address) : _session = Pointer.fromAddress(address);

  static final _file = File(
    path.join(path.dirname(Platform.resolvedExecutable), 'lazer-wasm.dll'),
  );
  static final _library = DynamicLibrary.open(_file.path);
  static final _create = _library
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'lazer_wasm_create',
      );
  static final _interrupt = _library.lookupFunction<_Lifecycle, _DartLifecycle>(
    'lazer_wasm_interrupt',
  );
  static final _destroy = _library.lookupFunction<_Lifecycle, _DartLifecycle>(
    'lazer_wasm_destroy',
  );
  static final _buffer = _library
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Int32),
        Pointer<Uint8> Function(Pointer<Void>, int)
      >('lazer_wasm_buffer');
  static final _open = _library.lookupFunction<_Operation, _DartOperation>(
    'lazer_wasm_open',
  );
  static final _call = _library.lookupFunction<_Operation, _DartOperation>(
    'lazer_wasm_call',
  );

  final Pointer<Void> _session;
  late final Uint8List _messages;
  int get address => _session.address;

  static CompiledCanvas? tryCreate() {
    if (!Platform.isWindows ||
        Abi.current() != Abi.windowsX64 ||
        !_file.existsSync()) {
      return null;
    }
    final session = _create();
    if (session == nullptr) throw StateError('Cannot create Wasm engine.');
    return CompiledCanvas._(session);
  }

  Uint8List _transferBuffer(int size) {
    final pointer = _buffer(_session, size);
    if (pointer == nullptr) throw StateError('Cannot allocate Wasm buffer.');
    return pointer.asTypedList(size);
  }

  void open(Uint8List module) {
    if (wasmDeclaresImports(module)) {
      throw const FormatException('Compiled canvas requires no imports.');
    }
    _transferBuffer(module.length).setAll(0, module);
    if (_open(_session, module.length) != 0) {
      throw const FormatException('Cannot instantiate WebAssembly canvas.');
    }
    // Opening a small module can relocate the transfer buffer.
    _messages = _transferBuffer(maxWasmMessageBytes);
  }

  Uint8List call(Uint8List request) {
    _messages.setAll(0, request);
    final count = _call(_session, request.length);
    if (count <= 0 || count > maxWasmMessageBytes) {
      throw const FormatException('WebAssembly canvas call failed.');
    }
    return Uint8List.sublistView(_messages, 0, count);
  }

  void interrupt() => _interrupt(_session);
  void destroy() => _destroy(_session);
}
