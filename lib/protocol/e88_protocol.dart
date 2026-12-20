import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'drone_protocol.dart';
import 'e88_frame.dart';
import 'jpeg_framer.dart';

export 'e88_frame.dart' show E88Variant;

/// Eachine E88 / E58 / LSRC-style drones.
///
/// Two things make this family different from the generic clones, and either
/// one alone is enough to make the drone ignore everything:
///
///  * Control does not live on the port the app connects to. Depending on the
///    board it is UDP 7099 or UDP 8090 — never 8080, which only carries the
///    mode switch.
///  * The drone boots bound to its physical RF remote and discards Wi-Fi
///    control until it is explicitly switched over.
///
/// The wire format itself lives in [e88_frame.dart], which has no Flutter
/// dependency and is covered by `tool/check_protocol.dart`. This class owns
/// only the sockets, the timers and the state machine.
class E88Protocol implements DroneProtocol {
  // Mode switch, sent to port 8080 on wifi8k boards.
  static final Uint8List _enterWifiMode = Uint8List.fromList([0x42, 0x76]);
  static final Uint8List _exitWifiMode = Uint8List.fromList([0x42, 0x77]);

  // Heartbeat for the 7099 boards; also what provokes the first telemetry
  // packet, which is how the variant is identified.
  static final Uint8List _heartbeat = Uint8List.fromList([0x01, 0x01]);

  static const int _portModeSwitch = 8080;
  static const int _portWifi8kControl = 8090;
  static const int _port7099 = 7099;

  /// How long a 7099 board may stay silent before the pilot is told the link
  /// is gone. `docs/PROTOCOL.md` §6: the same 500 ms at which the aircraft
  /// itself stops trusting stale sticks.
  static const Duration _replyTimeout = Duration(milliseconds: 500);

  /// Repeat counts, from `docs/PROTOCOL.md` §6.2. A single command packet is
  /// routinely lost, so commands ride on several consecutive frames; the two
  /// that matter most ride on more.
  static const int _repeatsDefault = 10;
  static const int _repeatsEmergency = 25;
  static const int _repeatsGyro = 20;

  RawDatagramSocket? _socket;
  InternetAddress? _address;
  DroneEndpoint? _endpoint;

  final _telemetry = StreamController<Telemetry>.broadcast();
  final _video = StreamController<List<int>>.broadcast();
  final _log = StreamController<String>.broadcast();

  final JpegFramer _inlineFramer = JpegFramer();

  Timer? _heartbeatTimer;
  Timer? _watchdogTimer;

  E88Variant _variant = E88Variant.legacy7099;
  bool _sawReply = false;

  /// When the drone last said anything. Null until it does.
  DateTime? _lastReplyAt;

  /// Whether the pilot has already been told the link went quiet, so the log
  /// records the transition rather than one line every quarter second.
  bool _linkLostReported = false;

  /// Last status packet seen, so repeats are not logged.
  String? _lastTelemetryHex;
  bool _motorsUnlocked = false;

  /// Commands waiting to go out, oldest first. They queue rather than merge;
  /// see [PendingCommand].
  final Queue<PendingCommand> _commands = Queue<PendingCommand>();

  E88Variant get variant => _variant;

  @override
  String get id => 'e88';

  @override
  String get displayName => 'Eachine E88 / E58 / LSRC';

  /// `wifi-ufo` is first because that is what the reference E88 actually
  /// advertises (`WIFI-UFO-8c4225`). The generic dialect also claims `ufo`,
  /// and this protocol is registered ahead of it so the more specific match
  /// wins — otherwise an E88 is driven with the wrong frame format and simply
  /// ignores the pilot.
  @override
  List<String> get ssidHints => const [
        'wifi-ufo',
        'ufo',
        'e88',
        'e58',
        'lsrc',
        'hfun',
        'jy',
        'wifi-8k',
        'wifi_8k',
        'gd',
      ];

  @override
  DroneEndpoint get defaultEndpoint => const DroneEndpoint(
        host: '192.168.1.1',
        commandPort: _port7099,
        videoPort: 8888,
      );

