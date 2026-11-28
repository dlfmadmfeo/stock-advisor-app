import 'dart:async';
import 'dart:convert';

import 'package:app_links/app_links.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

// 앱이 포그라운드일 때는 FCM 알림이 시스템 배너로 자동 표시되지 않으므로,
// flutter_local_notifications로 직접 띄우기 위한 채널.
const _disclosureChannel = AndroidNotificationChannel(
  'dart_disclosure_channel',
  '공시 알림',
  description: '관심종목에 새 공시가 등록되면 오는 알림이에요.',
  importance: Importance.high,
);

const initialWebViewUrl = String.fromEnvironment(
  'WEBVIEW_URL',
  defaultValue: 'https://stock-advisor2.vercel.app',
  // defaultValue: 'http://10.0.2.2:3000',
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 공시 푸시 알림(FCM)
  await Firebase.initializeApp();
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
  ]);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );
  runApp(const StockAdvisorApp());
}

class StockAdvisorApp extends StatelessWidget {
  const StockAdvisorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '주식 어드바이저',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2563EB)),
        useMaterial3: true,
      ),
      home: const StockAdvisorWebView(),
    );
  }
}

class StockAdvisorWebView extends StatefulWidget {
  const StockAdvisorWebView({super.key});

  @override
  State<StockAdvisorWebView> createState() => _StockAdvisorWebViewState();
}

