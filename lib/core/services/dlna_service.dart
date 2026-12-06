import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:device_info_plus/device_info_plus.dart';
import '../platform/platform_detector.dart';
import './service_locator.dart';

class _EventSubscription {
  final String sid;
  final String service; // AVTransport | RenderingControl | ConnectionManager
  final String callbackUrl;
  int seq = 0;
  DateTime expiresAt;
  int consecutiveFailures = 0;

  _EventSubscription({
    required this.sid,
    required this.service,
    required this.callbackUrl,
    required this.expiresAt,
  });

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

/// DLNA 渲染器服务 (DMR - Digital Media Renderer)
/// 遵循 UPnP 1.0 / DLNA 1.50 规范，支持手机端主流视频 App 发现、投屏、续播、进度拖动、音量/静音与事件同步
class DlnaService {
  static final DlnaService _instance = DlnaService._internal();
  factory DlnaService() => _instance;
  DlnaService._internal();

  // SSDP 多播地址和端口
  static const String _ssdpAddress = '239.255.255.250';
  static const int _ssdpPort = 1900;
  static const String _serverHeader = 'Lotus IPTV/1.0 UPnP/1.0 DLNADOC/1.50';
  static final RegExp _virtualInterfacePattern = RegExp(
    r'(virtual|vmware|vbox|docker|veth|br-|virbr|tun|utun|tap|tailscale|zerotier|clash|mihomo|sing-box|wireguard|^wg\d|p2p|dummy|rmnet|ccmni|ap0|swlan)',
    caseSensitive: false,
  );

  // 服务端口（优先 8200，被占用时自动顺延）
  int _httpPort = 8200;

  // 设备信息
  String _deviceUuid = '';
  String _deviceName = 'Lotus IPTV';
  String? _localIp;
  List<String> _localIps = [];
  int _bootId = 1;

  // 服务状态
  RawDatagramSocket? _ssdpSocket;
  HttpServer? _httpServer;
  HttpClient? _eventHttpClient;
  Timer? _notifyTimer; // SSDP 定时广播 & IP 变化检测
  bool _isRunning = false;
  bool _isStarting = false;
  final Random _random = Random();

  // 播放回调
  Function(String url, String? title)? onPlayUrl;
  Function()? onResume;
  Function()? onPause;
  Function()? onStop;
  Function(int volume)? onSetVolume;
  Function(bool muted)? onSetMute;
  Function(Duration position)? onSeek;

  // 当前播放状态
  // 状态: NO_MEDIA_PRESENT, STOPPED, TRANSITIONING, PLAYING, PAUSED_PLAYBACK
  String _transportState = 'NO_MEDIA_PRESENT';
  String _currentUri = '';
  String _currentMetaData = '';
  String _currentTitle = '';
  String _nextUri = '';
  String _nextMetaData = '';
  Duration _currentPosition = Duration.zero;
  Duration _currentDuration = Duration.zero;
  int _volume = 100;
  bool _muted = false;
  DateTime? _playStartTime; // 播放开始时间，用于位置插值
  int _playGeneration = 0; // 防止旧 300ms 过渡定时器覆盖最新状态
  int _sidCounter = 0;

  // GENA 事件订阅管理 (SID -> subscription)
  final Map<String, _EventSubscription> _eventSubscriptions = {};

  bool get isRunning => _isRunning;
  String get deviceName => _deviceName;
  String? get localIp => _localIp;
  int get httpPort => _httpPort;

  /// 启动 DLNA 服务
  Future<bool> start({String? customName}) async {
    if (_isRunning) return true;
    if (_isStarting) return false;
    _isStarting = true;

    try {
      // 生成设备 UUID
      await _generateDeviceUuid();

      if (customName != null && customName.trim().isNotEmpty) {
        _deviceName = customName.trim();
      }

      // 获取本地局域网 IP 列表
      await _refreshLocalIps();
      if (_localIp == null) {
        ServiceLocator.log.d('DLNA: 无法获取本地局域网 IP');
        return false;
      }

      // Android 设备需持有 Wi-Fi MulticastLock，否则网卡会丢弃 SSDP M-SEARCH 组播包导致手机搜不到电视
      if (Platform.isAndroid) {
        await PlatformDetector.setMulticastLock(true);
      }

      _bootId = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      _eventHttpClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 3)
        ..idleTimeout = const Duration(seconds: 10);

      // 启动 HTTP 服务器
      if (!await _startHttpServer()) {
        await _cleanupPartialStart();
        return false;
      }

      // 启动 SSDP 服务
      if (!await _startSsdpService()) {
        await _cleanupPartialStart();
        return false;
      }

      _isRunning = true;
      ServiceLocator.log
          .d('DLNA: 服务已启动 - $_deviceName ($_localIp:$_httpPort)');
      return true;
    } catch (e) {
      ServiceLocator.log.d('DLNA: 启动失败 - $e');
      await _cleanupPartialStart();
      return false;
    } finally {
      _isStarting = false;
    }
  }

  Future<void> _cleanupPartialStart() async {
    _notifyTimer?.cancel();
    _notifyTimer = null;
    _ssdpSocket?.close();
    _ssdpSocket = null;
    await _httpServer?.close(force: true);
    _httpServer = null;
    _eventHttpClient?.close(force: true);
    _eventHttpClient = null;
    if (Platform.isAndroid) {
      await PlatformDetector.setMulticastLock(false);
    }
  }

  /// 停止 DLNA 服务
  Future<void> stop() async {
    if (!_isRunning) return;

    _isRunning = false;
    _playGeneration++;

    // 取消定时器
    _notifyTimer?.cancel();
    _notifyTimer = null;

    // 发送完整 SSDP byebye 通知（全部 6 个 UPnP 通知类型）
    _sendSsdpByebye();

    // 等待一下让 byebye 消息发出
    await Future.delayed(const Duration(milliseconds: 100));

    // 清理订阅与共享 HTTP 客户端（避免 Socket / FD 泄漏）
    _eventSubscriptions.clear();
    _eventHttpClient?.close(force: true);
    _eventHttpClient = null;

    _ssdpSocket?.close();
    _ssdpSocket = null;
    await _httpServer?.close(force: true);
    _httpServer = null;

    if (Platform.isAndroid) {
      await PlatformDetector.setMulticastLock(false);
    }

    ServiceLocator.log.d('DLNA: 服务已停止');
  }

  /// 获取标准 UPnP MediaRenderer 全部 6 组 (NT/ST, USN)
  List<MapEntry<String, String>> _getSsdpTargets() {
    return [
      MapEntry('upnp:rootdevice', '$_deviceUuid::upnp:rootdevice'),
      MapEntry(_deviceUuid, _deviceUuid),
      MapEntry(
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        '$_deviceUuid::urn:schemas-upnp-org:device:MediaRenderer:1',
      ),
      MapEntry(
        'urn:schemas-upnp-org:service:AVTransport:1',
        '$_deviceUuid::urn:schemas-upnp-org:service:AVTransport:1',
      ),
      MapEntry(
        'urn:schemas-upnp-org:service:RenderingControl:1',
        '$_deviceUuid::urn:schemas-upnp-org:service:RenderingControl:1',
      ),
      MapEntry(
        'urn:schemas-upnp-org:service:ConnectionManager:1',
        '$_deviceUuid::urn:schemas-upnp-org:service:ConnectionManager:1',
      ),
    ];
  }

