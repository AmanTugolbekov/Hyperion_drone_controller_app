// Checks this app's frame encoder against the protocol's test vectors.
//
//     dart tool/check_protocol.dart
//
// The vectors in test/protocol/vectors.json are a copy of
// reference/vectors.json in the umbrella Hyperion repository, generated from
// its reference/frame.py. Passing them is what makes "the app and the firmware
// agree" a checkable claim rather than a hope: both sides encode to the same
// bytes, and neither had to read the other's code.
//
// Deliberately a plain script rather than a flutter_test suite — it needs no
// Flutter SDK, no pub get and no device, so it runs in CI and on any machine
// with a Dart binary. The code it covers has no Flutter dependency for the
// same reason.

import 'dart:convert';
import 'dart:io';

// A relative import on purpose: it keeps this script runnable with nothing
// but a Dart binary, no `flutter pub get` and no package resolution.
// ignore: avoid_relative_lib_imports
import '../lib/protocol/e88_frame.dart';

final _failures = <String>[];
var _checks = 0;

void equal(Object? got, Object? want, String what) {
  _checks++;
  if (got != want) _failures.add('$what: got $got, want $want');
}

void check(bool condition, String what) {
  _checks++;
  if (!condition) _failures.add(what);
}

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Map<String, dynamic> loadVectors() {
  // Relative to the repository root, which is where this script is run from.
  final file = File('test/protocol/vectors.json');
  if (!file.existsSync()) {
    stderr.writeln('Cannot find ${file.path}. Run this from the repository '
        'root: dart tool/check_protocol.dart');
    exit(2);
  }
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

void checkAxisEncoding(Map<String, dynamic> vectors) {
  for (final case_ in vectors['axis_encoding'] as List) {
    final stick = (case_['stick'] as num).toDouble();
    equal(encodeAxis(stick), case_['wire'], 'axis $stick');
  }
  for (final case_ in vectors['throttle_encoding'] as List) {
    final stick = (case_['stick'] as num).toDouble();
    equal(encodeThrottle(stick), case_['wire'], 'throttle $stick');
  }

  equal(encodeAxis(0), axisNeutral, 'centre is neutral');
  equal(encodeThrottle(0.5), axisNeutral, 'half throttle hovers');
  check(encodeAxis(-1) >= axisMin, 'axis never encodes to 0');
  check(encodeThrottle(0) >= axisMin, 'throttle never encodes to 0');
  equal(encodeAxis(0, 1), axisMax, 'trim saturates');
  equal(encodeAxis(5), axisMax, 'an out-of-range stick is clamped, not wrapped');
}

void checkLegacyFrames(Map<String, dynamic> vectors) {
  for (final case_ in vectors['legacy_frames'] as List) {
    final built = encodeLegacyFrame(
      roll: case_['roll'] as int,
      pitch: case_['pitch'] as int,
      throttle: case_['throttle'] as int,
      yaw: case_['yaw'] as int,
      flags: case_['flags'] as int,
    );
    equal(hex(built), case_['frame'], 'legacy: ${case_['name']}');
    equal(built.length, 9, 'legacy length: ${case_['name']}');
  }
}

void checkDonorDialects(Map<String, dynamic> vectors) {
  for (final case_ in vectors['gl_frames'] as List) {
    final built = encodeGlFrame(
      roll: case_['roll'] as int,
      pitch: case_['pitch'] as int,
      throttle: case_['throttle'] as int,
      yaw: case_['yaw'] as int,
      flags1: case_['flags1'] as int,
      flags2: case_['flags2'] as int,
    );
    equal(hex(built), case_['frame'], 'gl: ${case_['name']}');
    equal(built.length, 21, 'gl length: ${case_['name']}');
  }

  for (final case_ in vectors['wifi8k_frames'] as List) {
    final built = encodeWifi8kFrame(
      roll: case_['roll'] as int,
      pitch: case_['pitch'] as int,
      throttle: case_['throttle'] as int,
      yaw: case_['yaw'] as int,
      flags: case_['flags'] as int,
    );
    equal(hex(built), case_['frame'], 'wifi8k: ${case_['name']}');
    equal(built.length, 8, 'wifi8k length: ${case_['name']}');
  }

  // The trap this dialect is famous for.
  final plain = encodeWifi8kFrame(roll: 128, pitch: 128, throttle: 128, yaw: 128);
  final flagged = encodeWifi8kFrame(
      roll: 128, pitch: 128, throttle: 128, yaw: 128, flags: 0x40);
  equal(flagged[6], plain[6], 'wifi8k checksum ignores the flags byte');
}

void checkFlagTables(Map<String, dynamic> vectors) {
  final legacy = vectors['flags']['legacy'] as Map<String, dynamic>;
  equal(LegacyFlags.takeOff, legacy['take_off'], 'legacy take off');
  equal(LegacyFlags.land, legacy['land'], 'legacy land');
  equal(LegacyFlags.emergencyStop, legacy['emergency_stop'], 'legacy e-stop');
  equal(LegacyFlags.flip, legacy['flip'], 'legacy flip');
  equal(LegacyFlags.headless, legacy['headless'], 'legacy headless');
  equal(LegacyFlags.returnHome, legacy['return_home'], 'legacy RTH');
  equal(LegacyFlags.gyroCalibration, legacy['gyro_calibration'], 'legacy gyro');

  final gl1 = vectors['flags']['gl_flags1'] as Map<String, dynamic>;
  equal(GlFlags1.takeOffOrLand, gl1['take_off'], 'gl take off');
  equal(GlFlags1.takeOffOrLand, gl1['land'], 'gl land shares the bit');
  equal(GlFlags1.emergencyStop, gl1['emergency_stop'], 'gl e-stop');
  equal(GlFlags1.gyroCalibration, gl1['gyro_calibration'], 'gl gyro');
  equal(GlFlags1.flip, gl1['flip'], 'gl flip');

  final gl2 = vectors['flags']['gl_flags2'] as Map<String, dynamic>;
  equal(GlFlags2.headless, gl2['headless'], 'gl headless');
  equal(GlFlags2.altitudeHold, gl2['altitude_hold'], 'gl altitude hold');

  final w8k = vectors['flags']['wifi8k'] as Map<String, dynamic>;
  equal(Wifi8kFlags.takeOff, w8k['take_off'], 'wifi8k take off');
  equal(Wifi8kFlags.land, w8k['land'], 'wifi8k land');
  equal(Wifi8kFlags.emergencyStop, w8k['emergency_stop'], 'wifi8k e-stop');
  equal(Wifi8kFlags.flip, w8k['flip'], 'wifi8k flip');
  equal(Wifi8kFlags.headless, w8k['headless'], 'wifi8k headless');
  equal(Wifi8kFlags.armMotors, w8k['arm_motors'], 'wifi8k arm');
  equal(Wifi8kFlags.gyroCalibration, w8k['gyro_calibration'], 'wifi8k gyro');

  // The whole reason the tables are separate: the same bit does not mean the
  // same thing. If this ever stops being true, the per-dialect switch in
  // E88Protocol is pointless complexity — and if it silently becomes false in
  // one table only, aircraft get stopped instead of landed.
  equal(LegacyFlags.land, GlFlags1.emergencyStop,
      'the known collision: 0x02 lands a Legacy board and stops a GL one');
}

void checkTelemetry(Map<String, dynamic> vectors) {
  final short = E88Reply.parse([0x54, 0, 0, 0, 0])!;
  equal(short.deviceId, 0x54, 'device id');
  equal(short.batteryPercent, null, 'short reply has no battery');
  equal(short.heightMeters, null, 'short reply has no height');

  final long = List<int>.filled(telemetryLongMinLength, 0);
  long[0] = 0x54;
  long[5] = 73;
  long[8] = 25;
  final parsed = E88Reply.parse(long)!;
  equal(parsed.batteryPercent, 73, 'long reply battery');
  equal(parsed.heightMeters, 2.5, 'long reply height in metres');

  final nearly = E88Reply.parse(List<int>.filled(telemetryLongMinLength - 1, 0))!;
  equal(nearly.batteryPercent, null,
      'one byte short of the threshold is still a short reply');

  equal(E88Reply.parse(const <int>[]), null, 'an empty packet parses to null');

  final photo = [0x54, 0, telemetryPhotoButton, 0, 0];
  equal(E88Reply.parse(photo)!.photoButton, true, 'photo button');

  check(!isGlDeviceId(0x54), '0x54 is a legacy board');
  check(isGlDeviceId(90), '90 is a GL board');
  check(isGlDeviceId(103), '103 is a GL board');
  check(!isGlDeviceId(102), '102 is outside the GL range');
}

void checkTiming(Map<String, dynamic> vectors) {
  final timing = vectors['timing'] as Map<String, dynamic>;
  // The app's control loop runs at DroneProtocol.controlHz, which for this
  // family is 25 — the same 40 ms the protocol specifies.
  equal(1000 ~/ (timing['control_period_ms'] as int), 25,
      'the protocol asks for 25 Hz');
  check((timing['failsafe_neutral_ms'] as int) <
          (timing['failsafe_cut_ms'] as int),
      'the aircraft descends before it cuts the motors');
}

void main() {
  final vectors = loadVectors();
  equal(vectors['protocol_version'], '1.0', 'protocol version');

  checkAxisEncoding(vectors);
  checkLegacyFrames(vectors);
  checkDonorDialects(vectors);
  checkFlagTables(vectors);
  checkTelemetry(vectors);
  checkTiming(vectors);

  if (_failures.isNotEmpty) {
    stdout.writeln('FAILED — ${_failures.length} of $_checks checks');
    for (final failure in _failures) {
      stdout.writeln('  $failure');
    }
    exit(1);
  }
  stdout.writeln('ok — $_checks checks against protocol '
      '${vectors['protocol_version']}');
}
