import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';
import 'package:traccar_manager/app_config.dart';
import 'package:traccar_manager/error_screen.dart';
import 'package:traccar_manager/main.dart';
import 'package:traccar_manager/token_store.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_android/shared_preferences_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  static const _urlKey = 'url';

  final _initialized = Completer<void>();
  final _authenticated = Completer<void>();

  late final SharedPreferencesWithCache _preferences;
  late final WebViewController _controller;
  late final AppLinks _appLinks;
  StreamSubscription<Uri>? _appLinksSubscription;
  final _loginTokenStore = TokenStore();
  final _messaging = FirebaseMessaging.instance;
  String? _loadingError;

  // Diagnostico de notificaciones push (visible en pantalla)
  String _lastWebMessage = 'ninguno';
  String _lastTokenError = '';
  bool _directRegistered = false;
  String? _fcmToken;

  /// Muestra el estado del registro push en un SnackBar.
  /// Si el messenger aun no existe (arranque temprano), reintenta en 1s.
  void _showPushStatus(String status, {int retry = 0}) {
    developer.log('PUSH STATUS: $status');
    final messenger = messengerKey.currentState;
    if (messenger == null) {
      if (retry < 15) {
        Future.delayed(const Duration(seconds: 1),
            () => _showPushStatus(status, retry: retry + 1));
      }
      return;
    }
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text('Notificaciones push: $status'),
        duration: const Duration(seconds: 12),
      ),
    );
  }

  /// En iOS el token de APNs puede tardar unos segundos (o mas) en llegar
  /// tras conceder el permiso. getToken() lanza apns-token-not-set si se
  /// llama antes, asi que esperamos aqui hasta que este listo.
  /// Devuelve true si APNs entrego su token.
  Future<bool> _waitForApnsToken({int maxSeconds = 30}) async {
    if (!Platform.isIOS) return true;
    final deadline = DateTime.now().add(Duration(seconds: maxSeconds));
    while (DateTime.now().isBefore(deadline)) {
      try {
        final apns = await _messaging.getAPNSToken();
        if (apns != null) return true;
      } catch (e) {
        developer.log('getAPNSToken failed', error: e);
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    return false;
  }

  /// getToken() seguro: en iOS espera antes a que APNs este listo y nunca
  /// deja caer la excepcion apns-token-not-set (devuelve null y la
  /// diagnostica quien llama).
  Future<String?> _getTokenSafe() async {
    if (Platform.isIOS) {
      final settings = await _messaging.getNotificationSettings();
      if (settings.authorizationStatus == AuthorizationStatus.denied) {
        _lastTokenError = 'permiso DENEGADO por el usuario';
        developer.log('iOS: permiso de notificaciones DENEGADO por el usuario');
        return null;
      }
      final ready = await _waitForApnsToken();
      if (!ready) {
        _lastTokenError = 'APNs sin token tras 30s';
        developer.log('iOS: APNs no entrego token (timeout)');
        // Igual lo intentamos: si el fallo era otra cosa, getToken avisa.
      }
    }
    try {
      final t = await _messaging.getToken().timeout(const Duration(seconds: 10));
      if (t == null) _lastTokenError = 'getToken() devolvio null';
      return t;
    } catch (e) {
      _lastTokenError = '$e';
      developer.log('getToken failed', error: e);
      return null;
    }
  }

  /// Diagnostico compacto del estado push para mostrar en pantalla:
  /// permiso + APNs + ultimo error de getToken + error nativo de iOS +
  /// ultimo mensaje de la web.
  Future<String> _pushDiag() async {
    var permiso = '?';
    var apns = '?';
    try {
      final settings = await _messaging.getNotificationSettings();
      permiso = settings.authorizationStatus.name;
      if (Platform.isIOS) {
        final t = await _messaging.getAPNSToken();
        apns = t == null ? 'SIN TOKEN' : 'ok(${t.substring(0, 8)}…)';
      } else {
        apns = 'n/a (android)';
      }
    } catch (e) {
      return 'error al consultar: $e';
    }
    // Error que iOS devuelve al registrar con APNs (firma, red, entitlement).
    var iosError = '';
    if (Platform.isIOS) {
      try {
        final prefs = await SharedPreferences.getInstance();
        iosError = prefs.getString('apns_last_error') ?? '';
      } catch (_) {}
    }
    return 'permiso: $permiso, APNs: $apns, '
        '${iosError.isEmpty ? '' : 'iOS: $iosError, '}'
        'error: ${_lastTokenError.isEmpty ? 'ninguno' : _lastTokenError}, '
        'web: $_lastWebMessage';
  }

  /// Registra el token FCM DIRECTAMENTE en el servidor (Traccar API),
  /// sin depender de la web dentro del webview. Usa el token de sesion
  /// que la web nos envia en el mensaje "login".
  Future<String> _registerTokenDirectly(String fcmToken) async {
    try {
      final loginToken = await _loginTokenStore.read(false);
      if (loginToken == null || loginToken.isEmpty) {
        return 'sin token de sesion en la app';
      }
      final origin = Uri.parse(_getUrl()).origin;
      final q = Uri.encodeComponent(loginToken);
      final headers = {'Authorization': 'Bearer $loginToken'};

      final me = await http
          .get(Uri.parse('$origin/api/session?token=$q'), headers: headers)
          .timeout(const Duration(seconds: 15));
      if (me.statusCode != 200) {
        return 'servidor respondio ${me.statusCode} al leer usuario';
      }
      final user = jsonDecode(utf8.decode(me.bodyBytes)) as Map<String, dynamic>;
      final attrs = Map<String, dynamic>.from(user['attributes'] as Map? ?? {});
      final current = (attrs['notificationTokens'] as String? ?? '')
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (current.contains(fcmToken)) {
        _directRegistered = true;
        return 'ya estaba registrado en el servidor';
      }
      current.add(fcmToken);
      // Igual que la web: conserva los ultimos 3 tokens.
      attrs['notificationTokens'] = current.length > 3
          ? current.sublist(current.length - 3).join(',')
          : current.join(',');
      user['attributes'] = attrs;
      final put = await http
          .put(
            Uri.parse('$origin/api/users/${user['id']}?token=$q'),
            headers: {...headers, 'Content-Type': 'application/json'},
            body: jsonEncode(user),
          )
          .timeout(const Duration(seconds: 15));
      if (put.statusCode == 200 || put.statusCode == 204) {
        _directRegistered = true;
        return 'REGISTRADO en el servidor';
      }
      return 'servidor rechazo guardar el token (${put.statusCode})';
    } catch (e) {
      return 'error de red: $e';
    }
  }

  Future<void> _ensureInitialUrlSelected() async {
    final existing = _preferences.getString(_urlKey);
    if (existing != null && existing.isNotEmpty) return;

    final chosen = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      builder: (ctx) {
        Widget buildOption({
          required String assetPath,
          required Color color,
          required String title,
          String? subtitle,
          required String url,
        }) {
          return Card(
            margin: const EdgeInsets.symmetric(vertical: 10),
            elevation: 3,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: () => Navigator.of(ctx).pop(url),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 26,
                      backgroundColor: color.withOpacity(0.10),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(26),
                        child: Image.asset(
                          assetPath,
                          width: 28,
                          height: 28,
                          errorBuilder: (_, __, ___) => Icon(Icons.cloud, color: color, size: 28),
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                          if (subtitle != null && subtitle.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(subtitle, style: const TextStyle(color: Colors.grey)),
                          ],
                        ],
                      ),
                    ),
                    const Icon(Icons.arrow_forward_ios_rounded, size: 16, color: Colors.grey),
                  ],
                ),
              ),
            ),
          );
        }

        return FractionallySizedBox(
          heightFactor: 0.92,
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: const [
                      Icon(Icons.cloud_outlined),
                      SizedBox(width: 8),
                      Text('Selecciona el servidor', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text('Solo se te preguntará una vez. Podrás cambiarlo reinstalando la app.'),
                  const SizedBox(height: 16),
                  ...AppConfig.servers.map((s) => buildOption(
                    assetPath: s.assetPath ?? AppConfig.defaultAssetPath,
                    color: s.color,
                    title: s.title,
                    subtitle: s.subtitle,
                    url: s.url,
                  )),
                  const Spacer(),
                  const Center(child: Text('AccionGPS Manager', style: TextStyle(color: Colors.grey))),
                ],
              ),
            ),
          ),
        );
      },
    );

    final selectedUrl = chosen ?? AppConfig.defaultUrl;
    await _preferences.setString(_urlKey, selectedUrl);
  }

  @override
  void initState() {
    super.initState();
    _initWebView();
    _initAppLinks();
    _initNotifications();
  }

  Future<void> _initAppLinks() async {
    await _initialized.future;
    _appLinks = AppLinks();
    _appLinksSubscription = _appLinks.uriLinkStream.listen((uri) {
      if (uri.scheme == AppConfig.scheme) {
        final baseUri = Uri.parse(_getUrl());
        final updatedQueryParameters = Map<String, String>.from(uri.queryParameters)
          ..['redirect_uri'] = uri.toString().split('?').first;
        final updatedUri = uri.replace(
          scheme: baseUri.scheme,
          host: baseUri.host,
          port: baseUri.port,
          queryParameters: updatedQueryParameters,
        );
        _controller.loadRequest(updatedUri);
      } else {
        _controller.loadRequest(uri);
      }
    });
  }

  Future<void> _launchAuthorizeRequest(Uri uri) async {
    try {
      final originalRedirect = Uri.parse(uri.queryParameters['redirect_uri']!);
      final updatedRedirect = Uri(
        scheme: AppConfig.scheme,
        path: originalRedirect.path,
        queryParameters: originalRedirect.queryParameters.isEmpty ? null : originalRedirect.queryParameters,
      );
      final updatedQueryParameters = Map<String, String>.from(uri.queryParameters)
        ..['redirect_uri'] = updatedRedirect.toString();
      await launchUrl(uri.replace(queryParameters: updatedQueryParameters), mode: LaunchMode.externalApplication);
    } catch (e) {
      developer.log('Failed to launch authorize request', error: e);
    }
  }

  @override
  void dispose() {
    _appLinksSubscription?.cancel();
    super.dispose();
  }

  String _getUrl() {
    return _preferences.getString(_urlKey) ?? AppConfig.defaultUrl;
  }

  bool _isDownloadable(Uri uri) {
    final lastSegment = uri.pathSegments.isNotEmpty ? uri.pathSegments.last.toLowerCase() : '';
    return ['xlsx', 'kml', 'csv', 'gpx'].contains(lastSegment);
  }

  Future<void> _downloadFile(Uri uri) async {
    try {
      final token = await _loginTokenStore.read(false);
      if (token == null) return;
      final response = await http.get(uri, headers: {'Authorization': 'Bearer $token'});
      if (response.statusCode == 200) {
        final directory = Platform.isAndroid
            ? await getExternalStorageDirectory()
            : await getApplicationDocumentsDirectory();
        final timestamp = DateTime.now().millisecondsSinceEpoch;
        final extension = uri.pathSegments.last;
        final file = File('${directory!.path}/$timestamp.$extension');
        await file.writeAsBytes(response.bodyBytes);
        await SharePlus.instance.share(ShareParams(files: [XFile(file.path)]));
      } else {
        developer.log('Failed file download request');
      }
    } catch (e) {
      developer.log('Failed to download file', error: e);
    }
  }

  Future<void> _initWebView() async {
    _preferences = await SharedPreferencesWithCache.create(
      sharedPreferencesOptions: Platform.isAndroid
        ? SharedPreferencesAsyncAndroidOptions(backend: SharedPreferencesAndroidBackendLibrary.SharedPreferences)
        : SharedPreferencesOptions(),
      cacheOptions: SharedPreferencesWithCacheOptions(allowList: {'url'}),
    );

    await _ensureInitialUrlSelected();

    String url = _getUrl();
    final initialMessage = await _messaging.getInitialMessage();
    if (initialMessage != null) {
      final eventId = initialMessage.data['eventId'];
      if (eventId != null) {
        url = '$url?eventId=$eventId';
      }
    }

    final brightness = WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final backgroundColor = brightness == Brightness.dark
      ? const Color(0xFF000000)
      : const Color(0xFFFFFFFF);

    _controller = WebViewController(
      onPermissionRequest: (request) async {
        bool allGranted = true;
        for (final type in request.types) {
          PermissionStatus status;
          switch (type) {
            case WebViewPermissionResourceType.camera:
              status = await Permission.camera.request();
            default:
              allGranted = false;
              continue;
          }
          if (!status.isGranted) allGranted = false;
        }
        if (allGranted) {
          await request.grant();
        } else {
          await request.deny();
        }
      },
    )
      ..setBackgroundColor(backgroundColor)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel('appInterface', onMessageReceived: _handleWebMessage)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (NavigationRequest request) {
            final uri = Uri.parse(request.url);
            if (['response_type', 'client_id', 'redirect_uri', 'scope'].every(uri.queryParameters.containsKey)) {
              _launchAuthorizeRequest(uri);
              return NavigationDecision.prevent;
            }
            if (uri.authority != Uri.parse(_getUrl()).authority) {
              try {
                launchUrl(uri, mode: LaunchMode.externalApplication);
              } catch (e) {
                developer.log('Failed to launch url', error: e);
              }
              return NavigationDecision.prevent;
            }
            if (_isDownloadable(uri)) {
              _downloadFile(uri);
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onPageStarted: (String url) {
            setState(() => _loadingError = null);
          },
          onPageFinished: (String url) {
            if (!_directRegistered && Uri.parse(url).authority == Uri.parse(_getUrl()).authority) {
              _registerTokenInPage();
            }
          },
          onWebResourceError: (WebResourceError error) {
            if (error.errorType == WebResourceErrorType.webContentProcessTerminated) {
              _controller.reload();
            } else if (error.isForMainFrame == true) {
              if (error is! WebKitWebResourceError || error.errorCode != 102) {
                final errorMessage = error.description.isNotEmpty
                  ? error.description
                  : error.errorType?.name ?? 'Error ${error.errorCode}';
                setState(() => _loadingError = errorMessage);
              }
            }
          },
        ),
      )
      ..loadRequest(Uri.parse(url));

    final platformController = _controller.platform;
    if (platformController is AndroidWebViewController) {
      platformController.setGeolocationPermissionsPromptCallbacks(
        onShowPrompt: (request) async {
          final status = await Permission.location.request();
          return GeolocationPermissionsResponse(allow: status.isGranted, retain: true);
        },
      );
    }

    setState(() {
      _initialized.complete();
    });
  }

  Future<void> _initNotifications() async {
    // 1) Permiso lo antes posible: en iOS ademas dispara el registro con APNs,
    //    que es requisito para poder obtener el token de FCM.
    await _messaging.requestPermission();
    // Aviso inmediato: siempre debe verse algo en pantalla al abrir la app.
    final s = await _messaging.getNotificationSettings();
    _showPushStatus('arranque, permiso: ${s.authorizationStatus.name}');
    if (Platform.isAndroid) {
      // Crea el canal que FCM usa por defecto (nativo, via MainActivity)
      // y pide el permiso de notificaciones (obligatorio en Android 13+).
      try {
        await const MethodChannel('acciongps/notifications')
            .invokeMethod('createHighImportanceChannel');
      } catch (e) {
        developer.log('createHighImportanceChannel failed', error: e);
      }
      await Permission.notification.request();
    }
    // 2) Pre-calienta el token EN SEGUNDO PLANO. En iOS HAY QUE ESPERAR a
    //    que APNs entregue su token: si getToken() se llama antes lanza
    //    apns-token-not-set y el servidor nunca recibe el token (sin token
    //    no hay push en iPhone). No bloqueamos el arranque por eso.
    unawaited(() async {
      _fcmToken = await _getTokenSafe();
      developer.log('FCM warmup: ${_fcmToken == null ? 'SIN TOKEN' : 'token listo'}');
    }());

    await _initialized.future;
    // Red de seguridad: si ya hay sesion guardada en la app, registra el
    // token directamente aunque la web no envie el mensaje "login"
    // (pasa si la sesion se restaura sola al abrir la app).
    Future.delayed(const Duration(seconds: 8), () async {
      if (_directRegistered) return;
      try {
        final stored = await _loginTokenStore.read(false);
        if (stored == null || stored.isEmpty) return;
        developer.log('PUSH safety net: registering stored-session token');
        await _sendNotificationTokenWithRetry();
      } catch (e) {
        developer.log('PUSH safety net failed', error: e);
      }
    });
    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      final eventId = message.data['eventId'];
      if (eventId != null) {
        _controller.loadRequest(Uri.parse('${_getUrl()}?eventId=$eventId'));
      }
    });
    await _authenticated.future.timeout(Duration(seconds: 30), onTimeout: () {});
    _messaging.onTokenRefresh.listen((newToken) async {
      _fcmToken = newToken;
      _controller.runJavaScript("updateNotificationToken?.('$newToken')");
      final result = await _registerTokenDirectly(newToken);
      developer.log('onTokenRefresh direct register: $result');
    });
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      final notification = message.notification;
      if (notification != null) {
        _controller.runJavaScript("handleNativeNotification?.(${jsonEncode(message.toMap())})");
        messengerKey.currentState?.showSnackBar(SnackBar(content: Text(notification.body ?? 'Unknown')));
      }
    });
  }

  /// Obtiene el token FCM y lo envia al servidor. En iOS el token puede
  /// tardar unos segundos en estar disponible (registro con APNs), asi que
  /// reintenta en lugar de quedarse sin enviarlo.
  Future<void> _sendNotificationTokenWithRetry() async {
    String? token;
    // En iOS espera primero a que APNs entregue su token; sin eso cada
    // intento de getToken() lanza apns-token-not-set y se pierde el registro.
    if (Platform.isIOS && !await _waitForApnsToken()) {
      _showPushStatus('APNs sin token (${await _pushDiag()})');
      return;
    }
    for (var attempt = 0; attempt < 5; attempt++) {
      token = await _getTokenSafe();
      if (token != null) break;
      await Future.delayed(const Duration(seconds: 2));
    }

    if (token == null) {
      _showPushStatus('NO se pudo obtener token FCM (${await _pushDiag()})');
      return;
    }

    developer.log('FCM token obtained');

    // 1) Aviso a la web (mantiene su estado y localStorage al dia).
    try {
      await _controller.runJavaScript("updateNotificationToken?.('$token')");
    } catch (e) {
      developer.log('updateNotificationToken JS failed', error: e);
    }

    // 2) Registro DIRECTO en el servidor: no depende de la web.
    final result = await _registerTokenDirectly(token);
    _showPushStatus('token FCM ok -> $result');
  }

  /// Registra el token FCM usando la sesion que ya tiene el WebView (cookies),
  /// sin depender del mensaje "login" de la web. El resultado vuelve a la app
  /// por el canal appInterface (mensaje "fcm|...") y se muestra en pantalla.
  Future<void> _registerTokenInPage() async {
    try {
      final token = _fcmToken ??= await _getTokenSafe();
      if (token == null) {
        _showPushStatus('sin token FCM (${await _pushDiag()})');
        return;
      }
      const script = r'''
(async () => {
  const post = m => (window.webkit && window.webkit.messageHandlers.appInterface
    ? window.webkit.messageHandlers.appInterface
    : window.appInterface).postMessage('fcm|' + m);
  try {
    const s = await fetch('/api/session', { credentials: 'include', headers: { Accept: 'application/json' } });
    if (!s.ok) { post('sin sesion en la web (' + s.status + '), haz login'); return; }
    const u = await s.json();
    const a = u.attributes || {};
    const cur = (a.notificationTokens || '').split(',').filter(Boolean);
    if (cur.includes('TOKEN_AQUI')) { post('ya estaba registrado'); return; }
    cur.push('TOKEN_AQUI');
    a.notificationTokens = cur.slice(-3).join(',');
    u.attributes = a;
    const p = await fetch('/api/users/' + u.id, {
      method: 'PUT', credentials: 'include',
      headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(u)
    });
    post(p.ok ? 'REGISTRADO en el servidor' : 'servidor rechazo guardar (' + p.status + ')');
  } catch (e) { post('error: ' + e); }
})();
''';
      await _controller.runJavaScript(script.replaceAll('TOKEN_AQUI', token));
    } catch (e) {
      _showPushStatus('error al registrar: $e');
    }
  }

  void _handleWebMessage(JavaScriptMessage interfaceMessage) async {
    final List<String> parts = interfaceMessage.message.split('|');
    _lastWebMessage = parts[0];
    switch (parts[0]) {
      case 'fcm':
        final result = parts.sublist(1).join('|');
        if (result.startsWith('REGISTRADO') || result.startsWith('ya estaba')) {
          _directRegistered = true;
        }
        _showPushStatus('token FCM -> $result');
      case 'login':
        if (parts.length > 1) {
          await _loginTokenStore.save(parts[1]);
        }
        await _sendNotificationTokenWithRetry();
      case 'authentication':
        final loginToken = await _loginTokenStore.read(true);
        if (loginToken != null) {
          _controller.runJavaScript("handleLoginToken?.('$loginToken')");
        }
      case 'authenticated':
        if (!_authenticated.isCompleted) _authenticated.complete();
      case 'logout':
        await _loginTokenStore.delete();
      case 'server':
        final url = parts[1];
        await _loginTokenStore.delete();
        await _preferences.setString(_urlKey, url);
        await _controller.loadRequest(Uri.parse(url));
    }
  }

  bool _isRootOrLogin(String baseUrl, String? currentUrl) {
    if (currentUrl == null) return false;
    final baseUri = Uri.parse(baseUrl);
    final currentUri = Uri.parse(currentUrl);
    if (baseUri.origin != currentUri.origin) return false;
    return currentUri.path == '/' || currentUri.path == '/login';
  }

  @override
  Widget build(BuildContext context) {
    if (!_initialized.isCompleted) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadingError != null) {
      return ErrorScreen(
        error: _loadingError!,
        url: _getUrl(),
        onUrlSubmitted: (url) async {
          await _loginTokenStore.delete();
          await _preferences.setString(_urlKey, url);
          await _controller.loadRequest(Uri.parse(url));
          setState(() { _loadingError = null; });
        },
      );
    }
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _controller.currentUrl().then((url) {
          _controller.canGoBack().then((canGoBack) {
            if (canGoBack && !_isRootOrLogin(_getUrl(), url)) {
              _controller.goBack();
            } else {
              SystemNavigator.pop();
            }
          });
        });
      },
      child: Scaffold(
        resizeToAvoidBottomInset: false,
        body: SafeArea(
          maintainBottomViewPadding: true,
          child: WebViewWidget(controller: _controller),
        ),
      ),
    );
  }
}
