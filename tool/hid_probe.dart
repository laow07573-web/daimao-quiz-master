// HID 探针：枚举系统里的 HID 设备，找出笔/数位屏那一类集合，直接读输入
// 报告里的 TipPressure（page 0x0D / usage 0x30）。
//
// 用途：部分数位板驱动（如 Gaomon/Huion 的「Windows Ink」模式）不会给
// Wintab 上下文发包，但 HID 报告仍然在系统里流动，可以自己开一个句柄读。
//
// 用法（项目根目录）：dart run tool/hid_probe.dart [秒数]
// 运行后把笔放到板面上画几笔，看压力值是否变化。

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

const int digcfPresent = 0x02;
const int digcfDeviceInterface = 0x10;
const int genericRead = 0x80000000;
const int fileShareRead = 0x1;
const int fileShareWrite = 0x2;
const int openExisting = 3;

const int hidpInput = 0;
const int hidUsagePageDigitizer = 0x0D;
const int hidUsageTipPressure = 0x30;

typedef _HidDGetHidGuidNative = Void Function(Pointer<Uint8>);
typedef _HidDGetHidGuidDart = void Function(Pointer<Uint8>);

typedef _HidDGetPreparsedDataNative = Int32 Function(IntPtr, Pointer<Pointer<Void>>);
typedef _HidDGetPreparsedDataDart = int Function(int, Pointer<Pointer<Void>>);

typedef _HidDFreePreparsedDataNative = Int32 Function(Pointer<Void>);
typedef _HidDFreePreparsedDataDart = int Function(Pointer<Void>);

typedef _HidPGetCapsNative = Int32 Function(Pointer<Void>, Pointer<Uint8>);
typedef _HidPGetCapsDart = int Function(Pointer<Void>, Pointer<Uint8>);

typedef _HidPGetUsageValueNative = Int32 Function(
    Int32, Int32, Int32, Int32, Pointer<Uint32>, Pointer<Void>, Pointer<Uint8>, Int32);
typedef _HidPGetUsageValueDart = int Function(
    int, int, int, int, Pointer<Uint32>, Pointer<Void>, Pointer<Uint8>, int);

typedef _SetupDiGetClassDevsNative = IntPtr Function(
    Pointer<Uint8>, IntPtr, IntPtr, Int32);
typedef _SetupDiGetClassDevsDart = int Function(
    Pointer<Uint8>, int, int, int);

typedef _SetupDiEnumDeviceInterfacesNative = Int32 Function(
    IntPtr, IntPtr, Pointer<Uint8>, Int32, Pointer<Uint8>);
typedef _SetupDiEnumDeviceInterfacesDart = int Function(
    int, int, Pointer<Uint8>, int, Pointer<Uint8>);

typedef _SetupDiGetDeviceInterfaceDetailNative = Int32 Function(
    IntPtr, Pointer<Uint8>, Pointer<Uint8>, Int32, Pointer<Int32>, IntPtr);
typedef _SetupDiGetDeviceInterfaceDetailDart = int Function(
    int, Pointer<Uint8>, Pointer<Uint8>, int, Pointer<Int32>, int);

typedef _SetupDiDestroyDeviceInfoListNative = Int32 Function(IntPtr);
typedef _SetupDiDestroyDeviceInfoListDart = int Function(int);

typedef _CreateFileNative = IntPtr Function(
    Pointer<Utf16>, Int32, Int32, IntPtr, Int32, Int32, IntPtr);
typedef _CreateFileDart = int Function(
    Pointer<Utf16>, int, int, int, int, int, int);

typedef _ReadFileNative = Int32 Function(
    IntPtr, Pointer<Uint8>, Int32, Pointer<Uint32>, Pointer<Uint8>);
typedef _ReadFileDart = int Function(
    int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Uint8>);

typedef _CloseHandleNative = Int32 Function(IntPtr);
typedef _CloseHandleDart = int Function(int);

typedef _CreateEventNative = IntPtr Function(IntPtr, Int32, Int32, Pointer<Utf16>);
typedef _CreateEventDart = int Function(int, int, int, Pointer<Utf16>);

typedef _WaitForSingleObjectNative = Uint32 Function(IntPtr, Uint32);
typedef _WaitForSingleObjectDart = int Function(int, int);

typedef _GetOverlappedResultNative = Int32 Function(
    IntPtr, Pointer<Uint8>, Pointer<Uint32>, Int32);