  /// 发送 SSDP byebye 通知（设备下线）
  void _sendSsdpByebye() {
    final socket = _ssdpSocket;
    if (socket == null) return;

    final multicastAddr = InternetAddress(_ssdpAddress);
    final targets = _getSsdpTargets();

    try {
      for (int round = 0; round < 2; round++) {
        for (final entry in targets) {
          final byebye = 'NOTIFY * HTTP/1.1\r\n'
              'HOST: $_ssdpAddress:$_ssdpPort\r\n'
              'NT: ${entry.key}\r\n'
              'NTS: ssdp:byebye\r\n'
              'USN: ${entry.value}\r\n'
              'BOOTID.UPNP.ORG: $_bootId\r\n'
              'CONFIGID.UPNP.ORG: 1\r\n'
              '\r\n';
          socket.send(utf8.encode(byebye), multicastAddr, _ssdpPort);
        }
      }
    } catch (_) {
      // 忽略关闭阶段发送错误
    }
  }

  /// 更新播放状态（由播放器定时或事件回调同步）
  void updatePlayState({
    String? state,
    Duration? position,
    Duration? duration,
    bool? muted,
  }) {
    bool avtChanged = false;
    bool rcsChanged = false;

    if (state != null && state != _transportState) {
      _transportState = state;
      if (state == 'PLAYING') {
        _playStartTime = DateTime.now();
      } else {
        _playStartTime = null;
      }
      avtChanged = true;
    }

    if (position != null) {
      _currentPosition = position.isNegative ? Duration.zero : position;
      if (_transportState == 'PLAYING') {
        _playStartTime = DateTime.now();
      }
    }

    if (duration != null) {
      _currentDuration = duration.isNegative ? Duration.zero : duration;
    }

    if (muted != null && muted != _muted) {
      _muted = muted;
      rcsChanged = true;
    }

    if (avtChanged) {
      _notifySubscribersForService('AVTransport');
    }
    if (rcsChanged) {
      _notifySubscribersForService('RenderingControl');
    }
  }