  /// The RC UFO app plays `rtsp://192.168.1.1:7070/webcam` through FFmpeg, and
  /// the drone serves MJPEG over RTP there. That is the only camera path on
  /// this family — there is no raw-JPEG UDP stream to listen for.
  static const int _rtspPort = 7070;
  static const String _rtspPath = 'webcam';

  @override
  VideoTransport get videoTransport => VideoTransport.rtsp;

  @override
  String? get videoUrl {
    final host = _endpoint?.host;
    if (host == null) return null;
    return 'rtsp://$host:$_rtspPort/$_rtspPath';
  }

  @override
  bool get throttleIsBidirectional => true;

  @override
  int get controlHz => 25;

  @override
  Stream<Telemetry> get telemetry => _telemetry.stream;

  @override
  Stream<List<int>> get videoFrames => _video.stream;

  @override
  Stream<String> get log => _log.stream;

  @override
  Future<bool> connect(DroneEndpoint endpoint) async {
    await disconnect();
    _endpoint = endpoint;
    _sawReply = false;
    _motorsUnlocked = false;
    _lastReplyAt = null;
    _linkLostReported = false;

    try {
      _address = InternetAddress(endpoint.host);
    } on ArgumentError {
      _log.add('Bad drone address: ${endpoint.host}');
      return false;
    }

    _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    _socket!.listen(_onSocketEvent);

    // The 7099 boards answer, so try them first: a reply is proof, while the
    // wifi8k path can only ever be assumed.
    if (await _probe7099()) {
      _startHeartbeat();
      _startWatchdog();
      _log.add('E88 variant: ${_variant.name}');
      return true;
    }

    _log.add('No answer on $_port7099, trying the 8080/8090 mode switch');
    _variant = E88Variant.wifi8k;
    await _enterWifi8kMode();
    _startHeartbeat();

    // These boards stay silent even when they are working, so a missing reply
    // is not proof of failure. Report success and let the pilot judge. No
    // watchdog either: there is nothing to watch, and a "link lost" warning
    // that fires on every healthy flight teaches the pilot to ignore it.
    _log.add(_sawReply
        ? 'Drone answered on the mode-switch path'
        : 'No telemetry (normal for this board) — the link cannot be checked, '
            'try the sticks');
    return true;
  }

  /// Sends heartbeats and waits for the telemetry that identifies the board.
  Future<bool> _probe7099() async {
    if (_address == null) return false;

    _log.add('Probing UDP $_port7099…');
    for (var i = 0; i < 12; i++) {
      _send(_heartbeat, _port7099);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (_sawReply) return true;
    }
    return false;
  }

  Future<void> _enterWifi8kMode() async {
    _log.add('Switching drone from RF remote to Wi-Fi control');
    // Repeated because the drone drops packets while it switches radios.
    for (var i = 0; i < 6; i++) {
      _send(_enterWifiMode, _portModeSwitch);
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    if (_variant == E88Variant.wifi8k) {
      // Idle keepalive for a board that never answers.
      //
      // UNVERIFIED, and known to disagree with this dialect's own frame: the
      // field positions line up with a control frame at zero throttle, but the
      // envelope does not — control frames start 0x66 and end 0x99, this one
      // starts 0xAA and ends 0x55. One of the two must be wrong. Because these
      // boards send nothing back, neither can be confirmed from traffic, and
      // no WIFI_8K board has been available since this was noticed. Left
      // exactly as it has always been rather than guessed at: see
      // `docs/PROTOCOL.md` §4.2, "Open question".
      final keepAlive = Uint8List.fromList(
          [0xAA, 0x80, 0x80, 0x00, 0x80, 0x00, 0x80, 0x55]);
      _heartbeatTimer = Timer.periodic(
        const Duration(milliseconds: 790),
        (_) => _send(keepAlive, _portWifi8kControl),
      );
    } else {
      _heartbeatTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _send(_heartbeat, _port7099),
      );
    }
  }

