import 'dart:ffi' hide Size;

import 'package:ffi/ffi.dart';

import 'package:win32/win32.dart' as win32;

/// Get windows target build number.
///
/// [Note]
/// Please use this function wrapped with `Platform.isWindows`.
int getWindowsTargetBuildNumber_() {
  final rtlGetVersion = DynamicLibrary.open('ntdll.dll').lookupFunction<
      Void Function(Pointer<win32.OSVERSIONINFOEX>),
      void Function(Pointer<win32.OSVERSIONINFOEX>)>('RtlGetVersion');
  final osVersionInfo = _getOSVERSIONINFOEXPointer();
  rtlGetVersion(osVersionInfo);
  int buildNumber = osVersionInfo.ref.dwBuildNumber;
  calloc.free(osVersionInfo);
  return buildNumber;
}

/// Whether Ctrl and Alt are both held in this Windows session.
bool isCtrlAltDown_() {
  const vkControl = 0x11;
  const vkMenu = 0x12;
  return (win32.GetAsyncKeyState(vkControl) & 0x8000) != 0 &&
      (win32.GetAsyncKeyState(vkMenu) & 0x8000) != 0;
}

/// Seconds since the last keyboard or mouse input in this Windows session.
///
/// [Note]
/// Please use this function wrapped with `Platform.isWindows`.
int getSystemIdleSeconds_() {
  final info = calloc<win32.LASTINPUTINFO>();
  try {
    info.ref.cbSize = sizeOf<win32.LASTINPUTINFO>();
    if (win32.GetLastInputInfo(info) == 0) return 0;
    final now = win32.GetTickCount() & 0xffffffff;
    final last = info.ref.dwTime & 0xffffffff;
    return ((now - last) & 0xffffffff) ~/ 1000;
  } finally {
    calloc.free(info);
  }
}

/// Get Windows OS version pointer
///
/// [Note]
/// Please use this function wrapped with `Platform.isWindows`.
Pointer<win32.OSVERSIONINFOEX> _getOSVERSIONINFOEXPointer() {
  final pointer = calloc<win32.OSVERSIONINFOEX>();
  pointer.ref
    ..dwOSVersionInfoSize = sizeOf<win32.OSVERSIONINFOEX>()
    ..dwBuildNumber = 0
    ..dwMajorVersion = 0
    ..dwMinorVersion = 0
    ..dwPlatformId = 0
    ..szCSDVersion = ''
    ..wServicePackMajor = 0
    ..wServicePackMinor = 0
    ..wSuiteMask = 0
    ..wProductType = 0
    ..wReserved = 0;
  return pointer;
}
