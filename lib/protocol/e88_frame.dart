/// Frame encoding for the E88 family, kept apart from the socket code so it
/// can be tested without a drone, a phone or even Flutter.
///
/// This is the client side of the contract in the umbrella repository's
/// `docs/PROTOCOL.md`. Every constant and every frame here is covered by the
/// test vectors in `test/protocol/vectors.json`, which are generated from that
/// repository's `reference/frame.py`. If this file and the vectors disagree,
/// `tool/check_protocol.dart` fails — which is the point: the app and the
/// firmware agree because both pass the same vectors, not because someone
/// compared two documents by eye.
library;

import 'dart:typed_data';

/// Which dialect of the E88 family a particular drone speaks. The board inside
/// an "E88" varies by production batch, so this is detected at connect time
/// rather than assumed.
enum E88Variant {
  /// `03 66 …` 9-byte frames on UDP 7099, answered with a status packet.
  legacy7099,

  /// `03 66 14 …` 21-byte frames on UDP 7099, used by newer GL boards.
  gl7099,

  /// `66 …` 8-byte frames on UDP 8090, unlocked by a mode switch on 8080.
  /// One-way: these boards send nothing back.
  wifi8k,
}

/// Command bits. **These differ per dialect** — on a GL board `0x02` cuts the
/// motors, where on a Legacy board it lands gently. Nothing but the dialect's
/// own table may be used to build its frames; see `docs/PROTOCOL.md` §3.
abstract final class LegacyFlags {
  static const int takeOff = 0x01;
  static const int land = 0x02;
  static const int emergencyStop = 0x04;
  static const int flip = 0x08;
  static const int headless = 0x10;
  static const int returnHome = 0x20;
  static const int gyroCalibration = 0x80;
}

abstract final class GlFlags1 {
  /// One bit toggles both take-off and landing on these boards.
  static const int takeOffOrLand = 0x01;
  static const int emergencyStop = 0x02;
  static const int gyroCalibration = 0x04;
  static const int flip = 0x08;
}

abstract final class GlFlags2 {
  static const int headless = 0x01;

  /// These boards expect altitude hold set on every frame.
  static const int altitudeHold = 0x02;
}

abstract final class Wifi8kFlags {
  static const int takeOff = 0x01;
  static const int land = 0x02;
  static const int emergencyStop = 0x04;
  static const int flip = 0x08;
  static const int headless = 0x10;

  /// Required before take-off will lift on this board.
  static const int armMotors = 0x40;
  static const int gyroCalibration = 0x80;
}

/// Axis range. 0 is never transmitted; `docs/PROTOCOL.md` §2.2 explains why
/// the reason is not known, and why firmware treats a 0 as a malformed frame.
const int axisMin = 1;
const int axisNeutral = 128;
const int axisMax = 255;

/// Maps a -1..1 stick position, plus trim, to the 1..255 wire value.
int encodeAxis(double value, [double trim = 0]) {
  final scaled = ((value + trim).clamp(-1.0, 1.0) * 127) + axisNeutral;
  return scaled.round().clamp(axisMin, axisMax);
}

/// Maps a 0..1 throttle position to the 1..255 wire value.
///
/// Throttle is one-sided on the wire even where the stick springs back to
/// centre: 0.5 encodes as 128, which means "hold altitude".
int encodeThrottle(double value) =>
    ((value.clamp(0.0, 1.0) * 254).round() + 1).clamp(axisMin, axisMax);

/// The 9-byte Legacy frame — the only dialect Hyperion's own firmware will
/// speak. `docs/PROTOCOL.md` §2.1.
Uint8List encodeLegacyFrame({
  required int roll,
  required int pitch,
  required int throttle,
  required int yaw,
  int flags = 0,
}) {
  final frame = Uint8List.fromList([
    0x03, 0x66, roll, pitch, throttle, yaw, flags, 0, 0x99,
  ]);
  frame[7] = roll ^ pitch ^ throttle ^ yaw ^ flags;
  return frame;
}