  /// Watches for the replies stopping.
  ///
  /// The reply carries no battery and no altitude, but it does prove the
  /// aircraft is alive — and that is exactly what a pilot cannot otherwise
  /// tell. Without this the app sits at "connected" with a confident-looking
  /// HUD while the drone is off, out of range or on its back.
  void _startWatchdog() {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _checkLink(),
    );
  }

  void _checkLink() {
    final last = _lastReplyAt;
    if (last == null) return;
    final silentFor = DateTime.now().difference(last);
    if (silentFor <= _replyTimeout) return;

    if (!_linkLostReported) {
      _linkLostReported = true;
      _log.add('Link lost — no reply for ${silentFor.inMilliseconds} ms');
    }
    _telemetry.add(Telemetry(linkAlive: false, flying: _motorsUnlocked));
  }

  void _send(Uint8List bytes, int port) {
    final socket = _socket;
    final address = _address;
    if (socket == null || address == null) return;
    try {
      socket.send(bytes, address, port);
    } on SocketException catch (e) {
      _log.add('send failed: ${e.message}');
    }
  }

  void _onSocketEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _socket?.receive();
    if (datagram == null) return;

    final data = datagram.data;

    // A few boards push camera frames down the control socket.
    if (data.length > 4 && data[0] == 0xFF && data[1] == 0xD8) {
      for (final frame in _inlineFramer.add(data)) {
        _video.add(frame);
      }
      return;
    }

    if (data.isEmpty) return;

    _lastReplyAt = DateTime.now();
    if (_linkLostReported) {
      _linkLostReported = false;
      _log.add('Link back');
    }

    // These boards repeat the same status packet several times a second, so
    // only a change is worth recording. Logging every one buries the rest of
    // the diagnostics.
    final hex = data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    if (hex != _lastTelemetryHex) {
      _lastTelemetryHex = hex;
      _log.add('RX ${data.length}B: $hex');
      debugPrint('[tlm] ${data.length}B $hex');
    }

    final reply = E88Reply.parse(data);
    if (reply == null) return;

    if (!_sawReply) {
      _sawReply = true;
      _variant =
          isGlDeviceId(reply.deviceId) ? E88Variant.gl7099 : E88Variant.legacy7099;
      _log.add('Telemetry from device id ${reply.deviceId} → ${_variant.name}');
      if (reply.batteryPercent == null) {
        // Worth saying once: the pilot will otherwise wonder where the battery
        // indicator went, and "this board does not send one" is the answer.
        _log.add('This board sends no battery or altitude — '
            '${data.length}B reply, ${telemetryLongMinLength}B needed');
      }
    }

    // The drone expects the shutter buttons on its physical remote to be
    // acknowledged, or it keeps resending them.
    if (reply.photoButton) {
      _send(Uint8List.fromList([0x09, 0x01]), _port7099);
    } else if (reply.videoButton) {
      _send(Uint8List.fromList([0x09, 0x02]), _port7099);
    }

    _telemetry.add(Telemetry(
      batteryPercent: reply.batteryPercent,
      heightMeters: reply.heightMeters,
      flying: _motorsUnlocked,
      linkAlive: true,
    ));
  }

  @override
  void sendControl(ControlInput input) {
    if (_socket == null || _address == null) return;

    final roll = encodeAxis(input.roll, input.rollTrim);
    final pitch = encodeAxis(input.pitch, input.pitchTrim);
    final yaw = encodeAxis(input.yaw, input.yawTrim);
    // Throttle arrives as 0..1 with 0.5 meaning "hold altitude".
    final throttle = encodeThrottle(input.throttle);

    // At most one command per frame, and only the one at the head of the
    // queue: merging two into a single flags byte produces a value no board
    // has a meaning for.
    var flags1 = 0;
    var flags2 = 0;
    if (_commands.isNotEmpty) {
      final command = _commands.first;
      flags1 = command.flags1;
      flags2 = command.flags2;
      if (--command.repeats <= 0) _commands.removeFirst();
    }

    switch (_variant) {
      case E88Variant.legacy7099:
        if (input.headless) flags1 |= LegacyFlags.headless;
        _send(
          encodeLegacyFrame(
            roll: roll,
            pitch: pitch,
            throttle: throttle,
            yaw: yaw,
            flags: flags1,
          ),
          _port7099,
        );

      case E88Variant.gl7099:
        if (input.headless) flags2 |= GlFlags2.headless;
        flags2 |= GlFlags2.altitudeHold;
        _send(
          encodeGlFrame(
            roll: roll,
            pitch: pitch,
            throttle: throttle,
            yaw: yaw,
            flags1: flags1,
            flags2: flags2,
          ),
          _port7099,
        );

      case E88Variant.wifi8k:
        if (input.headless) flags1 |= Wifi8kFlags.headless;
        _send(
          encodeWifi8kFrame(
            roll: roll,
            pitch: pitch,
            throttle: throttle,
            yaw: yaw,
            flags: flags1,
          ),
          _portWifi8kControl,
        );
    }
  }

  /// Queues a command behind whatever is already going out.
  void _queue(int flags1, {int flags2 = 0, int repeats = _repeatsDefault}) {
    _commands.add(PendingCommand(
      flags1: flags1,
      flags2: flags2,
      repeats: repeats,
    ));
  }

  /// Puts a command at the head of the queue, dropping everything behind it.
  /// Only emergency stop may do this.
  void _queueImmediately(int flags1, {int repeats = _repeatsEmergency}) {
    _commands.clear();
    _commands.addFirst(PendingCommand(flags1: flags1, repeats: repeats));
  }

  @override
  Future<void> takeOff() async {
    _motorsUnlocked = true;
    switch (_variant) {
      case E88Variant.wifi8k:
        // This board arms the motors separately before it will lift off. The
        // two commands queue in order, so the arm finishes before the take-off
        // starts without anyone having to time a delay.
        _queue(Wifi8kFlags.armMotors, repeats: 6);
        _queue(Wifi8kFlags.takeOff);
      case E88Variant.gl7099:
        _queue(GlFlags1.takeOffOrLand);
      case E88Variant.legacy7099:
        _queue(LegacyFlags.takeOff);
    }
  }

  @override
  Future<void> land() async {
    _motorsUnlocked = false;
    switch (_variant) {
      case E88Variant.gl7099:
        _queue(GlFlags1.takeOffOrLand);
      case E88Variant.legacy7099:
        _queue(LegacyFlags.land);
      case E88Variant.wifi8k:
        _queue(Wifi8kFlags.land);
    }
  }

  @override
  Future<void> emergencyStop() async {
    _motorsUnlocked = false;
    switch (_variant) {
      case E88Variant.gl7099:
        _queueImmediately(GlFlags1.emergencyStop);
      case E88Variant.legacy7099:
        _queueImmediately(LegacyFlags.emergencyStop);
      case E88Variant.wifi8k:
        _queueImmediately(Wifi8kFlags.emergencyStop);
    }
    // Also send the dedicated stop command, which the 7099 boards honour even
    // when a control frame is lost.
    if (_variant != E88Variant.wifi8k) {
      _send(Uint8List.fromList([0x08, 0x01]), _port7099);
    }
  }

  @override
  Future<void> calibrateGyro() async {
    switch (_variant) {
      case E88Variant.gl7099:
        _queue(GlFlags1.gyroCalibration, repeats: _repeatsGyro);
      case E88Variant.legacy7099:
        _queue(LegacyFlags.gyroCalibration, repeats: _repeatsGyro);
      case E88Variant.wifi8k:
        _queue(Wifi8kFlags.gyroCalibration, repeats: _repeatsGyro);
    }
  }

  @override
  Future<void> flip() async {
    switch (_variant) {
      case E88Variant.gl7099:
        _queue(GlFlags1.flip);
      case E88Variant.legacy7099:
        _queue(LegacyFlags.flip);
      case E88Variant.wifi8k:
        _queue(Wifi8kFlags.flip);
    }
  }

  @override
  Future<void> setVideoEnabled(bool enabled) async {
    // Nothing to open or probe: the RTSP player owns the stream.
    _log.add(enabled ? 'Camera: ${videoUrl ?? "unknown"}' : 'Camera off');
  }

  @override
  Future<void> disconnect() async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _inlineFramer.reset();

    if (_variant == E88Variant.wifi8k && _socket != null) {
      _send(_exitWifiMode, _portModeSwitch);
    }

    _socket?.close();
    _socket = null;
    _address = null;
    _commands.clear();
    _lastReplyAt = null;
    _linkLostReported = false;
  }
}
