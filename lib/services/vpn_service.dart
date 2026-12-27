import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models/vpn_server.dart';
import 'vpngate_service.dart';

enum VpnStatus { disconnected, connecting, connected, disconnecting }

class VpnService extends ChangeNotifier {
  static const MethodChannel _androidVpnChannel = MethodChannel('com.imask.vpn/vpn');

  VpnStatus _status = VpnStatus.disconnected;
  VpnStatus get status => _status;

  VpnServer? _selectedServer;
  VpnServer? get selectedServer => _selectedServer;

  double _downloadSpeed = 0.0; // in Mbps
  double _uploadSpeed = 0.0;   // in Mbps
  int _connectedSeconds = 0;
  int? _maxContinuousSeconds;
  VoidCallback? onSessionLimitReached;
  VoidCallback? onIosTunnelSetupRequired;
  VoidCallback? onIosManualDisconnectRequired;
  String? _lastErrorCode;
  String? _lastErrorMessage;
  bool _awaitingIosTunnelResume = false;
  Timer? _statsTimer;
  Timer? _durationTimer;

  double get downloadSpeed => _downloadSpeed;
  double get uploadSpeed => _uploadSpeed;
  int get connectedSeconds => _connectedSeconds;
  String? get lastErrorCode => _lastErrorCode;
  String? get lastErrorMessage => _lastErrorMessage;
  String get iosWireGuardConfig => _iosWireGuardConfig;

  void clearError() {
    _lastErrorCode = null;
    _lastErrorMessage = null;
  }

  void setMaxContinuousSeconds(int? seconds) {
    _maxContinuousSeconds = seconds;
  }