/// The 21-byte GL frame. `docs/PROTOCOL.md` §4.1.
///
/// Byte 2 is `0x14` — 20, the number of bytes that follow the start byte.
/// Bytes 9–18 are sent as zero and their purpose is unknown.
Uint8List encodeGlFrame({
  required int roll,
  required int pitch,
  required int throttle,
  required int yaw,
  int flags1 = 0,
  int flags2 = GlFlags2.altitudeHold,
}) {
  final frame = Uint8List(21);
  frame[0] = 0x03;
  frame[1] = 0x66;
  frame[2] = 0x14;
  frame[3] = roll;
  frame[4] = pitch;
  frame[5] = throttle;
  frame[6] = yaw;
  frame[7] = flags1;
  frame[8] = flags2;
  frame[19] = roll ^ pitch ^ throttle ^ yaw ^ flags1 ^ flags2;
  frame[20] = 0x99;
  return frame;
}

/// The 8-byte WIFI_8K frame. `docs/PROTOCOL.md` §4.2.
///
/// Note the narrower checksum: it covers the axes only and never the flags.
/// Including them is the most common way to build a frame these boards
/// silently ignore.
Uint8List encodeWifi8kFrame({
  required int roll,
  required int pitch,
  required int throttle,
  required int yaw,
  int flags = 0,
}) {
  final frame = Uint8List.fromList([
    0x66, roll, pitch, throttle, yaw, flags, 0, 0x99,
  ]);
  frame[6] = roll ^ pitch ^ throttle ^ yaw;
  return frame;
}

/// Device ids that identify a GL board, from a reply's first byte.
bool isGlDeviceId(int id) =>
    (id >= 90 && id <= 101) || id == 82 || id == 85 || id == 88 || id == 103;

/// Replies shorter than this carry no battery and no height.
/// `docs/PROTOCOL.md` §8.1.
const int telemetryLongMinLength = 15;

/// Offsets inside a long reply.
const int _telemetryBatteryOffset = 5;
const int _telemetryHeightOffset = 8;

/// Offset 2 reports the physical remote's shutter buttons.
const int telemetryPhotoButton = 0x4D;
const int telemetryVideoButton = 0x58;

/// What a reply actually contains — and nothing more.
///
/// The reference aircraft answers with five zero-ish bytes and no telemetry at
/// all, so battery and height come back null for it rather than being read out
/// of bytes that do not hold them.
class E88Reply {
  const E88Reply({
    required this.deviceId,
    this.batteryPercent,
    this.heightMeters,
    this.photoButton = false,
    this.videoButton = false,
  });

  final int deviceId;
  final int? batteryPercent;
  final double? heightMeters;
  final bool photoButton;
  final bool videoButton;

  /// Returns null for a packet too short to name a device.
  static E88Reply? parse(List<int> packet) {
    if (packet.isEmpty) return null;
    final long = packet.length >= telemetryLongMinLength;
    return E88Reply(
      deviceId: packet[0],
      batteryPercent: long ? packet[_telemetryBatteryOffset] : null,
      // Decimetres on the wire.
      heightMeters: long ? packet[_telemetryHeightOffset] / 10.0 : null,
      photoButton: packet.length > 2 && packet[2] == telemetryPhotoButton,
      videoButton: packet.length > 2 && packet[2] == telemetryVideoButton,
    );
  }
}

/// One queued command: the flag bits, and how many frames they ride on.
///
/// Commands queue rather than combine. Take-off (`0x01`) and land (`0x02`)
/// OR'd together are `0x03`, which appears in no dialect's table and which
/// firmware cannot interpret; see `docs/PROTOCOL.md` §6.3.
class PendingCommand {
  PendingCommand({this.flags1 = 0, this.flags2 = 0, required this.repeats});

  final int flags1;
  final int flags2;
  int repeats;
}