class _StockAdvisorWebViewState extends State<StockAdvisorWebView>
    with WidgetsBindingObserver {
  late final WebViewController _controller;
  final _localNotifications = FlutterLocalNotificationsPlugin();
  // Android App Links로 열린 URL(예: /reset-password?token=...)을 읽어 WebView에
  // 로드한다. 매니페스트의 intent-filter와 짝을 이룬다.
  final _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSubscription;
  var _loadingProgress = 0;
  var _hasError = false;
  var _errorMessage = '';
  String? _fcmToken;
  var _pageReady = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _controller =
        WebViewController()
          ..setJavaScriptMode(JavaScriptMode.unrestricted)
          ..setBackgroundColor(Colors.white)
          ..setNavigationDelegate(
            NavigationDelegate(
              onProgress: (progress) {
                if (!mounted) return;
                setState(() => _loadingProgress = progress);
              },
              onPageStarted: (_) {
                if (!mounted) return;
                setState(() {
                  _hasError = false;
                  _errorMessage = '';
                  _loadingProgress = 0;
                });
              },
              onPageFinished: (_) {
                if (!mounted) return;
                setState(() {
                  _loadingProgress = 100;
                  _pageReady = true;
                });
                _registerPushTokenIfReady();
                _flushCookies();
              },
              onWebResourceError: (error) {
                if (!mounted || error.isForMainFrame == false) return;
                setState(() {
                  _hasError = true;
                  _errorMessage = error.description;
                });
              },
            ),
          )
          ..enableZoom(false);

    // 첫 페이지는 로그인 쿠키를 되돌려 놓은 뒤에 불러와요. 먼저 불러버리면 서버가
    // 쿠키 없는 요청으로 보고 로그인 화면으로 보내 버립니다.
    _cookiesRestored = _restoreCookies().then((_) {
      if (mounted) _controller.loadRequest(Uri.parse(initialWebViewUrl));
    });

    final platformController = _controller.platform;
    if (platformController is AndroidWebViewController) {
      platformController.setMediaPlaybackRequiresUserGesture(false);
    }

    _setUpPushNotifications();
    _setUpAppLinks();
    // 로그인은 페이지 이동 없이 웹 안에서 끝나서(onPageFinished가 안 불림), 주기적으로도
    // 저장해 둡니다. 가벼운 호출이라 15초마다 해도 부담이 없어요.
    _cookieFlushTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _flushCookies(),
    );
  }

  // 콜드 스타트(앱이 안 떠있다가 링크로 처음 열림)와 웜 스타트(앱이 이미
  // 떠있는 상태에서 링크를 또 누름) 둘 다 처리해야 해요 — 전자는
  // getInitialLink(), 후자는 uriLinkStream이 담당. 링크가 없으면(그냥
  // 홈 화면 아이콘으로 켠 경우) 아무 것도 안 해서 initState의 기본
  // initialWebViewUrl 로드가 그대로 유지됩니다.
  Future<void> _setUpAppLinks() async {
    try {
      await _cookiesRestored; // 기본 페이지 로드(쿠키 복원 후)가 먼저 시작되게 순서를 맞춤
      final initialUri = await _appLinks.getInitialLink();
      if (initialUri != null && _isAllowedLink(initialUri)) {
        _controller.loadRequest(initialUri);
      }
    } catch (_) {
      // 링크 파싱 실패 등은 조용히 무시 — 기본 홈 화면 그대로 둡니다.
    }
    _linkSubscription = _appLinks.uriLinkStream.listen((uri) {
      if (_isAllowedLink(uri)) _controller.loadRequest(uri);
    });
  }

  // 밖에서 받은 링크는 앱의 기본 주소와 같은 곳(scheme·host·port)만 엽니다.
  // 다른 앱이 인텐트로 임의의 주소를 넘겨도 웹뷰에 외부 페이지가 뜨거나
  // 그 페이지로 푸시 토큰이 전송되지 않게 하려는 거예요.
  bool _isAllowedLink(Uri uri) {
    final base = Uri.parse(initialWebViewUrl);
    return uri.scheme == base.scheme &&
        uri.host == base.host &&
        uri.port == base.port;
  }

  // WebView 쿠키(로그인 세션)를 디스크에 바로 저장하라고 안드로이드에 요청해요
  // (MainActivity.kt). 평소엔 안드로이드가 알아서 조금 뒤에 저장하는데, 로그인
  // 직후 곧바로 강제 종료하면 그 전에 프로세스가 죽어서 로그인이 풀렸어요.
  // iOS 등 채널이 없는 환경에서는 조용히 무시합니다.
  static const _cookieChannel = MethodChannel('stock_advisor/cookies');
  Timer? _cookieFlushTimer;

  late final Future<void> _cookiesRestored;

  // 로그인 쿠키를 디스크에 저장(flush)하고, 앱 전용 저장소에도 백업해요.
  // WebView가 쿠키를 디스크에 남기지 못한 채 강제 종료돼도 백업에서 복원합니다.
  Future<void> _flushCookies() async {
    try {
      await _cookieChannel.invokeMethod<void>('flush');
      await _cookieChannel.invokeMethod<void>('backup');
    } catch (_) {
      // 채널이 없거나 실패해도 앱 동작에는 영향이 없어요.
    }
  }

  // 앱을 열 때 WebView에 로그인 쿠키가 없으면 백업에서 되돌려요(MainActivity.kt).
  Future<void> _restoreCookies() async {
    try {
      await _cookieChannel.invokeMethod<bool>('restore');
    } catch (_) {
      // 복원에 실패하면 그냥 평소처럼 불러옵니다(로그인 화면이 뜰 수 있음).
    }
  }

  @override
  void dispose() {
    _cookieFlushTimer?.cancel();
    _linkSubscription?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Activity의 pause/resume은 WebView 페이지의 visibilitychange/focus로 전달되지
  // 않아, 웹의 refetchOnWindowFocus만으로는 앱 복귀 시 세션을 다시 확인하지 못한다.
  // 그래서 resumed 때 window.__refetchSession()(session-guard.tsx가 등록)을 직접 호출한다.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 화면을 떠나는 순간(최근 앱 목록으로 가거나 홈으로 나감)에 쿠키를 디스크에
    // 저장해 둡니다. 이 직후에 앱을 강제 종료해도 로그인이 유지돼요.
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _flushCookies();
    }
    if (state != AppLifecycleState.resumed || !_pageReady) return;
    _controller.runJavaScript(
      'if (window.__refetchSession) { window.__refetchSession(); }',
    );
  }

  // 공시 푸시 알림. FCM 토큰은 WebView 안에서 JS fetch로 등록해, 이미 로그인된
  // 쿠키로 유저 계정과 연결한다. 로그인 전에는 401로 끝나고, 로그인 후 페이지가
  // 다시 로드되면 onPageFinished에서 다시 시도한다.
  Future<void> _setUpPushNotifications() async {
    await _setUpLocalNotifications();

    await FirebaseMessaging.instance.requestPermission();

    _fcmToken = await FirebaseMessaging.instance.getToken();
    _registerPushTokenIfReady();

    FirebaseMessaging.instance.onTokenRefresh.listen((token) {
      _fcmToken = token;
      _registerPushTokenIfReady();
    });

    // 앱이 포그라운드일 때 온 메시지는 시스템이 자동으로 안 띄워줘서 직접
    // 로컬 알림으로 띄워줍니다.
    FirebaseMessaging.onMessage.listen(_showForegroundNotification);
    // 앱이 백그라운드에 있다가 알림을 탭해서 열린 경우.
    FirebaseMessaging.onMessageOpenedApp.listen(_handleNotificationTap);
    // 앱이 완전히 종료된 상태에서 알림을 탭해 콜드 스타트된 경우.
    final initialMessage = await FirebaseMessaging.instance.getInitialMessage();
    if (initialMessage != null) _handleNotificationTap(initialMessage);
  }

  Future<void> _setUpLocalNotifications() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await _localNotifications.initialize(
      const InitializationSettings(android: androidInit),
      // 포그라운드에서 직접 띄운 로컬 알림을 탭했을 때 — payload에 ticker를
      // 그대로 실어뒀다가 여기서 꺼내 씁니다(_showForegroundNotification 참고).
      onDidReceiveNotificationResponse: (response) {
        final ticker = response.payload;
        if (ticker == null || ticker.isEmpty) return;
        _openStockFromNotification(ticker);
      },
    );
    await _localNotifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(_disclosureChannel);
  }

  Future<void> _showForegroundNotification(RemoteMessage message) async {
    final notification = message.notification;
    if (notification == null) return;
    await _localNotifications.show(
      message.hashCode,
      notification.title,
      notification.body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _disclosureChannel.id,
          _disclosureChannel.name,
          channelDescription: _disclosureChannel.description,
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
      payload: message.data['ticker'],
    );
  }

  void _registerPushTokenIfReady() {
    final token = _fcmToken;
    if (token == null || !_pageReady) return;
    _controller.runJavaScript('''
      fetch('/api/push-token', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token: ${jsonEncode(token)} })
      }).catch(function () {});
    ''');
  }

  // 알림 발송 쪽(src/lib/dart-poll.ts)이 data: { ticker, rcept_no }를
  // 실어 보내요 — 탭하면 그 종목 상세로 바로 이동.
  void _handleNotificationTap(RemoteMessage message) {
    final ticker = message.data['ticker'];
    if (ticker == null) return;
    _openStockFromNotification(ticker);
  }

  // 알림에서 연 종목 화면에는 ?from=push를 붙인다. 웹은 이 표시가 있을 때만
  // 로그아웃 상태를 확인해 로그인 화면으로 보낸다(일반 방문은 막지 않도록).
  void _openStockFromNotification(String ticker) {
    final base = Uri.parse(initialWebViewUrl);
    _controller.loadRequest(
      base.replace(path: '/stock/$ticker', queryParameters: {'from': 'push'}),
    );
  }

  Future<void> _handleBackPressed() async {
    // 로그인 화면은 로그아웃 상태의 첫 화면이라 여기서 뒤로가기는 앱 종료
    // 확인으로 처리합니다. 웹뷰 기록에 로그아웃 전 화면(홈 등)이 남아 있어도
    // 그쪽으로 돌아가지 않게 하려는 거예요.
    final currentPath = Uri.tryParse(await _controller.currentUrl() ?? '')?.path;
    final atLoginRoot = currentPath == '/login';

    if (!atLoginRoot && await _controller.canGoBack()) {
      await _controller.goBack();
      return;
    }

    if (!mounted) return;
    final shouldExit = await _confirmExit();
    if (shouldExit && mounted) {
      SystemNavigator.pop();
    }
  }

  Future<bool> _confirmExit() async {
    return await showDialog<bool>(
          context: context,
          builder:
              (context) => AlertDialog(
                content: const Text('주식 어드바이저를 종료하시겠어요?'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('취소'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(true),
                    child: const Text('종료'),
                  ),
                ],
              ),
        ) ??
        false;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<void>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        await _handleBackPressed();
      },
      child: Scaffold(
        backgroundColor: Colors.white,
        body: SafeArea(
          child: Stack(
            children: [
              Positioned.fill(child: WebViewWidget(controller: _controller)),
              if (_loadingProgress < 100)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: LinearProgressIndicator(value: _loadingProgress / 100),
                ),
              if (_hasError)
                _WebViewError(
                  message:
                      _errorMessage.isEmpty ? initialWebViewUrl : _errorMessage,
                  onRetry: () {
                    setState(() => _hasError = false);
                    _controller.reload();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _WebViewError extends StatelessWidget {
  const _WebViewError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.white,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.wifi_off_rounded,
                size: 40,
                color: Color(0xFF64748B),
              ),
              const SizedBox(height: 16),
              Text(
                '페이지를 불러오지 못했습니다.',
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                message,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: const Color(0xFF64748B)),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              FilledButton(onPressed: onRetry, child: const Text('다시 시도')),
            ],
          ),
        ),
      ),
    );
  }
}
