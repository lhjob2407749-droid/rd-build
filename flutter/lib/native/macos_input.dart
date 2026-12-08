import 'dart:ffi';

typedef _SecondsSinceLastInputNative = Double Function(Int32, Uint32);
typedef _SecondsSinceLastInputDart = double Function(int, int);
typedef _FlagsStateNative = Uint64 Function(Int32);
typedef _FlagsStateDart = int Function(int);

class _ApplicationServices {
  static final _lib = DynamicLibrary.open(
      '/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices');

  static final _secondsSinceLastInput = _lib
      .lookupFunction<_SecondsSinceLastInputNative, _SecondsSinceLastInputDart>(
    'CGEventSourceSecondsSinceLastEventType',
  );

  static final _flagsState =
      _lib.lookupFunction<_FlagsStateNative, _FlagsStateDart>(
          'CGEventSourceFlagsState');
}

const int _kHidSystemState = 1;
const int _kAnyInputEventType = 0xFFFFFFFF;
const int _kControlFlag = 0x40000;
const int _kAlternateFlag = 0x80000;

int getSystemIdleSecondsMac() => _ApplicationServices._secondsSinceLastInput(
        _kHidSystemState, _kAnyInputEventType)
    .floor();

bool isCtrlAltDownMac() {
  final flags = _ApplicationServices._flagsState(_kHidSystemState);
  return flags & _kControlFlag != 0 && flags & _kAlternateFlag != 0;
}