  /// 生成稳定的设备 UUID（去除非法字符确保 UDN/USN 符合 UPnP 规范）
  Future<void> _generateDeviceUuid() async {
    try {
      final deviceInfo = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        final safeId = _sanitizeUuidPart(info.id);
        final safeModel = info.model.trim();
        _deviceUuid = 'uuid:$safeId-lotus-iptv';
        _deviceName =
            safeModel.isNotEmpty ? 'Lotus IPTV ($safeModel)' : 'Lotus IPTV';
      } else if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        final safeId = _sanitizeUuidPart(info.deviceId);
        final safeName = info.computerName.trim();
        _deviceUuid = 'uuid:$safeId-lotus-iptv';
        _deviceName =
            safeName.isNotEmpty ? 'Lotus IPTV ($safeName)' : 'Lotus IPTV';
      } else {
        _deviceUuid =
            'uuid:lotus-iptv-${DateTime.now().millisecondsSinceEpoch}';
      }
    } catch (_) {
      _deviceUuid = 'uuid:lotus-iptv-${DateTime.now().millisecondsSinceEpoch}';
    }
  }

  String _sanitizeUuidPart(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^a-zA-Z0-9-]'), '');
    if (cleaned.isEmpty) {
      return DateTime.now().millisecondsSinceEpoch.toString();
    }
    return cleaned.toLowerCase();
  }

  /// 刷新本机局域网 IPv4 地址（智能跳过虚拟网卡/VPN/蜂窝网络并优先真实 LAN 地址）
  Future<bool> _refreshLocalIps() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );

      final scored = <MapEntry<int, String>>[];
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        if (_virtualInterfacePattern.hasMatch(name)) continue;

        final isPhysicalLan = name.contains('wlan') ||
            name.contains('eth') ||
            name.contains('en') ||
            name.contains('wi-fi') ||
            name.contains('wifi') ||
            name.contains('ethernet');

        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (addr.isLoopback || ip.startsWith('169.254.')) continue;
          // 跳过 CGNAT 100.64.0.0/10（常为 Tailscale 等虚拟组网）
          if (_isCgnatAddress(ip)) continue;

          int score = isPhysicalLan ? 10 : 0;
          if (ip.startsWith('192.168.')) {
            score += 30;
          } else if (ip.startsWith('10.')) {
            score += 20;
          } else if (_isPrivate172(ip)) {
            score += 15;
          } else {
            score += 5;
          }
          scored.add(MapEntry(score, ip));
        }
      }

      // 若全部被过滤，兜底取任意非回环 IPv4
      if (scored.isEmpty) {
        for (final iface in interfaces) {
          for (final addr in iface.addresses) {
            if (!addr.isLoopback && !addr.address.startsWith('169.254.')) {
              scored.add(MapEntry(1, addr.address));
            }
          }
        }
      }

      if (scored.isEmpty) return false;

      scored.sort((a, b) => b.key.compareTo(a.key));
      final ips = <String>[];
      for (final entry in scored) {
        if (!ips.contains(entry.value)) {
          ips.add(entry.value);
        }
      }

      final previousIp = _localIp;
      _localIps = ips;
      _localIp = ips.first;
      return previousIp != _localIp;
    } catch (_) {
      return false;
    }
  }

  bool _isPrivate172(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4 || parts[0] != '172') return false;
    final second = int.tryParse(parts[1]) ?? -1;
    return second >= 16 && second <= 31;
  }

  bool _isCgnatAddress(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4 || parts[0] != '100') return false;
    final second = int.tryParse(parts[1]) ?? -1;
    return second >= 64 && second <= 127;
  }

  /// 多网卡环境下优先返回与请求端同 /24 网段的本机 IP
  String _selectLocalIpForRemote(InternetAddress remoteAddress) {
    final remoteParts = remoteAddress.address.split('.');
    if (remoteParts.length == 4 && _localIps.length > 1) {
      final prefix = '${remoteParts[0]}.${remoteParts[1]}.${remoteParts[2]}.';
      for (final ip in _localIps) {
        if (ip.startsWith(prefix)) return ip;
      }
      final prefix16 = '${remoteParts[0]}.${remoteParts[1]}.';
      for (final ip in _localIps) {
        if (ip.startsWith(prefix16)) return ip;
      }
    }
    return _localIp ?? '127.0.0.1';
  }

  /// 启动 HTTP 服务器（优先 8200，端口冲突时自动顺延 8200~8210 或系统分配）
  Future<bool> _startHttpServer() async {
    for (int port = 8200; port <= 8210; port++) {
      try {
        _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, port);
        _httpPort = _httpServer!.port;
        _httpServer!.listen(
          _handleHttpRequest,
          onError: (e) => ServiceLocator.log.d('DLNA: HTTP Server 异常 - $e'),
        );
        return true;
      } catch (_) {
        // 端口被占用，尝试下一个
      }
    }
    try {
      _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      _httpPort = _httpServer!.port;
      _httpServer!.listen(
        _handleHttpRequest,
        onError: (e) => ServiceLocator.log.d('DLNA: HTTP Server 异常 - $e'),
      );
      return true;
    } catch (e) {
      ServiceLocator.log.d('DLNA: HTTP 服务器启动失败 - $e');
      return false;
    }
  }

  /// 在所有合法局域网网卡上加入 SSDP 组播组
  Future<void> _joinMulticastOnLanInterfaces(RawDatagramSocket socket) async {
    final multicastAddr = InternetAddress(_ssdpAddress);
    int joinedCount = 0;

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );
      for (final iface in interfaces) {
        final hasMatchedIp = iface.addresses.any((a) => _localIps.contains(a.address));
        if (!hasMatchedIp) continue;
        try {
          socket.joinMulticast(multicastAddr, iface);
          joinedCount++;
        } catch (_) {
          // 某些接口不支持指定网卡 join，忽略继续尝试其他接口
        }
      }
    } catch (_) {}

    if (joinedCount == 0) {
      try {
        socket.joinMulticast(multicastAddr);
      } catch (e) {
        ServiceLocator.log.d('DLNA: 默认接口加入组播组失败 - $e');
      }
    }
  }

  /// 启动 SSDP 服务
  Future<bool> _startSsdpService() async {
    try {
      // Windows 不支持 SO_REUSEPORT，设置 reusePort: true 会直接抛异常并误回退到随机端口导致无法接收 M-SEARCH！
      try {
        _ssdpSocket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          _ssdpPort,
          reuseAddress: true,
          reusePort: !Platform.isWindows,
        );
      } catch (_) {
        try {
          _ssdpSocket = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4,
            _ssdpPort,
            reuseAddress: true,
          );
        } catch (e) {
          ServiceLocator.log.d('DLNA: 1900 端口被独占，回退到随机端口（仅主动广播）- $e');
          _ssdpSocket = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4,
            0,
            reuseAddress: true,
          );
        }
      }

      await _joinMulticastOnLanInterfaces(_ssdpSocket!);

      // 设置多播 TTL 与回环
      try {
        _ssdpSocket!.multicastHops = 4;
        _ssdpSocket!.multicastLoopback = true;
      } catch (_) {}

      // 监听 SSDP 请求
      _ssdpSocket!.listen((event) {
        if (event == RawSocketEvent.read) {
          while (true) {
            final datagram = _ssdpSocket?.receive();
            if (datagram == null) break;
            _handleSsdpRequest(datagram);
          }
        }
      }, onError: (e) {
        ServiceLocator.log.d('DLNA: SSDP 监听异常 - $e');
      });

      // 立即发送 2 轮 NOTIFY 广播（短间隔快速曝光，不阻塞启动过久）
      _sendSsdpNotify();
      Future.delayed(const Duration(milliseconds: 400), () {
        if (_isRunning) _sendSsdpNotify();
      });

      // 定期刷新 IP（应对 DHCP 变更/有线无线切换）+ 发送 SSDP NOTIFY + 清理过期事件订阅
      _notifyTimer = Timer.periodic(const Duration(seconds: 20), (_) async {
        if (!_isRunning) return;
        final ipChanged = await _refreshLocalIps();
        if (ipChanged && _ssdpSocket != null) {
          ServiceLocator.log.d('DLNA: 检测到局域网 IP 变化为 $_localIp，重新加入组播组');
          await _joinMulticastOnLanInterfaces(_ssdpSocket!);
        }
        _pruneExpiredSubscriptions();
        _sendSsdpNotify();
      });

      return true;
    } catch (e) {
      ServiceLocator.log.d('DLNA: SSDP 启动失败 - $e');
      return false;
    }
  }

  /// 处理 SSDP M-SEARCH 请求（严格按请求 ST 返回匹配响应，避免严格客户端丢包）
  void _handleSsdpRequest(Datagram datagram) {
    if (!_isRunning || _localIp == null) return;

    final message = utf8.decode(datagram.data, allowMalformed: true);
    if (!message.startsWith('M-SEARCH')) return;

    final stMatch = RegExp(r'^ST:\s*(.+)$', multiLine: true, caseSensitive: false)
        .firstMatch(message);
    if (stMatch == null) return;
    final requestedSt = stMatch.group(1)!.trim();
    final requestedStLower = requestedSt.toLowerCase();

    final allTargets = _getSsdpTargets();
    final List<MapEntry<String, String>> matchedTargets;

    if (requestedStLower == 'ssdp:all') {
      matchedTargets = allTargets;
    } else {
      matchedTargets = allTargets
          .where((entry) => entry.key.toLowerCase() == requestedStLower)
          .toList();
    }

    if (matchedTargets.isEmpty) return;

    // 遵循 MX 延迟规范，加入轻量随机抖动避免局域网多设备同时回包碰撞
    final mxMatch = RegExp(r'^MX:\s*(\d+)', multiLine: true, caseSensitive: false)
        .firstMatch(message);
    final mx = (int.tryParse(mxMatch?.group(1) ?? '') ?? 1).clamp(1, 3);
    final delayMs = _random.nextInt(min(mx * 120, 350));

    final locationIp = _selectLocalIpForRemote(datagram.address);
    final remoteAddr = datagram.address;
    final remotePort = datagram.port;

    Future.delayed(Duration(milliseconds: delayMs), () {
      if (!_isRunning) return;
      for (final target in matchedTargets) {
        _sendSsdpResponse(
          remoteAddr,
          remotePort,
          st: target.key,
          usn: target.value,
          locationIp: locationIp,
        );
      }
    });
  }

  /// 发送 SSDP M-SEARCH 单播响应
  void _sendSsdpResponse(
    InternetAddress address,
    int port, {
    required String st,
    required String usn,
    required String locationIp,
  }) {
    final socket = _ssdpSocket;
    if (socket == null) return;

    final response = 'HTTP/1.1 200 OK\r\n'
        'CACHE-CONTROL: max-age=1800\r\n'
        'DATE: ${HttpDate.format(DateTime.now().toUtc())}\r\n'
        'EXT:\r\n'
        'LOCATION: http://$locationIp:$_httpPort/description.xml\r\n'
        'SERVER: $_serverHeader\r\n'
        'ST: $st\r\n'
        'USN: $usn\r\n'
        'BOOTID.UPNP.ORG: $_bootId\r\n'
        'CONFIGID.UPNP.ORG: 1\r\n'
        '\r\n';

    try {
      socket.send(utf8.encode(response), address, port);
    } catch (_) {}
  }

  /// 发送 SSDP NOTIFY ssdp:alive 广播（覆盖完整 6 组 UPnP 标识）
  void _sendSsdpNotify() {
    final socket = _ssdpSocket;
    final ip = _localIp;
    if (socket == null || ip == null) return;

    final multicastAddr = InternetAddress(_ssdpAddress);
    final targets = _getSsdpTargets();

    try {
      for (final entry in targets) {
        final notify = 'NOTIFY * HTTP/1.1\r\n'
            'HOST: $_ssdpAddress:$_ssdpPort\r\n'
            'CACHE-CONTROL: max-age=1800\r\n'
            'LOCATION: http://$ip:$_httpPort/description.xml\r\n'
            'NT: ${entry.key}\r\n'
            'NTS: ssdp:alive\r\n'
            'SERVER: $_serverHeader\r\n'
            'USN: ${entry.value}\r\n'
            'BOOTID.UPNP.ORG: $_bootId\r\n'
            'CONFIGID.UPNP.ORG: 1\r\n'
            '\r\n';
        socket.send(utf8.encode(notify), multicastAddr, _ssdpPort);
      }
    } catch (_) {}
  }

  /// 统一写出 XML 响应（显式 UTF-8 Content-Length，兼容不支持 chunked 传输的投屏客户端）
  Future<void> _sendXmlResponse(
    HttpRequest request,
    String xml, {
    int statusCode = 200,
    bool includeExt = false,
  }) async {
    final bytes = utf8.encode(xml);
    final res = request.response;
    res.statusCode = statusCode;
    res.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
    res.headers.set('Server', _serverHeader);
    res.headers.set('Date', HttpDate.format(DateTime.now().toUtc()));
    if (includeExt) {
      res.headers.set('EXT', '');
    }
    res.headers.contentLength = bytes.length;
    if (request.method != 'HEAD') {
      res.add(bytes);
    }
    await res.close();
  }

  /// 处理 HTTP 请求
  void _handleHttpRequest(HttpRequest request) async {
    final path = request.uri.path;

    try {
      if (path == '/description.xml' || path == '/desc.xml') {
        await _handleDeviceDescription(request);
      } else if (path == '/AVTransport/scpd.xml') {
        await _sendXmlResponse(request, _getAvTransportScpd());
      } else if (path == '/RenderingControl/scpd.xml') {
        await _sendXmlResponse(request, _getRenderingControlScpd());
      } else if (path == '/ConnectionManager/scpd.xml') {
        await _sendXmlResponse(request, _getConnectionManagerScpd());
      } else if (path == '/AVTransport/control') {
        await _handleAvTransportControl(request);
      } else if (path == '/RenderingControl/control') {
        await _handleRenderingControlControl(request);
      } else if (path == '/ConnectionManager/control') {
        await _handleConnectionManagerControl(request);
      } else if (path.endsWith('/event')) {
        await _handleEventSubscription(request);
      } else {
        request.response.statusCode = 404;
        request.response.headers.contentLength = 0;
        await request.response.close();
      }
    } catch (e) {
      ServiceLocator.log.d('DLNA: HTTP 处理错误 ($path) - $e');
      try {
        request.response.statusCode = 500;
        await request.response.close();
      } catch (_) {}
    }
  }

  /// 处理 GENA 事件订阅（支持新订阅、续期 Renewal、取消订阅）
  Future<void> _handleEventSubscription(HttpRequest request) async {
    final path = request.uri.path;
    final service = path.contains('RenderingControl')
        ? 'RenderingControl'
        : path.contains('ConnectionManager')
            ? 'ConnectionManager'
            : 'AVTransport';

    if (request.method == 'SUBSCRIBE') {
      final callback = request.headers.value('CALLBACK');
      final existingSid = request.headers.value('SID');
      final timeoutSec = _parseTimeoutSeconds(request.headers.value('TIMEOUT'));
      final expiresAt = DateTime.now().add(Duration(seconds: timeoutSec));

      // 续期请求：带 SID 且不带 CALLBACK
      if (callback == null && existingSid != null && existingSid.isNotEmpty) {
        final sub = _eventSubscriptions[existingSid];
        if (sub == null || sub.isExpired) {
          _eventSubscriptions.remove(existingSid);
          request.response.statusCode = 412; // Precondition Failed
          request.response.headers.contentLength = 0;
          await request.response.close();
          return;
        }
        sub.expiresAt = expiresAt;
        sub.consecutiveFailures = 0;

        request.response.statusCode = 200;
        request.response.headers.set('SID', sub.sid);
        request.response.headers.set('TIMEOUT', 'Second-$timeoutSec');
        request.response.headers.set('Server', _serverHeader);
        request.response.headers.contentLength = 0;
        await request.response.close();
        return;
      }

      // 新建订阅
      final urlMatch =
          callback != null ? RegExp(r'<([^>]+)>').firstMatch(callback) : null;
      if (urlMatch == null) {
        request.response.statusCode = 412;
        request.response.headers.contentLength = 0;
        await request.response.close();
        return;
      }

      final sid = 'uuid:lotus-sub-${DateTime.now().millisecondsSinceEpoch}-${++_sidCounter}';
      _eventSubscriptions[sid] = _EventSubscription(
        sid: sid,
        service: service,
        callbackUrl: urlMatch.group(1)!,
        expiresAt: expiresAt,
      );

      request.response.statusCode = 200;
      request.response.headers.set('SID', sid);
      request.response.headers.set('TIMEOUT', 'Second-$timeoutSec');
      request.response.headers.set('Server', _serverHeader);
      request.response.headers.contentLength = 0;
      await request.response.close();

      // UPnP 规范要求订阅确认后立即发送初始 SEQ=0 事件
      unawaited(_sendEventNotification(sid));
    } else if (request.method == 'UNSUBSCRIBE') {
      final sid = request.headers.value('SID');
      if (sid != null) {
        _eventSubscriptions.remove(sid);
      }
      request.response.statusCode = 200;
      request.response.headers.contentLength = 0;
      await request.response.close();
    } else {
      request.response.statusCode = 405;
      request.response.headers.contentLength = 0;
      await request.response.close();
    }
  }

  int _parseTimeoutSeconds(String? raw) {
    if (raw == null || raw.isEmpty) return 1800;
    final match = RegExp(r'Second-(\d+)', caseSensitive: false).firstMatch(raw);
    if (match == null) return 1800;
    return (int.tryParse(match.group(1)!) ?? 1800).clamp(60, 3600);
  }

  void _pruneExpiredSubscriptions() {
    _eventSubscriptions.removeWhere((_, sub) => sub.isExpired);
  }

  /// 发送 GENA 事件通知（复用共享 HttpClient、递增 SEQ、回收响应流、自动踢除死客户端）
  Future<void> _sendEventNotification(String sid) async {
    final sub = _eventSubscriptions[sid];
    final client = _eventHttpClient;
    if (sub == null || client == null || !_isRunning) return;
    if (sub.isExpired) {
      _eventSubscriptions.remove(sid);
      return;
    }

    final seq = sub.seq;
    sub.seq = (sub.seq >= 2147483647) ? 1 : (sub.seq + 1);

    try {
      final uri = Uri.parse(sub.callbackUrl);
      final req = await client
          .openUrl('NOTIFY', uri)
          .timeout(const Duration(seconds: 3));

      final body = _buildEventBodyForService(sub.service);
      final bytes = utf8.encode(body);

      req.headers.set('Content-Type', 'text/xml; charset="utf-8"');
      req.headers.set('NT', 'upnp:event');
      req.headers.set('NTS', 'upnp:propchange');
      req.headers.set('SID', sub.sid);
      req.headers.set('SEQ', seq.toString());
      req.headers.contentLength = bytes.length;
      req.add(bytes);

      final res = await req.close().timeout(const Duration(seconds: 3));
      await res.drain<void>().timeout(const Duration(seconds: 2));
      sub.consecutiveFailures = 0;
    } catch (_) {
      sub.consecutiveFailures++;
      if (sub.consecutiveFailures >= 3) {
        _eventSubscriptions.remove(sid);
      }
    }
  }

  String _buildEventBodyForService(String service) {
    if (service == 'RenderingControl') {
      final muteVal = _muted ? '1' : '0';
      final lastChange =
          '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/RCS/">'
          '<InstanceID val="0">'
          '<Mute channel="Master" val="$muteVal"/>'
          '<Volume channel="Master" val="$_volume"/>'
          '</InstanceID>'
          '</Event>';
      return '<?xml version="1.0" encoding="utf-8"?>'
          '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
          '<e:property><LastChange>${_escapeXml(lastChange)}</LastChange></e:property>'
          '</e:propertyset>';
    }

    if (service == 'ConnectionManager') {
      return '<?xml version="1.0" encoding="utf-8"?>'
          '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
          '<e:property><CurrentConnectionIDs>0</CurrentConnectionIDs></e:property>'
          '</e:propertyset>';
    }

    final durStr = _formatDuration(_currentDuration);
    final actions = _getAllowedTransportActions();
    final lastChange =
        '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/">'
        '<InstanceID val="0">'
        '<TransportState val="$_transportState"/>'
        '<TransportStatus val="OK"/>'
        '<CurrentPlayMode val="NORMAL"/>'
        '<CurrentTransportActions val="$actions"/>'
        '<CurrentTrackDuration val="$durStr"/>'
        '<CurrentMediaDuration val="$durStr"/>'
        '<AVTransportURI val="${_escapeXml(_currentUri)}"/>'
        '</InstanceID>'
        '</Event>';
    return '<?xml version="1.0" encoding="utf-8"?>'
        '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
        '<e:property><LastChange>${_escapeXml(lastChange)}</LastChange></e:property>'
        '</e:propertyset>';
  }

  void _notifySubscribersForService(String service) {
    final sids = _eventSubscriptions.entries
        .where((e) => e.value.service == service)
        .map((e) => e.key)
        .toList();
    for (final sid in sids) {
      unawaited(_sendEventNotification(sid));
    }
  }

  /// 设备描述 XML
  Future<void> _handleDeviceDescription(HttpRequest request) async {
    final safeName = _escapeXml(_deviceName);
    final xml = '''<?xml version="1.0" encoding="UTF-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0">
  <specVersion>
    <major>1</major>
    <minor>0</minor>
  </specVersion>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>$safeName</friendlyName>
    <manufacturer>Lotus IPTV</manufacturer>
    <manufacturerURL>https://github.com/shnulaa/FlutterIPTV</manufacturerURL>
    <modelDescription>Lotus IPTV Media Renderer</modelDescription>
    <modelName>Lotus IPTV</modelName>
    <modelNumber>1.0</modelNumber>
    <modelURL>https://github.com/shnulaa/FlutterIPTV</modelURL>
    <serialNumber>100001</serialNumber>
    <UDN>$_deviceUuid</UDN>
    <dlna:X_DLNADOC xmlns:dlna="urn:schemas-dlna-org:device-1-0">DMR-1.50</dlna:X_DLNADOC>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
        <SCPDURL>/AVTransport/scpd.xml</SCPDURL>
        <controlURL>/AVTransport/control</controlURL>
        <eventSubURL>/AVTransport/event</eventSubURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
        <SCPDURL>/RenderingControl/scpd.xml</SCPDURL>
        <controlURL>/RenderingControl/control</controlURL>
        <eventSubURL>/RenderingControl/event</eventSubURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>
        <SCPDURL>/ConnectionManager/scpd.xml</SCPDURL>
        <controlURL>/ConnectionManager/control</controlURL>
        <eventSubURL>/ConnectionManager/event</eventSubURL>
      </service>
    </serviceList>
  </device>
</root>''';

    await _sendXmlResponse(request, xml);
  }

  /// 优先从 SOAPACTION HTTP 头精准提取 Action 名称，避免 URL/标题里出现关键字导致误判
  String _extractSoapAction(HttpRequest request, String body) {
    final header = request.headers.value('SOAPACTION') ??
        request.headers.value('soapaction');
    if (header != null && header.isNotEmpty) {
      final clean = header.trim().replaceAll('"', '');
      final hashIdx = clean.lastIndexOf('#');
      if (hashIdx >= 0 && hashIdx + 1 < clean.length) {
        return clean.substring(hashIdx + 1).trim();
      }
    }

    // 兜底：从 <Body> 中提取首个子元素名
    final bodyMatch = RegExp(
      r'<(?:[\w-]+:)?Body(?:\s[^>]*)?>\s*<(?:[\w-]+:)?([A-Za-z0-9_]+)\b',
      caseSensitive: false,
    ).firstMatch(body);
    return bodyMatch?.group(1) ?? '';
  }

  /// 从 SOAP XML 中提取指定标签内容（兼容命名空间前缀、标签属性与多行内容）
  String? _extractSoapTag(String xml, String tagName) {
    final pattern = RegExp(
      r'<(?:[\w-]+:)?' +
          RegExp.escape(tagName) +
          r'(?:\s[^>]*)?>([\s\S]*?)</(?:[\w-]+:)?' +
          RegExp.escape(tagName) +
          r'>',
      caseSensitive: false,
    );
    return pattern.firstMatch(xml)?.group(1);
  }

  String _getAllowedTransportActions() {
    if (_currentUri.isEmpty || _transportState == 'NO_MEDIA_PRESENT') {
      return 'Play,Stop';
    }
    return 'Play,Stop,Pause,Seek';
  }

  Duration _computeCurrentPosition() {
    Duration pos = _currentPosition;
    if (_transportState == 'PLAYING' && _playStartTime != null) {
      pos += DateTime.now().difference(_playStartTime!);
    }
    if (pos.isNegative) return Duration.zero;
    if (_currentDuration > Duration.zero && pos > _currentDuration) {
      return _currentDuration;
    }
    return pos;
  }

  /// 处理 AVTransport 控制请求
  Future<void> _handleAvTransportControl(HttpRequest request) async {
    final body = await const Utf8Decoder(allowMalformed: true).bind(request).join();
    final action = _extractSoapAction(request, body);

    switch (action) {
      case 'SetAVTransportURI':
        final rawUri = _extractSoapTag(body, 'CurrentURI') ?? '';
        final rawMeta = _extractSoapTag(body, 'CurrentURIMetaData') ?? '';
        final decodedUri = _decodeXmlEntities(rawUri.trim());
        final decodedMeta =
            rawMeta.isNotEmpty ? _decodeXmlEntities(rawMeta.trim()) : '';

        String? title;
        Duration hintDuration = Duration.zero;
        if (decodedMeta.isNotEmpty) {
          final rawTitle = _extractSoapTag(decodedMeta, 'title');
          if (rawTitle != null && rawTitle.trim().isNotEmpty) {
            title = _decodeXmlEntities(rawTitle.trim());
          }
          final durAttr = RegExp(r'duration="([^"]+)"', caseSensitive: false)
              .firstMatch(decodedMeta);
          if (durAttr != null) {
            hintDuration = _parseDuration(durAttr.group(1)!);
          }
        }

        _playGeneration++;
        _currentUri = decodedUri;
        _currentMetaData = decodedMeta;
        _currentTitle = title ?? 'DLNA';
        _transportState = decodedUri.isEmpty ? 'NO_MEDIA_PRESENT' : 'STOPPED';
        _currentPosition = Duration.zero;
        _currentDuration = hintDuration;
        _playStartTime = null;

        ServiceLocator.log.d('DLNA: SetAVTransportURI - $_currentTitle');
        _notifySubscribersForService('AVTransport');
        await _sendXmlResponse(
          request,
          _createSoapResponse('SetAVTransportURI', ''),
          includeExt: true,
        );
        return;

      case 'SetNextAVTransportURI':
        final rawNextUri = _extractSoapTag(body, 'NextURI') ?? '';
        final rawNextMeta = _extractSoapTag(body, 'NextURIMetaData') ?? '';
        _nextUri = _decodeXmlEntities(rawNextUri.trim());
        _nextMetaData =
            rawNextMeta.isNotEmpty ? _decodeXmlEntities(rawNextMeta.trim()) : '';
        ServiceLocator.log.d('DLNA: SetNextAVTransportURI');
        await _sendXmlResponse(
          request,
          _createSoapResponse('SetNextAVTransportURI', ''),
          includeExt: true,
        );
        return;

      case 'Play':
        ServiceLocator.log.d('DLNA: Play (state=$_transportState)');
        if (_currentUri.isNotEmpty) {
          if (_transportState == 'PAUSED_PLAYBACK') {
            // 从暂停恢复播放：调用 onResume 而非重新加载 URL
            _playGeneration++;
            _transportState = 'PLAYING';
            _playStartTime = DateTime.now();
            if (onResume != null) {
              onResume!();
            } else {
              onPlayUrl?.call(_currentUri, _currentTitle);
            }
            _notifySubscribersForService('AVTransport');
          } else {
            final gen = ++_playGeneration;
            _transportState = 'TRANSITIONING';
            _notifySubscribersForService('AVTransport');
            onPlayUrl?.call(_currentUri, _currentTitle);

            Future.delayed(const Duration(milliseconds: 300), () {
              if (_isRunning &&
                  gen == _playGeneration &&
                  _transportState == 'TRANSITIONING') {
                _transportState = 'PLAYING';
                _playStartTime = DateTime.now();
                _notifySubscribersForService('AVTransport');
              }
            });
          }
        } else {
          ServiceLocator.log.d('DLNA: Play 忽略 - 当前无媒体 URL');
        }
        await _sendXmlResponse(
          request,
          _createSoapResponse('Play', ''),
          includeExt: true,
        );
        return;

      case 'Pause':
        ServiceLocator.log.d('DLNA: Pause');
        _playGeneration++;
        if (_transportState == 'PLAYING' && _playStartTime != null) {
          _currentPosition += DateTime.now().difference(_playStartTime!);
        }
        _transportState = 'PAUSED_PLAYBACK';
        _playStartTime = null;
        onPause?.call();
        _notifySubscribersForService('AVTransport');
        await _sendXmlResponse(
          request,
          _createSoapResponse('Pause', ''),
          includeExt: true,
        );
        return;

      case 'Stop':
        ServiceLocator.log.d('DLNA: Stop');
        _playGeneration++;
        _transportState = 'STOPPED';
        _currentPosition = Duration.zero;
        _playStartTime = null;
        onStop?.call();
        _notifySubscribersForService('AVTransport');
        await _sendXmlResponse(
          request,
          _createSoapResponse('Stop', ''),
          includeExt: true,
        );
        return;

      case 'Seek':
        final target = _extractSoapTag(body, 'Target')?.trim();
        final unit =
            (_extractSoapTag(body, 'Unit')?.trim() ?? 'REL_TIME').toUpperCase();
        if (target != null &&
            target.isNotEmpty &&
            (unit == 'REL_TIME' || unit == 'ABS_TIME')) {
          final position = _parseDuration(target);
          _currentPosition = position;
          if (_transportState == 'PLAYING') {
            _playStartTime = DateTime.now();
          }
          onSeek?.call(position);
          ServiceLocator.log.d('DLNA: Seek $target ($position)');
        }
        await _sendXmlResponse(
          request,
          _createSoapResponse('Seek', ''),
          includeExt: true,
        );
        return;

      case 'GetTransportInfo':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetTransportInfo',
            '<CurrentTransportState>$_transportState</CurrentTransportState>'
            '<CurrentTransportStatus>OK</CurrentTransportStatus>'
            '<CurrentSpeed>1</CurrentSpeed>',
          ),
          includeExt: true,
        );
        return;

      case 'GetPositionInfo':
        final posStr = _formatDuration(_computeCurrentPosition());
        final durStr = _formatDuration(_currentDuration);
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetPositionInfo',
            '<Track>${_currentUri.isEmpty ? 0 : 1}</Track>'
            '<TrackDuration>$durStr</TrackDuration>'
            '<TrackMetaData>${_escapeXml(_currentMetaData)}</TrackMetaData>'
            '<TrackURI>${_escapeXml(_currentUri)}</TrackURI>'
            '<RelTime>$posStr</RelTime>'
            '<AbsTime>$posStr</AbsTime>'
            '<RelCount>2147483647</RelCount>'
            '<AbsCount>2147483647</AbsCount>',
          ),
          includeExt: true,
        );
        return;

      case 'GetMediaInfo':
        final durStr = _formatDuration(_currentDuration);
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetMediaInfo',
            '<NrTracks>${_currentUri.isEmpty ? 0 : 1}</NrTracks>'
            '<MediaDuration>$durStr</MediaDuration>'
            '<CurrentURI>${_escapeXml(_currentUri)}</CurrentURI>'
            '<CurrentURIMetaData>${_escapeXml(_currentMetaData)}</CurrentURIMetaData>'
            '<NextURI>${_escapeXml(_nextUri)}</NextURI>'
            '<NextURIMetaData>${_escapeXml(_nextMetaData)}</NextURIMetaData>'
            '<PlayMedium>NETWORK</PlayMedium>'
            '<RecordMedium>NOT_IMPLEMENTED</RecordMedium>'
            '<WriteStatus>NOT_IMPLEMENTED</WriteStatus>',
          ),
          includeExt: true,
        );
        return;

      case 'GetCurrentTransportActions':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetCurrentTransportActions',
            '<Actions>${_getAllowedTransportActions()}</Actions>',
          ),
          includeExt: true,
        );
        return;

      case 'GetTransportSettings':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetTransportSettings',
            '<PlayMode>NORMAL</PlayMode>'
            '<RecQualityMode>NOT_IMPLEMENTED</RecQualityMode>',
          ),
          includeExt: true,
        );
        return;

      case 'GetDeviceCapabilities':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetDeviceCapabilities',
            '<PlayMedia>NETWORK</PlayMedia>'
            '<RecMedia>NOT_IMPLEMENTED</RecMedia>'
            '<RecQualityModes>NOT_IMPLEMENTED</RecQualityModes>',
          ),
          includeExt: true,
        );
        return;

      case 'SetPlayMode':
      case 'Next':
      case 'Previous':
        await _sendXmlResponse(
          request,
          _createSoapResponse(action, ''),
          includeExt: true,
        );
        return;

      default:
        await _sendXmlResponse(
          request,
          _createSoapFault(401, 'Invalid Action'),
          statusCode: 500,
          includeExt: true,
        );
        return;
    }
  }

  /// 处理 RenderingControl 控制请求
  Future<void> _handleRenderingControlControl(HttpRequest request) async {
    final body = await const Utf8Decoder(allowMalformed: true).bind(request).join();
    final action = _extractSoapAction(request, body);

    switch (action) {
      case 'GetVolume':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetVolume',
            '<CurrentVolume>$_volume</CurrentVolume>',
            service: 'RenderingControl',
          ),
          includeExt: true,
        );
        return;

      case 'SetVolume':
        final rawVol = _extractSoapTag(body, 'DesiredVolume')?.trim();
        final parsed = rawVol != null ? int.tryParse(rawVol) : null;
        if (parsed != null) {
          _volume = parsed.clamp(0, 100);
          if (_volume > 0) _muted = false;
          onSetVolume?.call(_volume);
          _notifySubscribersForService('RenderingControl');
        }
        await _sendXmlResponse(
          request,
          _createSoapResponse('SetVolume', '', service: 'RenderingControl'),
          includeExt: true,
        );
        return;

      case 'GetMute':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetMute',
            '<CurrentMute>${_muted ? 1 : 0}</CurrentMute>',
            service: 'RenderingControl',
          ),
          includeExt: true,
        );
        return;

      case 'SetMute':
        final rawMute =
            (_extractSoapTag(body, 'DesiredMute')?.trim() ?? '').toLowerCase();
        if (rawMute.isNotEmpty) {
          _muted = rawMute == '1' || rawMute == 'true' || rawMute == 'yes';
          onSetMute?.call(_muted);
          _notifySubscribersForService('RenderingControl');
        }
        await _sendXmlResponse(
          request,
          _createSoapResponse('SetMute', '', service: 'RenderingControl'),
          includeExt: true,
        );
        return;

      case 'ListPresets':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'ListPresets',
            '<CurrentPresetNameList>FactoryDefaults</CurrentPresetNameList>',
            service: 'RenderingControl',
          ),
          includeExt: true,
        );
        return;

      case 'SelectPreset':
        await _sendXmlResponse(
          request,
          _createSoapResponse('SelectPreset', '', service: 'RenderingControl'),
          includeExt: true,
        );
        return;

      default:
        await _sendXmlResponse(
          request,
          _createSoapFault(401, 'Invalid Action'),
          statusCode: 500,
          includeExt: true,
        );
        return;
    }
  }

  /// 处理 ConnectionManager 控制请求
  Future<void> _handleConnectionManagerControl(HttpRequest request) async {
    final body = await const Utf8Decoder(allowMalformed: true).bind(request).join();
    final action = _extractSoapAction(request, body);

    switch (action) {
      case 'GetProtocolInfo':
        const sinkProtocols = 'http-get:*:video/mp4:*,'
            'http-get:*:video/x-matroska:*,'
            'http-get:*:video/mp2t:*,'
            'http-get:*:application/vnd.apple.mpegurl:*,'
            'http-get:*:application/x-mpegURL:*,'
            'http-get:*:application/dash+xml:*,'
            'http-get:*:video/x-flv:*,'
            'http-get:*:video/webm:*,'
            'http-get:*:video/quicktime:*,'
            'http-get:*:video/avi:*,'
            'http-get:*:video/mpeg:*,'
            'http-get:*:video/3gpp:*,'
            'http-get:*:audio/mpeg:*,'
            'http-get:*:audio/mp4:*,'
            'http-get:*:audio/aac:*,'
            'http-get:*:audio/flac:*,'
            'http-get:*:*:*';
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetProtocolInfo',
            '<Source></Source><Sink>$sinkProtocols</Sink>',
            service: 'ConnectionManager',
          ),
          includeExt: true,
        );
        return;

      case 'GetCurrentConnectionIDs':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetCurrentConnectionIDs',
            '<ConnectionIDs>0</ConnectionIDs>',
            service: 'ConnectionManager',
          ),
          includeExt: true,
        );
        return;

      case 'GetCurrentConnectionInfo':
        await _sendXmlResponse(
          request,
          _createSoapResponse(
            'GetCurrentConnectionInfo',
            '<RcsID>0</RcsID>'
            '<AVTransportID>0</AVTransportID>'
            '<ProtocolInfo></ProtocolInfo>'
            '<PeerConnectionManager></PeerConnectionManager>'
            '<PeerConnectionID>-1</PeerConnectionID>'
            '<Direction>Input</Direction>'
            '<Status>OK</Status>',
            service: 'ConnectionManager',
          ),
          includeExt: true,
        );
        return;

      default:
        await _sendXmlResponse(
          request,
          _createSoapFault(401, 'Invalid Action'),
          statusCode: 500,
          includeExt: true,
        );
        return;
    }
  }

  /// 创建 SOAP 响应
  String _createSoapResponse(
    String action,
    String body, {
    String service = 'AVTransport',
  }) {
    return '''<?xml version="1.0" encoding="UTF-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:${action}Response xmlns:u="urn:schemas-upnp-org:service:$service:1">
      $body
    </u:${action}Response>
  </s:Body>
</s:Envelope>''';
  }

  /// 创建标准 UPnP SOAP Fault 响应
  String _createSoapFault(int errorCode, String errorDescription) {
    return '''<?xml version="1.0" encoding="UTF-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <s:Fault>
      <faultcode>s:Client</faultcode>
      <faultstring>UPnPError</faultstring>
      <detail>
        <UPnPError xmlns="urn:schemas-upnp-org:control-1-0">
          <errorCode>$errorCode</errorCode>
          <errorDescription>${_escapeXml(errorDescription)}</errorDescription>
        </UPnPError>
      </detail>
    </s:Fault>
  </s:Body>
</s:Envelope>''';
  }

  /// 解码 XML 实体（先解数字实体与命名实体，最后解 &amp; 防止双重反转义破坏 DIDL-Lite 与带签名的 URL）
  String _decodeXmlEntities(String text) {
    if (!text.contains('&')) return text;
    var out = text
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'");
    if (out.contains('&#')) {
      out = out.replaceAllMapped(RegExp(r'&#(x?[0-9a-fA-F]+);'), (m) {
        final code = m.group(1)!;
        final val = (code.startsWith('x') || code.startsWith('X'))
            ? int.tryParse(code.substring(1), radix: 16)
            : int.tryParse(code);
        return val != null ? String.fromCharCode(val) : m.group(0)!;
      });
    }
    return out.replaceAll('&amp;', '&');
  }

  /// 转义 XML 特殊字符
  String _escapeXml(String text) {
    return text
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  /// 格式化时长为 HH:MM:SS（安全兜底负数）
  String _formatDuration(Duration duration) {
    final safe = duration.isNegative ? Duration.zero : duration;
    final hours = safe.inHours.toString().padLeft(2, '0');
    final minutes = (safe.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (safe.inSeconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$seconds';
  }

  /// 解析时长字符串（兼容 HH:MM:SS、H:MM:SS.mmm、MM:SS 等主流手机端格式）
  Duration _parseDuration(String str) {
    final clean = str.trim();
    if (clean.isEmpty) return Duration.zero;
    final parts = clean.split(':');
    if (parts.length == 3) {
      final hours = int.tryParse(parts[0]) ?? 0;
      final minutes = int.tryParse(parts[1]) ?? 0;
      final secParts = parts[2].split('.');
      final seconds = int.tryParse(secParts[0]) ?? 0;
      int millis = 0;
      if (secParts.length > 1 && secParts[1].isNotEmpty) {
        final frac = secParts[1].padRight(3, '0').substring(0, 3);
        millis = int.tryParse(frac) ?? 0;
      }
      final result = Duration(
        hours: hours,
        minutes: minutes,
        seconds: seconds,
        milliseconds: millis,
      );
      return result.isNegative ? Duration.zero : result;
    } else if (parts.length == 2) {
      final minutes = int.tryParse(parts[0]) ?? 0;
      final secParts = parts[1].split('.');
      final seconds = int.tryParse(secParts[0]) ?? 0;
      final result = Duration(minutes: minutes, seconds: seconds);
      return result.isNegative ? Duration.zero : result;
    }
    return Duration.zero;
  }

  /// AVTransport SCPD XML
  String _getAvTransportScpd() {
    return '''<?xml version="1.0" encoding="UTF-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <specVersion>
    <major>1</major>
    <minor>0</minor>
  </specVersion>
  <actionList>
    <action>
      <name>SetAVTransportURI</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentURI</name>
          <direction>in</direction>
          <relatedStateVariable>AVTransportURI</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentURIMetaData</name>
          <direction>in</direction>
          <relatedStateVariable>AVTransportURIMetaData</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>SetNextAVTransportURI</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>NextURI</name>
          <direction>in</direction>
          <relatedStateVariable>NextAVTransportURI</relatedStateVariable>
        </argument>
        <argument>
          <name>NextURIMetaData</name>
          <direction>in</direction>
          <relatedStateVariable>NextAVTransportURIMetaData</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>Play</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Speed</name>
          <direction>in</direction>
          <relatedStateVariable>TransportPlaySpeed</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>Pause</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>Stop</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>Seek</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Unit</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_SeekMode</relatedStateVariable>
        </argument>
        <argument>
          <name>Target</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_SeekTarget</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetMediaInfo</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>NrTracks</name>
          <direction>out</direction>
          <relatedStateVariable>NumberOfTracks</relatedStateVariable>
        </argument>
        <argument>
          <name>MediaDuration</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentMediaDuration</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentURI</name>
          <direction>out</direction>
          <relatedStateVariable>AVTransportURI</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentURIMetaData</name>
          <direction>out</direction>
          <relatedStateVariable>AVTransportURIMetaData</relatedStateVariable>
        </argument>
        <argument>
          <name>NextURI</name>
          <direction>out</direction>
          <relatedStateVariable>NextAVTransportURI</relatedStateVariable>
        </argument>
        <argument>
          <name>NextURIMetaData</name>
          <direction>out</direction>
          <relatedStateVariable>NextAVTransportURIMetaData</relatedStateVariable>
        </argument>
        <argument>
          <name>PlayMedium</name>
          <direction>out</direction>
          <relatedStateVariable>PlaybackStorageMedium</relatedStateVariable>
        </argument>
        <argument>
          <name>RecordMedium</name>
          <direction>out</direction>
          <relatedStateVariable>RecordStorageMedium</relatedStateVariable>
        </argument>
        <argument>
          <name>WriteStatus</name>
          <direction>out</direction>
          <relatedStateVariable>RecordMediumWriteStatus</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetTransportInfo</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentTransportState</name>
          <direction>out</direction>
          <relatedStateVariable>TransportState</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentTransportStatus</name>
          <direction>out</direction>
          <relatedStateVariable>TransportStatus</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentSpeed</name>
          <direction>out</direction>
          <relatedStateVariable>TransportPlaySpeed</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetPositionInfo</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Track</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentTrack</relatedStateVariable>
        </argument>
        <argument>
          <name>TrackDuration</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentTrackDuration</relatedStateVariable>
        </argument>
        <argument>
          <name>TrackMetaData</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentTrackMetaData</relatedStateVariable>
        </argument>
        <argument>
          <name>TrackURI</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentTrackURI</relatedStateVariable>
        </argument>
        <argument>
          <name>RelTime</name>
          <direction>out</direction>
          <relatedStateVariable>RelativeTimePosition</relatedStateVariable>
        </argument>
        <argument>
          <name>AbsTime</name>
          <direction>out</direction>
          <relatedStateVariable>AbsoluteTimePosition</relatedStateVariable>
        </argument>
        <argument>
          <name>RelCount</name>
          <direction>out</direction>
          <relatedStateVariable>RelativeCounterPosition</relatedStateVariable>
        </argument>
        <argument>
          <name>AbsCount</name>
          <direction>out</direction>
          <relatedStateVariable>AbsoluteCounterPosition</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetCurrentTransportActions</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Actions</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentTransportActions</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetTransportSettings</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>PlayMode</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentPlayMode</relatedStateVariable>
        </argument>
        <argument>
          <name>RecQualityMode</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentRecordQualityMode</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetDeviceCapabilities</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>PlayMedia</name>
          <direction>out</direction>
          <relatedStateVariable>PossiblePlaybackStorageMedia</relatedStateVariable>
        </argument>
        <argument>
          <name>RecMedia</name>
          <direction>out</direction>
          <relatedStateVariable>PossibleRecordStorageMedia</relatedStateVariable>
        </argument>
        <argument>
          <name>RecQualityModes</name>
          <direction>out</direction>
          <relatedStateVariable>PossibleRecordQualityModes</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
  </actionList>
  <serviceStateTable>
    <stateVariable sendEvents="yes">
      <name>LastChange</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_InstanceID</name>
      <dataType>ui4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>AVTransportURI</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>AVTransportURIMetaData</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>NextAVTransportURI</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>NextAVTransportURIMetaData</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>NumberOfTracks</name>
      <dataType>ui4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentMediaDuration</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>PlaybackStorageMedium</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>RecordStorageMedium</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>RecordMediumWriteStatus</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>PossiblePlaybackStorageMedia</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>PossibleRecordStorageMedia</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>PossibleRecordQualityModes</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentPlayMode</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentRecordQualityMode</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentTransportActions</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>TransportState</name>
      <dataType>string</dataType>
      <allowedValueList>
        <allowedValue>STOPPED</allowedValue>
        <allowedValue>PLAYING</allowedValue>
        <allowedValue>TRANSITIONING</allowedValue>
        <allowedValue>PAUSED_PLAYBACK</allowedValue>
        <allowedValue>NO_MEDIA_PRESENT</allowedValue>
      </allowedValueList>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>TransportStatus</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>TransportPlaySpeed</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentTrack</name>
      <dataType>ui4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentTrackDuration</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentTrackMetaData</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>CurrentTrackURI</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>RelativeTimePosition</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>AbsoluteTimePosition</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>RelativeCounterPosition</name>
      <dataType>i4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>AbsoluteCounterPosition</name>
      <dataType>i4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_SeekMode</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_SeekTarget</name>
      <dataType>string</dataType>
    </stateVariable>
  </serviceStateTable>
</scpd>''';
  }

  /// RenderingControl SCPD XML
  String _getRenderingControlScpd() {
    return '''<?xml version="1.0" encoding="UTF-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <specVersion>
    <major>1</major>
    <minor>0</minor>
  </specVersion>
  <actionList>
    <action>
      <name>GetVolume</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Channel</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentVolume</name>
          <direction>out</direction>
          <relatedStateVariable>Volume</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>SetVolume</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Channel</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable>
        </argument>
        <argument>
          <name>DesiredVolume</name>
          <direction>in</direction>
          <relatedStateVariable>Volume</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetMute</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Channel</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentMute</name>
          <direction>out</direction>
          <relatedStateVariable>Mute</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>SetMute</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>Channel</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable>
        </argument>
        <argument>
          <name>DesiredMute</name>
          <direction>in</direction>
          <relatedStateVariable>Mute</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>ListPresets</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentPresetNameList</name>
          <direction>out</direction>
          <relatedStateVariable>PresetNameList</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>SelectPreset</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>PresetName</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_PresetName</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
  </actionList>
  <serviceStateTable>
    <stateVariable sendEvents="yes">
      <name>LastChange</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_InstanceID</name>
      <dataType>ui4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_Channel</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_PresetName</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>PresetNameList</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>Volume</name>
      <dataType>ui2</dataType>
      <allowedValueRange>
        <minimum>0</minimum>
        <maximum>100</maximum>
        <step>1</step>
      </allowedValueRange>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>Mute</name>
      <dataType>boolean</dataType>
    </stateVariable>
  </serviceStateTable>
</scpd>''';
  }

  /// ConnectionManager SCPD XML
  String _getConnectionManagerScpd() {
    return '''<?xml version="1.0" encoding="UTF-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <specVersion>
    <major>1</major>
    <minor>0</minor>
  </specVersion>
  <actionList>
    <action>
      <name>GetProtocolInfo</name>
      <argumentList>
        <argument>
          <name>Source</name>
          <direction>out</direction>
          <relatedStateVariable>SourceProtocolInfo</relatedStateVariable>
        </argument>
        <argument>
          <name>Sink</name>
          <direction>out</direction>
          <relatedStateVariable>SinkProtocolInfo</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetCurrentConnectionIDs</name>
      <argumentList>
        <argument>
          <name>ConnectionIDs</name>
          <direction>out</direction>
          <relatedStateVariable>CurrentConnectionIDs</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetCurrentConnectionInfo</name>
      <argumentList>
        <argument>
          <name>ConnectionID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable>
        </argument>
        <argument>
          <name>RcsID</name>
          <direction>out</direction>
          <relatedStateVariable>A_ARG_TYPE_RcsID</relatedStateVariable>
        </argument>
        <argument>
          <name>AVTransportID</name>
          <direction>out</direction>
          <relatedStateVariable>A_ARG_TYPE_AVTransportID</relatedStateVariable>
        </argument>
        <argument>
          <name>ProtocolInfo</name>
          <direction>out</direction>
          <relatedStateVariable>A_ARG_TYPE_ProtocolInfo</relatedStateVariable>
        </argument>
        <argument>
          <name>PeerConnectionManager</name>
          <direction>out</direction>
          <relatedStateVariable>A_ARG_TYPE_ConnectionManager</relatedStateVariable>
        </argument>
        <argument>
          <name>PeerConnectionID</name>
          <direction>out</direction>
          <relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable>
        </argument>
        <argument>
          <name>Direction</name>
          <direction>out</direction>
          <relatedStateVariable>A_ARG_TYPE_Direction</relatedStateVariable>
        </argument>
        <argument>
          <name>Status</name>
          <direction>out</direction>
          <relatedStateVariable>A_ARG_TYPE_ConnectionStatus</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
  </actionList>
  <serviceStateTable>
    <stateVariable sendEvents="yes">
      <name>SourceProtocolInfo</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="yes">
      <name>SinkProtocolInfo</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="yes">
      <name>CurrentConnectionIDs</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_ConnectionStatus</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_ConnectionManager</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_Direction</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_ProtocolInfo</name>
      <dataType>string</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_ConnectionID</name>
      <dataType>i4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_AVTransportID</name>
      <dataType>i4</dataType>
    </stateVariable>
    <stateVariable sendEvents="no">
      <name>A_ARG_TYPE_RcsID</name>
      <dataType>i4</dataType>
    </stateVariable>
  </serviceStateTable>
</scpd>''';
  }
}
