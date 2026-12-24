// Wintab 探针：在没有 Flutter 窗口的情况下验证 wintab32.dll 能否用
// 我们的 LOGCONTEXT 布局打开上下文、读到压力。
//
// 用法（在项目根目录）：dart run tool/wintab_probe.dart [秒数]
// 提示：运行后把笔放到板面上画几圈，看输出的压力值是否随力度变化。
//
// 之所以单独写：`lib/services/pen_pressure_windows.dart` 优先用本进程窗口，
// 拿不到时退回桌面窗口；这里直接用 GetDesktopWindow 复现同一条路径（实测
// 桌面句柄也能成功建上下文），用来诊断驱动是否可用、每包 2 个 DWORD 的
// 假设是否成立。

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

const int kLogContextSize = 172;
const int kPkStatus = 0x0002;
const int kPkNormalPressure = 0x0400;
const int kWtiDefContext = 3;
const int kWtiDevices = 100;
const int kDvcNormalPressure = 15;
const int kWtiInterface = 1;
const int kIfcWintabId = 1;
const int kDvcName = 1;
const int kDvcDevices = 6;
const int offPktRate = 60;
const int offPktData = 64;
const int offPktMode = 68;
const int offMoveMask = 72;

typedef _WtInfoANative = Uint32 Function(Uint32, Uint32, Pointer<Uint8>);
typedef _WtInfoADart = int Function(int, int, Pointer<Uint8>);
typedef _WtOpenANative = Pointer<Void> Function(IntPtr, Pointer<Uint8>, Int32);
typedef _WtOpenADart = Pointer<Void> Function(int, Pointer<Uint8>, int);
typedef _WtPacketsGetNative = Int32 Function(
    Pointer<Void>, Int32, Pointer<Uint8>);
typedef _WtPacketsGetDart = int Function(Pointer<Void>, int, Pointer<Uint8>);
typedef _WtCloseNative = Int32 Function(Pointer<Void>);
typedef _WtCloseDart = int Function(Pointer<Void>);
typedef _GetWindowHandleNative = IntPtr Function();
typedef _GetWindowHandleDart = int Function();

void main(List<String> args) {
  final seconds = args.isEmpty ? 5 : (int.tryParse(args.first) ?? 5);
  final lib = DynamicLibrary.open('wintab32.dll');
  final wtInfoA = lib.lookupFunction<_WtInfoANative, _WtInfoADart>('WTInfoA');
  final wtOpenA = lib.lookupFunction<_WtOpenANative, _WtOpenADart>('WTOpenA');
  final wtPacketsGet = lib
      .lookupFunction<_WtPacketsGetNative, _WtPacketsGetDart>('WTPacketsGet');
  final wtClose = lib.lookupFunction<_WtCloseNative, _WtCloseDart>('WTClose');

  final ctx = calloc<Uint8>(512);
  final axis = calloc<Uint8>(64);
  try {
    final size = wtInfoA(kWtiDefContext, 0, ctx);
    stdout.writeln('WTInfoA(WTI_DEFCONTEXT) size = $size（预期 $kLogContextSize）');
    if (size != kLogContextSize) {
      stdout.writeln('布局假设不成立，终止');
      return;
    }

    final u32 = ctx.cast<Uint32>();
    u32[offPktRate ~/ 4] = 100;
    u32[offPktData ~/ 4] = kPkStatus | kPkNormalPressure;
    u32[offPktMode ~/ 4] = 0;
    u32[offMoveMask ~/ 4] = kPkNormalPressure;

    final hwnd = DynamicLibrary.open('user32.dll')
        .lookupFunction<_GetWindowHandleNative, _GetWindowHandleDart>(
            'GetDesktopWindow')();
    stdout.writeln('GetDesktopWindow = 0x${hwnd.toRadixString(16)}');

    final hctx = wtOpenA(hwnd, ctx, 1);
    if (hctx == nullptr) {
      stdout.writeln('WTOpenA 失败：没有数位板、驱动未就绪或 32/64 位不匹配');
      return;
    }
    stdout.writeln('WTOpenA 成功，hctx = 0x${hctx.address.toRadixString(16)}');

    var maxPressure = 1023;
    final axisSize = wtInfoA(kWtiDevices, kDvcNormalPressure, axis);
    if (axisSize >= 8) {
      final axMin = axis.cast<Int32>()[0];
      final axMax = axis.cast<Int32>()[1];
      if (axMax > 0) maxPressure = axMax;
      stdout.writeln('AXIS size=$axisSize axMin=$axMin axMax=$axMax');
    } else {
      stdout.writeln('AXIS 读取失败（size=$axisSize），按 1023 归一化');
    }

    const packetBytes = 8;
    const maxPackets = 512;

    // 驱动 / 设备身份：判断到底是哪家 Wintab 驱动、有没有设备
    for (final entry in const [
      ('WTI_INTERFACE/IFC_WINTABID', kWtiInterface, kIfcWintabId),
      ('WTI_DEVICES/DVC_NAME', kWtiDevices, kDvcName),
    ]) {
      final buf = calloc<Uint8>(512);
      try {
        final n = wtInfoA(entry.$2, entry.$3, buf);
        stdout.writeln(n > 0
            ? '${entry.$1} = "${buf.cast<Utf8>().toDartString()}"'
            : '${entry.$1} = 无数据（size=$n）');
      } finally {
        calloc.free(buf);
      }
    }
    final devBuf = calloc<Uint8>(256);
    try {
      final n = wtInfoA(kWtiDevices, kDvcDevices, devBuf);
      if (n >= 4) {
        final idx = devBuf.cast<Uint32>();
        final list = [for (var i = 0; i < n ~/ 4; i++) idx[i]];
        stdout.writeln('设备数 = ${list.length}，索引 = $list');
      } else {
        stdout.writeln('设备列表读取为空（size=$n）');
      }
    } finally {
      calloc.free(devBuf);
    }
    final packets = calloc<Uint8>(maxPackets * packetBytes);
    try {
      final deadline = DateTime.now().add(Duration(seconds: seconds));
      var seen = 0;
      double? lastPressure;
      double? minPressure;
      double? maxPressureSeen;
      var lastStatus = 0;
      while (DateTime.now().isBefore(deadline)) {
        final count = wtPacketsGet(hctx, maxPackets, packets);
        if (count > 0) {
          final words = packets.cast<Uint32>();
          for (var i = 0; i < count; i++) {
            lastStatus = words[i * 2];
            final raw = words[i * 2 + 1];
            final p = (raw / maxPressure).clamp(0.0, 1.0);
            lastPressure = p;
            if (minPressure == null || p < minPressure) minPressure = p;
            if (maxPressureSeen == null || p > maxPressureSeen) {
              maxPressureSeen = p;
            }
          }
          seen += count;
        }
        sleep(const Duration(milliseconds: 16));
      }
      stdout.writeln('$seconds 秒内收到 $seen 个包');
      stdout.writeln('最后状态位 = 0x${lastStatus.toRadixString(16)}，'
          '最后压力 = ${lastPressure?.toStringAsFixed(3) ?? '无'}'
          '（范围 ${minPressure?.toStringAsFixed(3) ?? '-'} ~ '
          '${maxPressureSeen?.toStringAsFixed(3) ?? '-'}）');
      stdout.writeln(seen == 0
          ? '提示：此时没有笔在板面上（Wintab 只在笔进入感应/接触时发包）'
          : '包长与假设一致（每包 2 个 DWORD）');
    } finally {
      calloc.free(packets);
      wtClose(hctx);
    }
  } finally {
    calloc.free(ctx);
    calloc.free(axis);
  }
}
