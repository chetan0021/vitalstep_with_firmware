import 'dart:convert';
import 'dart:io';

/// Global [HttpOverrides] with DNS-over-HTTPS (DoH) fallback.
///
/// Several mobile/Wi-Fi ISPs intermittently fail to resolve `*.supabase.co`
/// domains (`Failed host lookup`). When system DNS fails, this resolves the
/// hostname over Cloudflare (`1.1.1.1`) or Google (`8.8.8.8`) DoH and connects
/// to the resolved IP while preserving the original hostname for TLS SNI.
class VitalStepHttpOverrides extends HttpOverrides {
  static final Map<String, _CachedDns> _cache = {};
  static final Map<String, Future<List<InternetAddress>>> _inFlight = {};

  /// Last-resort Anycast IPs for Supabase project host if both system DNS and
  /// DoH endpoints fail to respond.
  static const Map<String, List<String>> _fallbackStaticIps = {
    'oyqecdcpicvzwwvwaeka.supabase.co': ['104.18.38.10', '172.64.149.246'],
  };

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) async {
      final targetHost = proxyHost ?? uri.host;
      final isSecure = uri.scheme == 'https' || uri.scheme == 'wss';
      final targetPort = proxyPort ?? (uri.hasPort ? uri.port : (isSecure ? 443 : 80));

      Future<ConnectionTask<Socket>> connectAddress(dynamic hostOrAddr) async {
        final rawTask = await Socket.startConnect(hostOrAddr, targetPort);
        if (proxyHost == null && isSecure) {
          final secureFuture = rawTask.socket.then(
            (sock) => SecureSocket.secure(sock, host: uri.host, context: context),
          );
          return ConnectionTask.fromSocket(secureFuture, rawTask.cancel);
        }
        return rawTask;
      }

      // IP literal or localhost -> connect directly without DNS lookup
      final literal = InternetAddress.tryParse(targetHost);
      if (literal != null || targetHost == 'localhost') {
        return connectAddress(literal ?? targetHost);
      }

      // Check fresh in-memory cache first (avoid repeated lookups)
      final cached = _cache[targetHost];
      if (cached != null && !cached.isExpired) {
        return connectAddress(cached.addresses.first);
      }

      // 1. Try normal OS DNS first
      try {
        final addrs = await InternetAddress.lookup(targetHost)
            .timeout(const Duration(seconds: 3));
        if (addrs.isNotEmpty) {
          _cache[targetHost] = _CachedDns(addrs);
          return connectAddress(addrs.first);
        }
      } catch (_) {
        // Fall through to DoH fallback
      }

      // 2. Resolve via DNS-over-HTTPS (Cloudflare 1.1.1.1 / Google 8.8.8.8)
      final dohAddrs = await _resolveWithDedup(targetHost);
      if (dohAddrs.isNotEmpty) {
        _cache[targetHost] = _CachedDns(dohAddrs);
        return connectAddress(dohAddrs.first);
      }

      // 3. Static Anycast IP fallback for critical backend host
      final staticList = _fallbackStaticIps[targetHost];
      if (staticList != null && staticList.isNotEmpty) {
        final addrs = staticList
            .map(InternetAddress.tryParse)
            .whereType<InternetAddress>()
            .toList();
        if (addrs.isNotEmpty) {
          _cache[targetHost] = _CachedDns(addrs);
          return connectAddress(addrs.first);
        }
      }

      // Default socket connection (surfaces original OS error if unreachable)
      return connectAddress(targetHost);
    };
    return client;
  }

  static Future<List<InternetAddress>> _resolveWithDedup(String host) {
    final existing = _inFlight[host];
    if (existing != null) return existing;

    final future = _resolveViaDoh(host).whenComplete(() {
      _inFlight.remove(host);
    });
    _inFlight[host] = future;
    return future;
  }

  static Future<List<InternetAddress>> _resolveViaDoh(String host) async {
    final dohClient = HttpOverrides.runWithHttpOverrides(
      () => HttpClient()..connectionTimeout = const Duration(seconds: 4),
      _DirectHttpOverrides(),
    );
    try {
      for (final dohUrl in [
        'https://1.1.1.1/dns-query?name=$host&type=A',
        'https://8.8.8.8/resolve?name=$host&type=A',
      ]) {
        try {
          final req = await dohClient.getUrl(Uri.parse(dohUrl));
          req.headers.set('Accept', 'application/dns-json');
          final res = await req.close().timeout(const Duration(seconds: 4));
          if (res.statusCode == 200) {
            final body = await res.transform(utf8.decoder).join();
            final json = jsonDecode(body) as Map<String, dynamic>;
            final answers = json['Answer'] as List<dynamic>?;
            if (answers != null) {
              final ips = <InternetAddress>[];
              for (final a in answers) {
                if (a is Map && a['type'] == 1 && a['data'] is String) {
                  final addr = InternetAddress.tryParse(a['data'] as String);
                  if (addr != null) ips.add(addr);
                }
              }
              if (ips.isNotEmpty) return ips;
            }
          }
        } catch (_) {}
      }
    } finally {
      dohClient.close(force: true);
    }
    return [];
  }
}

class _DirectHttpOverrides extends HttpOverrides {}

class _CachedDns {
  final List<InternetAddress> addresses;
  final DateTime fetchedAt;

  _CachedDns(this.addresses) : fetchedAt = DateTime.now();

  bool get isExpired => DateTime.now().difference(fetchedAt).inMinutes >= 5;
}