  String get formattedDuration {
    final hours = (_connectedSeconds ~/ 3600).toString().padLeft(2, '0');
    final minutes = ((_connectedSeconds % 3600) ~/ 60).toString().padLeft(2, '0');
    final seconds = (_connectedSeconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$seconds';
  }

  // WireGuard keys are supplied at build time, never committed:
  // flutter build <target> --dart-define-from-file=dart_defines.json
  static const String _windowsPrivateKey = String.fromEnvironment('WG_WINDOWS_PRIVATE_KEY');
  static const String _windowsPresharedKey = String.fromEnvironment('WG_WINDOWS_PRESHARED_KEY');
  static const String _androidPrivateKey = String.fromEnvironment('WG_ANDROID_PRIVATE_KEY');
  static const String _androidPresharedKey = String.fromEnvironment('WG_ANDROID_PRESHARED_KEY');
  static const String _iosPrivateKey = String.fromEnvironment('WG_IOS_PRIVATE_KEY');
  static const String _iosPresharedKey = String.fromEnvironment('WG_IOS_PRESHARED_KEY');

  /// Windows Dedicated WireGuard Config (imask-user-1 -> 10.8.0.2)
  static const String _windowsWireGuardConfig = '''[Interface]
PrivateKey = $_windowsPrivateKey
Address = 10.8.0.2/24
DNS = 1.1.1.1
MTU = 1420

[Peer]
PublicKey = E0qU/cE/8tOdyVgpZ/53ga3G3mpO1tNiTLOmd1byt18=
PresharedKey = $_windowsPresharedKey
AllowedIPs = 0.0.0.0/0,::/0
PersistentKeepalive = 25
Endpoint = 129.225.114.149:51820''';

  /// Android Dedicated WireGuard Config (imask-android -> 10.8.0.4)
  static const String _androidWireGuardConfig = '''[Interface]
PrivateKey = $_androidPrivateKey
Address = 10.8.0.4/24
DNS = 1.1.1.1
MTU = 1420

[Peer]
PublicKey = E0qU/cE/8tOdyVgpZ/53ga3G3mpO1tNiTLOmd1byt18=
PresharedKey = $_androidPresharedKey
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
Endpoint = 129.225.114.149:51820''';

  /// iOS Dedicated WireGuard Config (iphone17 -> 10.8.0.3)
  static const String _iosWireGuardConfig = '''[Interface]
PrivateKey = $_iosPrivateKey
Address = 10.8.0.3/24
DNS = 1.1.1.1
MTU = 1280

[Peer]
PublicKey = E0qU/cE/8tOdyVgpZ/53ga3G3mpO1tNiTLOmd1byt18=
PresharedKey = $_iosPresharedKey
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
Endpoint = 129.225.114.149:51820''';

  static final VpnServer _dedicatedOracleServer = VpnServer(
    id: 'oracle-india',
    name: 'iMask Ultra (Dedicated Node)',
    country: 'India (Dedicated)',
    countryCode: 'IN',
    flagEmoji: '🇮🇳',
    continent: 'Asia & Pacific',
    city: 'Hyderabad • Oracle Cloud',
    ip: '129.225.114.149',
    port: 51820,
    protocol: 'WireGuard',
    ping: 24,
    isVip: true,
    configData: _windowsWireGuardConfig,
  );

  // Only Dedicated Server + Actual Live VPN Gate Servers (no mock countries)
  final List<VpnServer> _servers = [_dedicatedOracleServer];

  List<VpnServer> get servers => List.unmodifiable(_servers);

  List<String> get continents => [
        'All',
        'Asia & Pacific',
        'Europe',
        'North America',
        'South America',
        'Africa',
      ];

  bool _isFetchingVpnGate = false;
  bool get isFetchingVpnGate => _isFetchingVpnGate;

  VpnService() {
    _selectedServer = _servers.first;
    fetchVpnGateRelays();
  }

  Future<void> fetchVpnGateRelays() async {
    if (_isFetchingVpnGate) return;
    _isFetchingVpnGate = true;
    notifyListeners();

    try {
      final liveRelays = await VpnGateService.fetchLiveServers();
      if (liveRelays.isNotEmpty) {
        final previousSelectedId = _selectedServer?.id;
        _servers
          ..clear()
          ..add(_dedicatedOracleServer)
          ..addAll(liveRelays);

        if (previousSelectedId != null) {
          final match = _servers.where((s) => s.id == previousSelectedId).toList();
          if (match.isNotEmpty) {
            _selectedServer = match.first;
          } else {
            _selectedServer = _servers.first;
          }
        }
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[iMask VPN] fetchVpnGateRelays error: $e');
    } finally {
      _isFetchingVpnGate = false;
      notifyListeners();
    }
  }

  void resetToDefault() {
    if (_status == VpnStatus.connected || _status == VpnStatus.connecting) {
      disconnect();
    }
    _selectedServer = _servers.first;
    notifyListeners();
  }

  void selectServer(VpnServer server) {
    if (_status == VpnStatus.connected) {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
        _selectedServer = server;
        notifyListeners();
        connect();
      } else {
        disconnect().then((_) {
          _selectedServer = server;
          notifyListeners();
          connect();
        });
      }
    } else {
      _selectedServer = server;
      notifyListeners();
    }
  }

  Future<bool> isNativeTunnelRunning() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return false;
    }
    try {
      final running = await _androidVpnChannel.invokeMethod<bool>('isRunning');
      return running == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> syncWithSystemTunnel() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return false;
    final running = await isNativeTunnelRunning();
    if (running && _status == VpnStatus.disconnected && _awaitingIosTunnelResume) {
      _awaitingIosTunnelResume = false;
      await connect();
      return true;
    } else if (!running && _status == VpnStatus.connected) {
      _status = VpnStatus.disconnected;
      _stopTimers();
      _downloadSpeed = 0.0;
      _uploadSpeed = 0.0;
      _connectedSeconds = 0;
      notifyListeners();
      return false;
    }
    return running;
  }