typedef _GetOverlappedResultDart = int Function(
    int, Pointer<Uint8>, Pointer<Uint32>, int);

typedef _CancelIoExNative = Int32 Function(IntPtr, Pointer<Uint8>);
typedef _CancelIoExDart = int Function(int, Pointer<Uint8>);

typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

const int fileFlagOverlapped = 0x40000000;
const int errorIoPending = 997;
const int waitObject0 = 0;

void main(List<String> args) {
  final seconds = args.isEmpty ? 10 : (int.tryParse(args.first) ?? 10);
  if (!Platform.isWindows) {
    stdout.writeln('仅支持 Windows');
    return;
  }

  final hid = DynamicLibrary.open('hid.dll');
  final setupapi = DynamicLibrary.open('setupapi.dll');
  final kernel32 = DynamicLibrary.open('kernel32.dll');

  final getHidGuid = hid.lookupFunction<_HidDGetHidGuidNative, _HidDGetHidGuidDart>(
      'HidD_GetHidGuid');
  final getPreparsed = hid.lookupFunction<_HidDGetPreparsedDataNative,
      _HidDGetPreparsedDataDart>('HidD_GetPreparsedData');
  final freePreparsed = hid.lookupFunction<_HidDFreePreparsedDataNative,
      _HidDFreePreparsedDataDart>('HidD_FreePreparsedData');
  final getCaps =
      hid.lookupFunction<_HidPGetCapsNative, _HidPGetCapsDart>('HidP_GetCaps');
  final getUsageValue = hid.lookupFunction<_HidPGetUsageValueNative,
      _HidPGetUsageValueDart>('HidP_GetUsageValue');

  final getClassDevs = setupapi.lookupFunction<
      _SetupDiGetClassDevsNative, _SetupDiGetClassDevsDart>(
    'SetupDiGetClassDevsW',
  );
  final enumInterfaces = setupapi.lookupFunction<
      _SetupDiEnumDeviceInterfacesNative, _SetupDiEnumDeviceInterfacesDart>(
    'SetupDiEnumDeviceInterfaces',
  );
  final getDetail = setupapi.lookupFunction<
      _SetupDiGetDeviceInterfaceDetailNative,
      _SetupDiGetDeviceInterfaceDetailDart>(
    'SetupDiGetDeviceInterfaceDetailW',
  );
  final destroyList = setupapi.lookupFunction<
      _SetupDiDestroyDeviceInfoListNative, _SetupDiDestroyDeviceInfoListDart>(
    'SetupDiDestroyDeviceInfoList',
  );

  final createFile = kernel32
      .lookupFunction<_CreateFileNative, _CreateFileDart>('CreateFileW');
  final readFile = kernel32
      .lookupFunction<_ReadFileNative, _ReadFileDart>('ReadFile');
  final closeHandle = kernel32
      .lookupFunction<_CloseHandleNative, _CloseHandleDart>('CloseHandle');
  final createEvent = kernel32
      .lookupFunction<_CreateEventNative, _CreateEventDart>('CreateEventW');
  final waitForSingleObject = kernel32.lookupFunction<
      _WaitForSingleObjectNative, _WaitForSingleObjectDart>(
    'WaitForSingleObject',
  );
  final getOverlappedResult = kernel32.lookupFunction<
      _GetOverlappedResultNative, _GetOverlappedResultDart>(
    'GetOverlappedResult',
  );
  final cancelIoEx =
      kernel32.lookupFunction<_CancelIoExNative, _CancelIoExDart>('CancelIoEx');
  final getLastError = kernel32
      .lookupFunction<_GetLastErrorNative, _GetLastErrorDart>('GetLastError');

  final guid = calloc<Uint8>(16);
  getHidGuid(guid);

  final devInfo = getClassDevs(guid, 0, 0, digcfPresent | digcfDeviceInterface);
  if (devInfo == 0) {
    stdout.writeln('SetupDiGetClassDevs 失败');
    return;
  }

  final iface = calloc<Uint8>(32)..cast<Uint32>()[0] = 32;
  final detail = calloc<Uint8>(1024);
  final caps = calloc<Uint8>(256);

  final candidates = <String>[];
  try {
    for (var i = 0;; i++) {
      if (enumInterfaces(devInfo, 0, guid, i, iface) == 0) break;
      detail.cast<Uint32>()[0] = 8;
      final ok = getDetail(devInfo, iface, detail, 1024, nullptr, 0);
      if (ok == 0) continue;
      final path = (detail + 4).cast<Utf16>().toDartString();
      final handle = createFile(
          path.toNativeUtf16(), genericRead, fileShareRead | fileShareWrite,
          0, openExisting, 0, 0);
      if (handle == 0 || handle == -1) continue;
      final preparsed = calloc<Pointer<Void>>();
      try {
        if (getPreparsed(handle, preparsed) == 0) continue;
        final pp = preparsed.value;
        if (getCaps(pp, caps) == 0) {
          freePreparsed(pp);
          continue;
        }
        final usage = caps.cast<Uint16>()[0];
        final usagePage = caps.cast<Uint16>()[1];
        final inputLen = caps.cast<Uint16>()[2];
        if (usagePage == hidUsagePageDigitizer) {
          stdout.writeln('发现数位设备 usage=0x${usage.toRadixString(16)} '
              'reportLen=$inputLen\n  $path');
          candidates.add(path);
        }
        freePreparsed(pp);
      } finally {
        calloc.free(preparsed);
        closeHandle(handle);
      }
    }
  } finally {
    destroyList(devInfo);
    calloc.free(iface);
    calloc.free(detail);
    calloc.free(caps);
    calloc.free(guid);
  }

  if (candidates.isEmpty) {
    stdout.writeln('没有找到数位类 HID 集合（笔可能走厂商私有通道）');
    return;
  }

  // 逐个候选开句柄读报告；只统计笔压这一项
  final report = calloc<Uint8>(1024);
  final bufLen = calloc<Uint32>();
  final overlapped = calloc<Uint8>(64);
  final event = createEvent(0, 0, 0, nullptr); // 自动重置事件
  overlapped.cast<IntPtr>()[3] = event; // x64 上 hEvent 在 OVERLAPPED 偏移 24
  for (final path in candidates) {
    final handle = createFile(
        path.toNativeUtf16(), genericRead, fileShareRead | fileShareWrite,
        0, openExisting, fileFlagOverlapped, 0);
    if (handle == 0 || handle == -1) {
      stdout.writeln('打不开（可能被驱动独占）：$path');
      continue;
    }
    final preparsed = calloc<Pointer<Void>>();
    try {
      if (getPreparsed(handle, preparsed) == 0) continue;
      final pp = preparsed.value;
      final capsBytes = calloc<Uint8>(256);
      final value = calloc<Uint32>();
      try {
        getCaps(pp, capsBytes);
        final inputLen = capsBytes.cast<Uint16>()[2];
        stdout.writeln('\n开始读报告 ${seconds}s，reportLen=$inputLen，请用笔画');
        final deadline = DateTime.now().add(Duration(seconds: seconds));
        var reports = 0;
        int? minP;
        int? maxP;
        int? lastP;
        while (DateTime.now().isBefore(deadline)) {
          final res = readFile(handle, report, inputLen, nullptr, overlapped);
          if (res == 0) {
            final err = getLastError();
            if (err != errorIoPending) {
              stdout.writeln('ReadFile 失败 err=$err（设备可能已断开）');
              break;
            }
            final remain = deadline.difference(DateTime.now()).inMilliseconds;
            final wait = waitForSingleObject(event, remain < 1 ? 1 : remain);
            if (wait != waitObject0) {
              // 超时：取消挂起的读，等它真正结束再复用缓冲
              cancelIoEx(handle, overlapped);
              if (getOverlappedResult(handle, overlapped, bufLen, 1) == 0) {
                break;
              }
              continue;
            }
          }
          if (getOverlappedResult(handle, overlapped, bufLen, 0) == 0) {
            if (getLastError() != errorIoPending) break;
            continue;
          }
          reports++;
          final rc = getUsageValue(hidpInput, hidUsagePageDigitizer, 0,
              hidUsageTipPressure, value, pp, report, bufLen.value);
          if (rc == 0) {
            lastP = value.value;
            if (minP == null || lastP < minP) minP = lastP;
            if (maxP == null || lastP > maxP) maxP = lastP;
          }
        }
        stdout.writeln('收到 $reports 个报告');
        stdout.writeln(
            '笔压 raw：last=${lastP ?? '-'} min=${minP ?? '-'} max=${maxP ?? '-'}');
      } finally {
        calloc.free(capsBytes);
        calloc.free(value);
        freePreparsed(pp);
      }
    } finally {
      calloc.free(preparsed);
      closeHandle(handle);
    }
  }
  closeHandle(event);
  calloc.free(overlapped);
  calloc.free(report);
  calloc.free(bufLen);
}
