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
const int _kCommandFlag = 0x100000;

int getSystemIdleSecondsMac() => _ApplicationServices._secondsSinceLastInput(
        _kHidSystemState, _kAnyInputEventType)
    .floor();

bool isCtrlAltDownMac() {
  final flags = _ApplicationServices._flagsState(_kHidSystemState);
  final alt = (flags & _kAlternateFlag) != 0;
  final ctrl = (flags & _kControlFlag) != 0;
  final cmd = (flags & _kCommandFlag) != 0;
  return alt && (ctrl || cmd);
}