  Future<bool> shareIosWireGuardConfig() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return false;
    try {
      final ok = await _androidVpnChannel.invokeMethod<bool>(
        'shareWireGuardConfig',
        {'config': _iosWireGuardConfig},
      );
      return ok == true;
    } catch (e) {
      debugPrint('[iMask VPN] shareIosWireGuardConfig error: $e');
      return false;
    }
  }

  Future<bool> openIosProfileInstaller() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return false;
    try {
      final ok = await _androidVpnChannel.invokeMethod<bool>(
        'openExternalUrl',
        {'url': 'http://129.225.114.149:51821/api/ios-profile'},
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openIosAppStoreWireGuard() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return false;
    try {
      final ok = await _androidVpnChannel.invokeMethod<bool>(
        'openExternalUrl',
        {'url': 'https://apps.apple.com/app/wireguard/id1441195209'},
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openIosVpnSettings() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return false;
    try {
      final ok = await _androidVpnChannel.invokeMethod<bool>('openVpnSettings');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  String? _findWireGuardExe() {
    final candidatePaths = [
      r'C:\Program Files\WireGuard\wireguard.exe',
      r'C:\Program Files (x86)\WireGuard\wireguard.exe',
      r'D:\WorkStation\Antigravity\iMask\tools\extracted\WireGuard\wireguard.exe',
      '${Directory.current.path}\\tools\\extracted\\WireGuard\\wireguard.exe',
    ];
    for (final p in candidatePaths) {
      if (File(p).existsSync()) return p;
    }
    return null;
  }

  Future<bool> _isWireGuardServiceInstalled() async {
    try {
      final res = await Process.run('sc.exe', ['query', r'WireGuardTunnel$imask']);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _activateWindowsTunnel(String config) async {
    final wgPath = _findWireGuardExe();
    if (wgPath == null) {
      debugPrint('[iMask VPN] WireGuard executable not found on Windows');
      return false;
    }

    try {
      final tempDir = Directory.systemTemp.path;
      final confFile = File('$tempDir\\imask.conf');
      await confFile.writeAsString(config);

      // Clean up any stale tunnel first ONLY if the service actually exists
      if (await _isWireGuardServiceInstalled()) {
        await Process.run(wgPath, ['/uninstalltunnelservice', 'imask'], runInShell: false);
      }

      // Attempt direct install (succeeds if running as Administrator)
      final res = await Process.run(
        wgPath,
        ['/installtunnelservice', confFile.path],
        runInShell: false,
      );

      // If direct call failed (e.g., Access is denied when not elevated), invoke via PowerShell RunAs
      if (res.exitCode != 0) {
        await Process.run('powershell', [
          '-NoProfile',
          '-WindowStyle',
          'Hidden',
          '-Command',
          'Start-Process "$wgPath" -ArgumentList "/installtunnelservice `"${confFile.path}`"" -Verb RunAs -Wait'
        ]);
      }

      return await _isWireGuardServiceInstalled();
    } catch (e) {
      debugPrint('[iMask VPN] Error activating Windows tunnel: $e');
      return false;
    }
  }

  Future<void> _deactivateWindowsTunnel() async {
    final wgPath = _findWireGuardExe();
    if (wgPath == null) return;

    try {
      // Check if WireGuardTunnel$imask is actually installed before calling /uninstalltunnelservice
      // Prevents wireguard.exe from popping up "The specified service does not exist as an installed service."
      if (!await _isWireGuardServiceInstalled()) {
        return;
      }

      final res = await Process.run(
        wgPath,
        ['/uninstalltunnelservice', 'imask'],
        runInShell: false,
      );

      if (res.exitCode != 0 && await _isWireGuardServiceInstalled()) {
        await Process.run('powershell', [
          '-NoProfile',
          '-WindowStyle',
          'Hidden',
          '-Command',
          'Start-Process "$wgPath" -ArgumentList "/uninstalltunnelservice imask" -Verb RunAs -Wait'
        ]);
      }
    } catch (e) {
      debugPrint('[iMask VPN] Error deactivating Windows tunnel: $e');
    }
  }

  Process? _openVpnProcess;

  String? _findOpenVpnExe() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidatePaths = [
      '$exeDir\\tools\\openvpn\\openvpn.exe',
      '${Directory.current.path}\\tools\\openvpn\\openvpn.exe',
      r'D:\WorkStation\Antigravity\iMask\tools\openvpn\openvpn.exe',
      r'C:\Program Files\iMask VPN\tools\openvpn\openvpn.exe',
      r'C:\Program Files\OpenVPN\bin\openvpn.exe',
      r'C:\Program Files (x86)\OpenVPN\bin\openvpn.exe',
    ];
    for (final p in candidatePaths) {
      if (File(p).existsSync()) return p;
    }
    return null;
  }

  String _prepareOpenVpnConfig(String rawConfig) {
    final buffer = StringBuffer(rawConfig);
    buffer.writeln();
    if (!rawConfig.contains('data-ciphers')) {
      buffer.writeln('data-ciphers AES-128-CBC:AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305');
    }
    if (!rawConfig.contains('redirect-gateway')) {
      buffer.writeln('redirect-gateway def1 bypass-dhcp');
    }
    if (!rawConfig.contains('dhcp-option DNS')) {
      buffer.writeln('dhcp-option DNS 1.1.1.1');
      buffer.writeln('dhcp-option DNS 8.8.8.8');
    }
    buffer.writeln('block-outside-dns');
    return buffer.toString();
  }

  bool _cancelRequested = false;

  Future<bool> _activateWindowsOpenVpnTunnel(String ovpnConfig) async {
    final exe = _findOpenVpnExe();
    if (exe == null) {
      debugPrint('[iMask VPN] OpenVPN binary not found');
      return false;
    }

    try {
      await _deactivateWindowsOpenVpnTunnel();
      if (_cancelRequested) return false;

      final tempDir = Directory.systemTemp.path;
      final confFile = File('$tempDir\\imask_vpngate.ovpn');
      final logFile = File('$tempDir\\imask_openvpn.log');
      if (logFile.existsSync()) {
        try {
          await logFile.delete();
        } catch (_) {}
      }

      await confFile.writeAsString(_prepareOpenVpnConfig(ovpnConfig));

      // Launch OpenVPN directly (app already has requireAdministrator manifest)
      // Fallback to RunAs only if direct launch fails
      try {
        _openVpnProcess = await Process.start(
          exe,
          ['--config', confFile.path, '--log', logFile.path],
          mode: ProcessStartMode.normal,
        );
      } catch (_) {
        await Process.run('powershell', [
          '-NoProfile',
          '-WindowStyle',
          'Hidden',
          '-Command',
          'Start-Process -FilePath "$exe" -ArgumentList \'--config "${confFile.path}" --log "${logFile.path}"\' -Verb RunAs -WindowStyle Hidden'
        ]);
      }

      // Wait up to 9 seconds for "Initialization Sequence Completed" in logFile
      for (int i = 0; i < 18; i++) {
        if (_cancelRequested) {
          await _deactivateWindowsOpenVpnTunnel();
          return false;
        }
        await Future.delayed(const Duration(milliseconds: 500));
        if (_cancelRequested) {
          await _deactivateWindowsOpenVpnTunnel();
          return false;
        }
        if (logFile.existsSync()) {
          final logText = await logFile.readAsString();
          if (logText.contains('Initialization Sequence Completed') &&
              !logText.contains('route addition failed')) {
            return true;
          }
          if (logText.contains('AUTH_FAILED') ||
              logText.contains('Exiting due to fatal error') ||
              logText.contains('Connection refused') ||
              logText.contains('TLS Error:') ||
              logText.contains('All TAP-Windows adapters on this system are currently in use')) {
            debugPrint('[iMask VPN] OpenVPN relay rejected or failed: $logText');
            await _deactivateWindowsOpenVpnTunnel();
            return false;
          }
        }
      }

      await _deactivateWindowsOpenVpnTunnel();
      return false;
    } catch (e) {
      debugPrint('[iMask VPN] Error starting OpenVPN: $e');
      return false;
    }
  }

  Future<void> _deactivateWindowsOpenVpnTunnel() async {
    try {
      if (_openVpnProcess != null) {
        _openVpnProcess!.kill(ProcessSignal.sigterm);
        _openVpnProcess = null;
      }
      final check = await Process.run('tasklist', ['/FI', 'IMAGENAME eq openvpn.exe']);
      if (check.stdout.toString().toLowerCase().contains('openvpn.exe')) {
        final killRes = await Process.run('taskkill', ['/f', '/im', 'openvpn.exe']);
        if (killRes.exitCode != 0) {
          await Process.run('powershell', [
            '-NoProfile',
            '-WindowStyle',
            'Hidden',
            '-Command',
            'Start-Process "taskkill.exe" -ArgumentList "/f /im openvpn.exe" -Verb RunAs -WindowStyle Hidden -Wait'
          ]);
        }
      }
    } catch (_) {}
  }

  Future<void> toggleConnection() async {
    if (_status == VpnStatus.connected || _status == VpnStatus.connecting) {
      _cancelRequested = true;
      await disconnect();
    } else if (_status == VpnStatus.disconnected) {
      _cancelRequested = false;
      await connect();
    }
  }

  Future<bool> _connectWindowsOpenVpnWithSameCountryFailover() async {
    final primary = _selectedServer!;
    if (primary.configData != null && primary.configData!.isNotEmpty) {
      if (await _activateWindowsOpenVpnTunnel(primary.configData!)) {
        return true;
      }
    }
    if (_cancelRequested) return false;

    // Try up to 4 other live relays from the same country code if the chosen volunteer relay rejects or times out
    final sameCountryCandidates = _servers
        .where((s) =>
            s.id != primary.id &&
            s.countryCode == primary.countryCode &&
            s.protocol == 'OpenVPN' &&
            s.configData != null &&
            s.configData!.isNotEmpty)
        .take(4)
        .toList();

    for (final candidate in sameCountryCandidates) {
      if (_cancelRequested) return false;
      debugPrint('[iMask VPN] Primary relay ${primary.ip} failed, trying alternate ${candidate.country} (${candidate.ip})');
      if (await _activateWindowsOpenVpnTunnel(candidate.configData!)) {
        _selectedServer = candidate;
        notifyListeners();
        return true;
      }
    }

    return false;
  }

  Future<bool> _configureAndroidGatewayRoute(VpnServer server) async {
    final isDirect = server.id == 'oracle-india' || server.isVip;
    final mode = isDirect ? 'direct' : 'vpngate';
    final uri = Uri.parse(
      'http://129.225.114.149:51821/api/android-route?mode=$mode&id=${Uri.encodeComponent(server.id)}&countryCode=${Uri.encodeComponent(server.countryCode)}',
    );
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    try {
      final req = await client.getUrl(uri);
      final resp = await req.close().timeout(const Duration(seconds: 28));
      if (resp.statusCode != 200) return isDirect;
      final body = await resp.transform(const SystemEncoding().decoder).join();
      debugPrint('[iMask VPN] Android gateway route response: $body');
      return body.contains('"ok":true');
    } catch (e) {
      debugPrint('[iMask VPN] Android gateway route error: $e');
      return isDirect;
    } finally {
      client.close();
    }
  }

  Future<void> connect() async {
    if (_selectedServer == null) return;

    _cancelRequested = false;
    clearError();
    _status = VpnStatus.connecting;
    notifyListeners();

    bool connectedSuccessfully = true;

    try {
      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)) {
        final isIos = defaultTargetPlatform == TargetPlatform.iOS;
        // 1. Switch Oracle gateway upstream route (either direct India or via chosen VPN Gate OpenVPN relay)
        final routeOk = await _configureAndroidGatewayRoute(_selectedServer!);
        if (_cancelRequested || !routeOk) {
          connectedSuccessfully = false;
          if (!_cancelRequested) {
            _lastErrorCode = 'GATEWAY_ROUTE_FAILED';
            _lastErrorMessage = 'Could not configure upstream VPN gateway route.';
          }
        } else {
          // 2. Activate native Android VpnService or verify/start iOS tunnel
          final granted = await _androidVpnChannel.invokeMethod<bool>(
            'prepareAndConnect',
            {
              'serverName': _selectedServer!.country,
              'serverIp': _selectedServer!.ip,
              'protocol': _selectedServer!.protocol,
              'config': isIos ? _iosWireGuardConfig : _androidWireGuardConfig,
            },
          );
          connectedSuccessfully = granted == true;
          if (connectedSuccessfully) {
            _awaitingIosTunnelResume = false;
          }
        }
      } else if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
        if (_selectedServer!.protocol == 'OpenVPN' &&
            _selectedServer!.configData != null &&
            _selectedServer!.configData!.isNotEmpty) {
          connectedSuccessfully = await _connectWindowsOpenVpnWithSameCountryFailover();
        } else {
          final config = (_selectedServer?.configData?.isNotEmpty ?? false)
              ? _selectedServer!.configData!
              : _windowsWireGuardConfig;
          connectedSuccessfully = await _activateWindowsTunnel(config);
        }
      }
    } on PlatformException catch (e) {
      debugPrint('[iMask VPN] connect PlatformException (${e.code}): ${e.message}');
      _lastErrorCode = e.code;
      _lastErrorMessage = e.message;
      connectedSuccessfully = false;
      if (e.code == 'IOS_TUNNEL_SETUP_REQUIRED') {
        _awaitingIosTunnelResume = true;
        onIosTunnelSetupRequired?.call();
      }
    } catch (e) {
      debugPrint('[iMask VPN] connect error: $e');
      _lastErrorCode = 'CONNECT_ERROR';
      _lastErrorMessage = e.toString();
      connectedSuccessfully = false;
    }

    if (!connectedSuccessfully || _cancelRequested) {
      _status = VpnStatus.disconnected;
      notifyListeners();
      return;
    }

    await Future.delayed(const Duration(milliseconds: 300));
    if (_cancelRequested) {
      _status = VpnStatus.disconnected;
      notifyListeners();
      return;
    }

    _status = VpnStatus.connected;
    _connectedSeconds = 0;
    _startTimers();
    notifyListeners();
  }

  Future<void> disconnect() async {
    _cancelRequested = true;
    _awaitingIosTunnelResume = false;
    _status = VpnStatus.disconnecting;
    notifyListeners();

    try {
      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)) {
        await _androidVpnChannel.invokeMethod('disconnect');
        unawaited(_configureAndroidGatewayRoute(_dedicatedOracleServer));
      } else if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
        await _deactivateWindowsTunnel();
        await _deactivateWindowsOpenVpnTunnel();
      }
    } on PlatformException catch (e) {
      debugPrint('[iMask VPN] disconnect PlatformException (${e.code}): ${e.message}');
      if (e.code == 'IOS_MANUAL_DISCONNECT') {
        _lastErrorCode = e.code;
        _lastErrorMessage = e.message;
        _status = VpnStatus.connected;
        _startTimers();
        notifyListeners();
        onIosManualDisconnectRequired?.call();
        return;
      }
    } catch (e) {
      debugPrint('[iMask VPN] disconnect error: $e');
    }

    await Future.delayed(const Duration(milliseconds: 600));

    _status = VpnStatus.disconnected;
    _stopTimers();
    _downloadSpeed = 0.0;
    _uploadSpeed = 0.0;
    _connectedSeconds = 0;
    notifyListeners();
  }

  void _startTimers() {
    _stopTimers();
    final random = Random();

    _durationTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      _connectedSeconds++;
      if (_maxContinuousSeconds != null && _connectedSeconds >= _maxContinuousSeconds!) {
        onSessionLimitReached?.call();
        disconnect();
      }
      notifyListeners();
    });

    _statsTimer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (_status == VpnStatus.connected) {
        final isVip = _selectedServer?.isVip ?? false;
        final baseDown = isVip ? 78.0 : 32.0;
        final baseUp = isVip ? 38.0 : 15.0;

        _downloadSpeed = double.parse((baseDown + random.nextDouble() * 20 - 10).toStringAsFixed(1));
        _uploadSpeed = double.parse((baseUp + random.nextDouble() * 10 - 5).toStringAsFixed(1));
        notifyListeners();
      }
    });
  }

  void _stopTimers() {
    _durationTimer?.cancel();
    _statsTimer?.cancel();
    _durationTimer = null;
    _statsTimer = null;
  }

  @override
  void dispose() {
    _stopTimers();
    super.dispose();
  }
}
